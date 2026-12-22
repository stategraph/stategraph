module Cmdline = struct
  module C = Cmdliner

  let reporter ppf =
    let report src level ~over k msgf =
      let k _ =
        over ();
        k ()
      in
      let with_stamp h _tags k ppf fmt =
        (* TODO: Make this use the proper Abb time *)
        let time = Unix.gettimeofday () in
        let time_str = ISO8601.Permissive.string_of_datetime time in
        Format.kfprintf
          k
          ppf
          ("[%s] %a [%s] @[" ^^ fmt ^^ "@]@.")
          time_str
          Logs.pp_header
          (level, h)
          (Logs.Src.name src)
      in
      msgf @@ fun ?header ?tags fmt -> with_stamp header tags k ppf fmt
    in
    { Logs.report }

  (* One JSON object per line. The message is rendered on its own formatter so that its break hints
     do not split it across lines. *)
  let json_reporter ppf =
    let report src level ~over k msgf =
      let buf = Buffer.create 256 in
      let msg_ppf = Format.formatter_of_buffer buf in
      Format.pp_set_geometry msg_ppf ~max_indent:490 ~margin:500;
      let k msg_ppf =
        Format.pp_print_flush msg_ppf ();
        let time = ISO8601.Permissive.string_of_datetime (Unix.gettimeofday ()) in
        let line =
          Yojson.Safe.to_string
            (`Assoc
               [
                 ("time", `String time);
                 ("level", `String (Logs.level_to_string (Some level)));
                 ("src", `String (Logs.Src.name src));
                 ("msg", `String (Buffer.contents buf));
               ])
        in
        Format.fprintf ppf "%s@." line;
        over ();
        k ()
      in
      msgf @@ fun ?header:_ ?tags:_ fmt -> Format.kfprintf k msg_ppf ("@[" ^^ fmt ^^ "@]")
    in
    { Logs.report }

  let setup_log level loggers log_format =
    Format.set_geometry ~max_indent:490 ~margin:500;
    Format.pp_set_geometry Format.err_formatter ~max_indent:490 ~margin:500;
    let loggers =
      CCOption.map_or
        ~default:[]
        (fun loggers ->
          loggers
          |> CCString.split_on_char ','
          |> CCList.map (function
            | logger when CCString.length logger > 0 && CCString.get logger 0 = '+' ->
                (`Add, CCString.drop 1 logger)
            | logger when CCString.length logger > 0 && CCString.get logger 0 = '-' ->
                (`Remove, CCString.drop 1 logger)
            | logger -> raise (Failure (Printf.sprintf "Unknown logger: %S" logger))))
        loggers
    in
    let reporter =
      match log_format with
      | `Text -> reporter
      | `Json -> json_reporter
    in
    Logs.set_reporter (reporter Format.err_formatter);
    Logs.set_level level;
    let default_remove_loggers =
      [
        "abb.dns";
        "abb_curl";
        "brtl_mw_log.pre";
        "cohttp_abb";
        "cohttp_abb.io";
        "cohttp_abb.tls";
        "dns_cache";
        "dns_client";
        "happy-eyeballs";
        "pgsql.io";
        "pgsql.pool";
        "vcs_event_evaluator2_builder.github.run_db";
        "vcs_event_evaluator2_builder.gitlab.run_db";
      ]
    in
    let all_logger_names = CCList.map Logs.Src.name (Logs.Src.list ()) in
    let loggers =
      CCList.fold_left
        (fun acc -> function
          | `Add, "*" -> []
          | `Remove, "*" -> all_logger_names
          | `Add, logger -> CCList.remove ~eq:CCString.equal ~key:logger acc
          | `Remove, logger -> logger :: acc)
        default_remove_loggers
        loggers
    in
    CCList.iter
      (fun src ->
        if CCList.mem ~eq:CCString.equal (Logs.Src.name src) loggers then
          Logs.Src.set_level src (Some Logs.Error))
      (Logs.Src.list ());
    Logs_threaded.enable ()

  let loggers =
    let env =
      let doc = "Specify logging subsystems" in
      C.Cmd.Env.info ~doc "STATEGRAPH_LOGGERS"
    in
    let doc = "Specify logging subsystems.  Comma separated." in
    C.Arg.(value & opt (some string) None & info [ "loggers" ] ~env ~doc)

  let log_format =
    let env =
      let doc = "Log line format" in
      C.Cmd.Env.info ~doc "STATEGRAPH_LOG_FORMAT"
    in
    let doc =
      "Log line format: $(b,text) or $(b,json). $(b,json) writes one JSON object per line with the \
       fields $(b,time), $(b,level), $(b,src) and $(b,msg)."
    in
    C.Arg.(
      value
      & opt (enum [ ("text", `Text); ("json", `Json) ]) `Text
      & info [ "log-format" ] ~env ~doc ~docv:"FORMAT")

  let logs =
    let env_info = C.Cmd.Env.info "STATEGRAPH_LOG_LEVEL" in
    C.Term.(const setup_log $ Logs_cli.level ~env:env_info () $ loggers $ log_format)

  let server_cmd f =
    let doc = "Run server" in
    let exits = C.Cmd.Exit.defaults in
    C.Cmd.v (C.Cmd.info "server" ~doc ~exits) C.Term.(const f $ logs)

  let migrate_cmd f =
    let doc = "Perform migration" in
    let exits = C.Cmd.Exit.defaults in
    C.Cmd.v (C.Cmd.info "migrate" ~doc ~exits) C.Term.(const f $ logs)

  let version_cmd =
    let doc = "Print version" in
    let exits = C.Cmd.Exit.defaults in
    C.Cmd.v
      (C.Cmd.info "version" ~doc ~exits)
      C.Term.(const (fun () -> print_endline Sg_version.version) $ const ())

  let default_cmd = C.Term.(ret (const (`Help (`Pager, None))))
end

(* [routes], each of whose handlers runs in [wrap]. *)
let wrap_routes wrap routes =
  CCList.map (fun (meth, route) -> (meth, Brtl_rtng.Route.Route.map wrap route)) routes

(* The routes of a started service, each running in the service's wrapper. *)
let service_routes (Sgs_service.Started ((module M), t)) = wrap_routes (M.wrap t) (M.routes t)

(* Runs the server with the build's services, and with its orchestration services when
   orchestration is enabled. The storage service is registered with the build's services, the config
   service among them, so every service loads both like any other dependency; the boot loads the
   values itself for the listener. The orchestration services register once the others are up, so
   their routes come after every other route. One of them refusing for good stops the server: only
   STATEGRAPH_ORCHESTRATION_ENABLED=false keeps them from running (RFD 3223, "The orchestration
   switch"). *)
let run_server ~services ~orchestration_services mgr =
  let open Abbs_fc.Infix_result_monad in
  let register services =
    Abbs_fc.Result.map_err
      ~f:(fun `Register_err -> `Start_err "SERVICE_MANAGER : could not register the services")
      (Sgs_svc_mngr.register' mgr services)
  in
  register ((module Sgs_service_storage) :: services)
  >>= fun () ->
  (* A service whose start never succeeds keeps this undetermined, so the boot waits here until
     every service is up. *)
  Sgs_svc_mngr.started mgr
  >>= fun () ->
  Abbs_fc.Result.all3
    (Sgs_svc_mngr.load ~name:Sgs_service_config.name Sgs_service_config.Ty mgr)
    (Sgs_svc_mngr.load ~name:Sgs_service_storage.name Sgs_service_storage.Ty mgr)
    (Sgs_svc_mngr.load ~name:Sgs_service_oauth2.name Sgs_service_oauth2.Ty mgr)
  >>= fun (config, storage, oauth2) ->
  (* With OAuth, a request whose user's group grants lapsed reads their groups again first. Without,
     there is no identity provider to read them from. *)
  let renew_groups =
    match
      CCOption.map2
        (Sgs_service_auth_group_renewal.Renewer.of_oauth2 config)
        (Sgs_config.oauth2 config)
        (Sgs_service_oauth2.provider oauth2)
    with
    | Some renewer -> Sgs_service_auth_group_renewal.renew_on_use ~renewer storage
    | None -> fun _user_id -> Abbs_fc.unit
  in
  print_endline (Sgs_config.show config);
  (match Sgs_config.orchestration_enabled config with
    | true -> (
        register orchestration_services
        >>= fun () ->
        let open Abb.Future.Infix_monad in
        Sgs_svc_mngr.started mgr
        >>= function
        | Ok () -> Abbs_fc.return_ok ()
        | Error (`Start_fatal_err msg) ->
            Abbs_fc.return_err
              (`Start_fatal_err
                 (Printf.sprintf
                    "Orchestration failed to start: %s. Fix it, or set \
                     STATEGRAPH_ORCHESTRATION_ENABLED=false to turn orchestration off."
                    msg)))
    | false -> Abbs_fc.return_ok ())
  >>= fun () ->
  Abbs_fc.Result.map_err
    ~f:(fun `Routes_err -> `Start_err "SERVICE_MANAGER : could not collect the routes")
    (Sgs_svc_mngr.routes mgr service_routes)
  >>= fun routes ->
  Abb.Future.map (fun () -> Ok ()) (Sgs_server.run ~renew_groups ~routes config storage)

(* A service whose stop never ends must not keep the process from exiting, so the stop is bounded. *)
let stop_timeout = 10.0

let stop_services mgr =
  let open Abb.Future.Infix_monad in
  Abbs_fc.timeout ~timeout:(Abb.Sys.sleep stop_timeout) (Sgs_svc_mngr.stop mgr)
  >>| function
  | `Ok () -> `Stopped
  | `Timeout ->
      Logs.err (fun m ->
          m "SERVICE_MANAGER : the services did not stop within %.0fs, exiting anyway" stop_timeout);
      `Timeout

(* Stopping the manager stops the services it started, whether the server ran or the boot failed. *)
let server' ~services ~orchestration_services =
  let run () =
    let open Abb.Future.Infix_monad in
    Sgs_svc_mngr.start ()
    >>= function
    | Error `Start_err -> Abbs_fc.return_err (`Start_err "Could not start the service manager")
    | Ok mgr ->
        Abbs_fc.on_failure
          (fun () -> run_server ~services ~orchestration_services mgr)
          ~failure:(fun () -> Abb.Future.map (fun (`Stopped | `Timeout) -> ()) (stop_services mgr))
        >>= fun result -> stop_services mgr >>| fun (`Stopped | `Timeout) -> result
  in
  let result = Abb.Scheduler.run_with_state run in
  match result with
  | `Det (Ok ()) -> ()
  | `Det (Error (#Sgs_service.start_err as err)) ->
      Logs.err (fun m -> m "%a" Sgs_service.pp_start_err err);
      exit 1
  | `Aborted -> assert false
  | `Exn (exn, bt_opt) ->
      Logs.err (fun m -> m "%s" (Printexc.to_string exn));
      CCOption.iter
        (fun bt -> Logs.err (fun m -> m "%s" (Printexc.raw_backtrace_to_string bt)))
        bt_opt;
      assert false

(* Planning a large configuration allocates heavily and keeps little of it: on a reconstruction of a
   customer configuration (220 calls of one module, 2.9MB of state) the live heap stays near 200MB
   while resident memory peaks near 900MB at the default [space_overhead] of 120, the rest being
   garbage the major GC has not reclaimed yet. A lower [space_overhead] makes it collect sooner:
   measured on that configuration, 80 brings the peak to ~710MB (20% reduction) and
   40 to ~650MB (25% reduction), with no measurable change in the server's CPU time or the plan's duration.

   Set here rather than left to OCAMLRUNPARAM so every server gets it, the server image setting
   OCAMLRUNPARAM=b for backtraces included, and skipped when OCAMLRUNPARAM sets [o] itself. *)
let server ~services ~orchestration_services () =
  let sets_space_overhead =
    CCOption.exists
      (fun param -> CCList.exists (CCString.prefix ~pre:"o=") (CCString.split_on_char ',' param))
      (Sys.getenv_opt "OCAMLRUNPARAM")
  in
  if not sets_space_overhead then Gc.set { (Gc.get ()) with Gc.space_overhead = 40 };
  server' ~services ~orchestration_services

(* The migrations do not read who supplies the GitHub App, so the
     configuration takes the default. *)
let migrate () =
  match Sgs_config.create () with
  | Ok config -> (
      let run () =
        let open Abb.Future.Infix_monad in
        Sgs_storage.create config
        >>= fun storage ->
        let open Abbs_fc.Infix_result_monad in
        (* The layout comes before any migration (RFD 3223): on a Terrateam database, the
           Stategraph list would collide with the orchestration tables in [public]. *)
        Abbs_fc.Result.map_err
          ~f:(fun err -> `Layout_err err)
          (Sgs_cli_lib_layout.run config storage)
        >>= fun layout ->
        (* Each step ends with its tests (RFD 3223, "Post-conditions"). *)
        Abbs_fc.Result.map_err
          ~f:(fun err -> `Postcondition_err err)
          (Sgs_cli_lib_postconditions.after_layout config storage layout)
        >>= fun () ->
        Sgs_migrations.run config storage
        >>= fun () ->
        Abbs_fc.Result.map_err
          ~f:(fun err -> `Postcondition_err err)
          (Sgs_cli_lib_postconditions.after_migrate storage)
      in
      print_endline (Sgs_config.show config);
      match Abb.Scheduler.run_with_state run with
      | `Det (Ok ()) -> Logs.info (fun m -> m "Migration complete")
      | `Det (Error (`Migration_err (#Pgsql_io.err as err))) ->
          Logs.err (fun m -> m "Migration failed");
          Logs.err (fun m -> m "%s" (Pgsql_io.show_err err));
          exit 1
      | `Det (Error (`Migration_err (#Pgsql_pool.err as err))) ->
          Logs.err (fun m -> m "Migration failed");
          Logs.err (fun m -> m "%s" (Pgsql_pool.show_err err));
          exit 1
      | `Det (Error (`Migration_err (`Mql_err err))) ->
          Logs.err (fun m -> m "Migration failed - MQL could not read the migration");
          Logs.err (fun m -> m "%s" (Mql.Ast.show_err err));
          exit 1
      | `Det (Error (`Consistency_err consistency)) ->
          Logs.err (fun m ->
              m
                "Migration failed - inconsistent migrations: %s"
                (Data_mig.Error.Consistency.to_string consistency));
          exit 1
      | `Det (Error (`Config_err err)) ->
          Logs.err (fun m -> m "Migration failed - the orchestration configuration");
          Logs.err (fun m -> m "%s" (Terrat_config.show_err err));
          exit 1
      | `Det (Error (`Layout_err err)) ->
          Logs.err (fun m -> m "Migration failed - layout of the databases");
          Logs.err (fun m -> m "%a" Sgs_cli_lib_layout.pp_err err);
          exit 1
      | `Det (Error (`Postcondition_err err)) ->
          Logs.err (fun m -> m "Migration failed - a test of a step");
          Logs.err (fun m -> m "%a" Sgs_cli_lib_postconditions.pp_err err);
          exit 1
      | `Aborted -> assert false
      | `Exn (exn, bt_opt) ->
          Logs.err (fun m -> m "%s" (Printexc.to_string exn));
          CCOption.iter
            (fun bt -> Logs.err (fun m -> m "%s" (Printexc.raw_backtrace_to_string bt)))
            bt_opt;
          assert false)
  | Error (#Sgs_config.err as err) ->
      Logs.err (fun m -> m "Config file failed to load %a" Sgs_config.pp_err err);
      exit 1

let cmds ~services ~orchestration_services =
  Cmdline.
    [
      server_cmd (server ~services ~orchestration_services);
      migrate_cmd migrate;
      version_cmd;
      Sgs_cli_lib_test.cmd logs;
    ]

let main ~services ~orchestration_services =
  Random.self_init ();
  Mirage_crypto_rng_unix.use_default ();
  let info =
    Cmdliner.Cmd.info ~doc:"Operate the Stategraph server" (Filename.basename Sys.argv.(0))
  in
  exit
  @@ Cmdliner.Cmd.eval
  @@ Cmdliner.Cmd.group ~default:Cmdline.default_cmd info (cmds ~services ~orchestration_services)

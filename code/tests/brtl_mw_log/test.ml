module Oth_abb = Oth_abb.Make (Abb)
module Fc = Abbs_fc

let tags = [ "brtl_mw_log" ]

(* The lines that the request log writes while [f] runs. *)
let with_captured f =
  let lines = ref [] in
  let previous_reporter = Logs.reporter () in
  let previous_level = Logs.level () in
  let report src _level ~over k msgf =
    msgf (fun ?header:_ ?tags:_ fmt ->
        Format.kasprintf
          (fun line ->
            if CCString.equal (Logs.Src.name src) "brtl_mw_log" then lines := line :: !lines;
            over ();
            k ())
          fmt)
  in
  Fc.protect_finally
    ~setup:(fun () ->
      Logs.set_level ~all:true (Some Logs.Info);
      Logs.set_reporter { Logs.report };
      Abb.Future.return lines)
    ~finally:(fun _ ->
      Logs.set_reporter previous_reporter;
      Logs.set_level ~all:true previous_level;
      Abb.Future.return ())
    f

(* A session whose only valid token is ["valid"]. *)
let session_config =
  let load token = Abb.Future.return (if CCString.equal token "valid" then Some () else None) in
  let store _ _ _ = Abb.Future.return "" in
  {
    Brtl_mw_session.Config.key = Brtl_mw_session.create_key ();
    cookie = None;
    bearer = Some { Brtl_mw_session.Config.Bearer.load; store };
  }

let respond ctx = Brtl_ctx.set_response (Brtl_rspnc.create ~status:`OK "") ctx

(* The end of the log line of a request, which [Brtl.run] would write for it. *)
let logged ?token ~mw ~handler body =
  let open Abb.Future.Infix_monad in
  let headers =
    Cohttp.Header.of_list
      (CCOption.map_or ~default:[] (fun token -> [ ("authorization", "Bearer " ^ token) ]) token)
  in
  let ctx =
    Brtl_ctx.create "test" (Cohttp.Request.make ~meth:`POST ~headers (Uri.of_string "/upload"))
  in
  with_captured (fun lines ->
      Brtl_mw.exec_pre_handler ctx mw
      >>= function
      | Brtl_mw.Pre_handler.Stop _ -> Oth.Assert.false_ "the request was stopped"
      | Brtl_mw.Pre_handler.Cont ctx -> (
          handler (Brtl_ctx.set_body body ctx)
          >>= fun ctx ->
          Brtl_mw.exec_post_handler ctx mw
          >>| fun _ ->
          match !lines with
          | [ line ] ->
              let fields = CCString.Split.list_cpy ~by:" : " line in
              CCString.concat " " (CCList.drop (CCList.length fields - 3) fields)
          | lines -> Oth.Assert.false_ (Printf.sprintf "%d log lines" (CCList.length lines))))

let log = Brtl_mw_log.(create (Config.make ()))

let test_middleware =
  Oth_abb.test ~tags ~name:"the line has the body size and the session of the middleware" (fun () ->
      let open Abb.Future.Infix_monad in
      let mw = Brtl_mw.create [ log; Brtl_mw_session.create session_config ] in
      let logged ?token body =
        logged ?token ~mw ~handler:(fun ctx -> Abb.Future.return (respond ctx)) body
      in
      logged ~token:"valid" "12345"
      >>= fun actual ->
      Oth_abb.Assert.Eq.string ~expected:"200 OK body=5 session=yes" ~actual;
      logged ~token:"expired" "123"
      >>= fun actual ->
      Oth_abb.Assert.Eq.string ~expected:"200 OK body=3 session=no" ~actual;
      logged ""
      >>| fun actual -> Oth_abb.Assert.Eq.string ~expected:"200 OK body=0 session=no" ~actual)

let test_wrapped_route =
  Oth_abb.test ~tags ~name:"the line has the session that a wrapped route loads" (fun () ->
      let open Abb.Future.Infix_monad in
      let mw = Brtl_mw.create [ log ] in
      let handler =
        Brtl_mw_session.wrap session_config (fun ctx -> Abb.Future.return (respond ctx))
      in
      logged ~token:"valid" ~mw ~handler "12345"
      >>= fun actual ->
      Oth_abb.Assert.Eq.string ~expected:"200 OK body=5 session=yes" ~actual;
      logged ~token:"expired" ~mw ~handler "12345"
      >>| fun actual -> Oth_abb.Assert.Eq.string ~expected:"200 OK body=5 session=no" ~actual)

let () =
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Abbs_fc.return_ok ())
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () -> Oth_abb.serial [ test_middleware; test_wrapped_route ])

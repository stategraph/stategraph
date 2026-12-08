let src = Logs.Src.create "layout"

module Logs = (val Logs.src_log src : Logs.LOG)

type schema =
  [ `Public
  | `Orchestration
  ]
[@@deriving show]

type t =
  [ `E
  | `S
  | `T
  | `St of schema
  | `Copied
  | `Merging
  | `G
  ]
[@@deriving show]

type err =
  [ `Layout_refused of string
  | `Config_err of
    (Terrat_config.err
    [@printer fun fmt err -> Format.pp_print_string fmt (Terrat_config.show_err err)])
  | `Orchestration_db_err of string
  | `Migrations_err of Sgs_migrations.err
  | Pgsql_io.err
  | Pgsql_pool.err
  ]
[@@deriving show]

module Sql = struct
  (* [public.tenants] is created by the first Stategraph migration, and
     [github_installations] by the second orchestration migration.  No release before R creates
     the schema [orchestration]. *)
  let probe_sql = Mql_sql.read [%blob "sql/layout_probe.sql"]

  let probe () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* stategraph *)
      Ret.boolean
      //
      (* orchestration in public *)
      Ret.boolean
      //
      (* orchestration in orchestration *)
      Ret.boolean
      /^ probe_sql)

  (* An ST copy that stopped before the copy leaves the orchestration tables of DB_NAME empty.  A
     start that stopped in the orchestration list leaves some of them only: a statement reads each
     one that exists. *)
  let orchestration_data_statements_sql =
    Mql_sql.read [%blob "sql/layout_orchestration_data_statements.sql"]

  let orchestration_data_statements () =
    Pgsql_io.Typed_sql.(sql // Ret.text /^ orchestration_data_statements_sql)

  let holds_rows db stmt =
    Pgsql_io.Prepared_stmt.fetch
      db
      Pgsql_io.Typed_sql.(sql // Ret.boolean /^ Pgsql_io.clean_string stmt)
      ~f:CCFun.id

  (* The statements that move the orchestration objects of [public] to [orchestration]: the tables,
     with their indexes, constraints, triggers, and owned sequences, then the views and the
     functions.  [format] quotes each name.  The members of an extension stay in [public]. *)
  let move_statements_sql = Mql_sql.read [%blob "sql/layout_move_statements.sql"]

  let move_statements () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* stmt *)
      Ret.text
      /^ move_statements_sql
      /% Var.(array (text "exclude")))

  (* The copy of the Stategraph tables that Stategraph Cloud makes before its merge
     ({!Sgs_merge_databases}). *)
  let copying_sql = Mql_sql.read "select to_regclass('merge_databases.manifest') is not null"
  let copying () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ copying_sql)

  (* The client sessions of the database user of this server, on the two databases of the merge of
     Stategraph Cloud, that are not of this server, whose pools mark theirs with [application_name]. *)
  let server_sessions_sql = Mql_sql.read [%blob "sql/layout_server_sessions.sql"]

  let server_sessions () =
    Pgsql_io.Typed_sql.(
      sql // Ret.text /^ server_sessions_sql /% Var.text "source" /% Var.text "application_name")

  let name_session_sql =
    Mql_sql.read "select set_config('application_name', $application_name, false)"

  let name_session () =
    Pgsql_io.Typed_sql.(sql // Ret.text /^ name_session_sql /% Var.text "application_name")

  (* MQL reads none of these statements, thus they run as text, as in the FDW reconcile. *)
  let create_schema = "create schema if not exists orchestration"

  (* The bridge of an S server that ran orchestration once.  CASCADE drops the user mappings and the
     foreign tables. *)
  let drop_bridge =
    [
      "drop server if exists terrateam_admin_fdw cascade";
      "drop server if exists terrateam_fdw cascade";
    ]

  (* The foreign schemas of the bridge, once empty: no object depends on them. *)
  let drop_empty_bridge_schemas_sql =
    Mql_sql.read [%blob "sql/layout_drop_empty_bridge_schemas.sql"]

  let drop_empty_bridge_schemas () =
    Pgsql_io.Typed_sql.(sql // Ret.text /^ drop_empty_bridge_schemas_sql)

  (* The client sessions on the database that are not of this server, whose pools mark theirs with
     [application_name] (RFD 3223, "T to G"). *)
  let other_sessions_sql = Mql_sql.read [%blob "sql/layout_other_sessions.sql"]

  let other_sessions () =
    Pgsql_io.Typed_sql.(sql // Ret.text /^ other_sessions_sql /% Var.text "application_name")

  let execute db stmt =
    Pgsql_io.Prepared_stmt.execute db Pgsql_io.Typed_sql.(sql /^ Pgsql_io.clean_string stmt)
end

(* Where a database holds the orchestration tables: [`Public] before their move,
   [`Orchestration] after it.  [`Several] matches no layout. *)
let orchestration ~public ~orchestration =
  match (public, orchestration) with
  | false, false -> `None
  | true, false -> `Public
  | false, true -> `Orchestration
  | true, true -> `Several

(* What a database holds: whether it has the Stategraph tables, and where its orchestration
   tables are. *)
let probe db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch db (Sql.probe ()) ~f:(fun stategraph public orchestration' ->
      (stategraph, orchestration ~public ~orchestration:orchestration'))
  >>= function
  | row :: _ -> Abbs_fc.return_ok row
  | [] -> Abbs_fc.return_err (`Bad_result [])

let first = function
  | true :: _ -> true
  | false :: _ | [] -> false

(* What the database of DB_NAME holds beside its orchestration tables in [orchestration]: the copy
   of Stategraph Cloud, whose orchestration tables are there since #3943, the merge marker of a
   complete ST copy, or no orchestration data. *)
let copy_state db = function
  | `Orchestration -> (
      let open Abbs_fc.Infix_result_monad in
      Pgsql_io.Prepared_stmt.fetch db (Sql.copying ()) ~f:CCFun.id
      >>= function
      | copying when first copying -> Abbs_fc.return_ok `Copying
      | _ -> (
          Sgs_cli_lib_merge.merged db
          >>= function
          | true -> Abbs_fc.return_ok `Merged
          | false ->
              Pgsql_io.Prepared_stmt.fetch db (Sql.orchestration_data_statements ()) ~f:CCFun.id
              >>= fun stmts ->
              Abbs_fc.List_result.map ~f:(Sql.holds_rows db) stmts
              >>| fun data -> if CCList.exists first data then `Data else `Empty))
  | `Public ->
      let open Abbs_fc.Infix_result_monad in
      Pgsql_io.Prepared_stmt.fetch db (Sql.copying ()) ~f:CCFun.id
      >>| fun copying -> if first copying then `Copying else `Empty
  | `None | `Several -> Abbs_fc.return_ok `Empty

let refuse msg = Error (`Layout_refused msg)

(* The table of RFD 3223, "Layout detection".  [d] is the database of DB_NAME, [o] the
   orchestration database when it is another one and holds tables.  Two databases with
   orchestration tables are an ST copy that completed, or one that stopped before the copy: the
   orchestration tables of DB_NAME then hold no data. *)
let classify ~d ~o =
  match (d, o) with
  | (true, (`Public | `Orchestration), `Copying), (None | Some `None) -> Ok `Merging
  | (true, `Public, _), _ ->
      refuse
        "The database of DB_NAME holds the Stategraph tables and orchestration tables in the \
         schema public. The server cannot tell them apart."
  | (_, `Several, _), _ | _, Some `Several ->
      refuse
        "A database holds orchestration tables in the schemas public and orchestration. The server \
         cannot tell which copy is current."
  | (_, `Orchestration, `Merged), Some (`Public | `Orchestration) -> Ok `Copied
  | (true, `Orchestration, `Empty), Some ((`Public | `Orchestration) as schema) -> Ok (`St schema)
  | (_, (`Public | `Orchestration), _), Some (`Public | `Orchestration) ->
      refuse
        "The databases of DB_NAME and TERRAT_DB_NAME both hold orchestration tables. The server \
         cannot tell which copy is current."
  | (false, `Public, _), (None | Some `None) -> Ok `T
  | (_, `Orchestration, _), (None | Some `None) -> Ok `G
  | (_, `None, _), Some ((`Public | `Orchestration) as schema) -> Ok (`St schema)
  | (true, `None, _), (None | Some `None) -> Ok `S
  | (false, `None, _), (None | Some `None) -> Ok `E

(* The SQLSTATE of an error that PostgreSQL sends at the login. *)
let sqlstate = function
  | `Unmatching_frame (Pgsql_codec.Frame.Backend.ErrorResponse { msgs } :: _) ->
      CCList.assoc_opt ~eq:Char.equal 'C' msgs
  | #Pgsql_io.create_err -> None

(* The orchestration database, when TERRAT_DB_NAME names another database than DB_NAME.  Only a
   database that does not exist (SQLSTATE 3D000) counts as missing.  Any other error stops the start:
   a server that guessed on a network error could create a second, empty orchestration schema. *)
let with_orchestration_db config ~f =
  let open Abb.Future.Infix_monad in
  match Sgs_terrat_config.create () with
  | Error err -> Abbs_fc.return_err (`Config_err err)
  | Ok terrat
    when CCString.equal (Terrat_config.db terrat) (Sgs_config.db config)
         && CCString.equal (Terrat_config.db_host terrat) (Sgs_config.db_host config) ->
      Abbs_fc.return_ok None
  | Ok terrat -> (
      Abbs_fc.timeout
        ~timeout:(Abb.Sys.sleep (Terrat_config.db_connect_timeout terrat))
        (Pgsql_io.create
           ~tls_config:(`Prefer (Terrat_storage.tls_config ()))
           ~passwd:(Terrat_config.db_password terrat)
           ~port:(Terrat_config.db_port terrat)
           ~host:(Terrat_config.db_host terrat)
           ~user:(Terrat_config.db_user terrat)
           (Terrat_config.db terrat))
      >>= function
      | `Ok (Ok db) ->
          Abbs_fc.with_finally (fun () -> f db) ~finally:(fun () -> Pgsql_io.destroy db)
      | `Ok (Error err) when CCOption.equal CCString.equal (sqlstate err) (Some "3D000") ->
          Abbs_fc.return_ok None
      | `Ok (Error err) ->
          Abbs_fc.return_err
            (`Orchestration_db_err
               (Printf.sprintf
                  "Could not connect to the orchestration database %s: %s"
                  (Terrat_config.db terrat)
                  (Pgsql_io.show_create_err err)))
      | `Timeout ->
          Abbs_fc.return_err
            (`Orchestration_db_err
               (Printf.sprintf
                  "Timed out connecting to the orchestration database %s"
                  (Terrat_config.db terrat))))

(* Moves the orchestration objects of [public] to [orchestration], in one transaction.  Of two
   starts that move at once, the second fails on [create schema orchestration] and changes nothing:
   its next start finds the objects in [orchestration].  With [~guard], the move of T, it
   refuses while another session is connected to the database: a Terrateam server that still runs
   would read and write the Stategraph tables through its default path (RFD 3223, "T to G"). *)
let move ?(guard = false) db =
  Pgsql_io.tx db ~f:(fun () ->
      let open Abbs_fc.Infix_result_monad in
      probe db
      >>= function
      | _, `Public ->
          (if guard then
             Pgsql_io.Prepared_stmt.fetch
               db
               (Sql.other_sessions ())
               ~f:CCFun.id
               Sgs_storage.application_name
           else Abbs_fc.return_ok [])
          >>= (function
          | [] -> Abbs_fc.return_ok ()
          | sessions ->
              Abb.Future.return
                (refuse
                   (Printf.sprintf
                      "Other sessions are connected to the database of DB_NAME: %s. The conversion \
                       moves the Terrateam tables, and a Terrateam server that still runs would \
                       then read and write the Stategraph tables. Stop the Terrateam server, close \
                       the other sessions, and start again. This start changed nothing."
                      (CCString.concat "; " sessions))))
          >>= fun () ->
          Sql.execute db Sql.create_schema
          >>= fun () ->
          Pgsql_io.Prepared_stmt.fetch db (Sql.move_statements ()) ~f:CCFun.id []
          >>= fun stmts ->
          Abbs_fc.List_result.iter ~f:(Sql.execute db) stmts
          >>| fun () ->
          Logs.info (fun m ->
              m "Moved %d orchestration objects to the schema orchestration" (CCList.length stmts))
      | _, (`Orchestration | `None | `Several) -> Abbs_fc.return_ok ())

(* The bridge of a stale S goes, with its foreign schemas once they are empty.  The one list
   creates the orchestration tables in [orchestration]: its Stategraph list ends with
   [create-schema-orchestration]. *)
let drop_bridge_in_tx db =
  let open Abbs_fc.Infix_result_monad in
  Abbs_fc.List_result.iter ~f:(Sql.execute db) Sql.drop_bridge
  >>= fun () ->
  Pgsql_io.Prepared_stmt.fetch db (Sql.drop_empty_bridge_schemas ()) ~f:CCFun.id
  >>= fun stmts -> Abbs_fc.List_result.iter ~f:(Sql.execute db) stmts

let drop_bridge db = Pgsql_io.tx db ~f:(fun () -> drop_bridge_in_tx db)

(* STATEGRAPH_MERGE_FROM_DB names the source of the merge of Stategraph Cloud.  Its copy is the
   layout [`Merging], and [`G] once its switch committed: a start that stopped after the switch
   finds the Stategraph tables beside the orchestration tables, and goes on.  Any other layout is a
   database that the copy did not reach, whose conversion would leave the Stategraph tables of the
   source behind. *)
let check_merge_from config ~stategraph layout =
  match Sgs_config.merge_from_db config with
  | None -> Ok layout
  | Some source -> (
      match layout with
      | `Merging -> Ok layout
      | `G when stategraph -> Ok layout
      | `E | `S | `T | `St _ | `Copied | `G ->
          refuse
            (Printf.sprintf
               "STATEGRAPH_MERGE_FROM_DB names %s, the database of the Stategraph tables of the \
                merge of Stategraph Cloud, but the database of DB_NAME does not hold their copy \
                (layout %s): its conversion would leave them behind. Set DB_NAME to the \
                orchestration database that the copy fills (STATEGRAPH_MERGE_INTO_DB of the \
                release before R), or unset STATEGRAPH_MERGE_FROM_DB. This start changed nothing."
               source
               (show layout)))

(* The second database is read whatever STATEGRAPH_ORCHESTRATION_ENABLED says: the one list
   creates the orchestration tables in every database, and a server with orchestration off must
   not get an empty orchestration schema beside the tables of its other database. *)
let detect config storage =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_pool.with_conn storage ~f:Sgs_migrations.past_frozen
  >>= function
  (* The conversion completed at an earlier start.  TERRAT_DB_* is not read: a stale value cannot
     stop the start, and a database that holds orchestration tables later is not taken for an ST
     copy that stopped. *)
  | true ->
      Logs.info (fun m ->
          m
            "The database of DB_NAME converted at an earlier start: the server does not read the \
             database of TERRAT_DB_NAME, and TERRAT_DB_* can be removed");
      Abbs_fc.return_ok `G
  | false ->
      Pgsql_pool.with_conn storage ~f:(fun db ->
          probe db
          >>= fun (stategraph, orchestration) ->
          copy_state db orchestration >>| fun copy -> (stategraph, orchestration, copy))
      >>= fun ((stategraph, _, _) as d) ->
      with_orchestration_db config ~f:(fun db ->
          let open Abbs_fc.Infix_result_monad in
          probe db >>| fun (_, orchestration) -> Some orchestration)
      >>= fun o ->
      Abb.Future.return (CCResult.flat_map (check_merge_from config ~stategraph) (classify ~d ~o))

(* A refusal of the copy is a refusal of the layout. *)
let merge_err = function
  | `Merge_err msg -> `Layout_refused msg
  | (`Layout_refused _ | `Config_err _ | `Orchestration_db_err _ | #Pgsql_io.err | #Pgsql_pool.err)
    as err -> err

(* Every release from R on converts every layout at start (RFD 3223): T moves its orchestration
   tables in place, ST copies the orchestration tables of its other database into the database of
   DB_NAME.  The size check comes before any write. *)
(* A pool on the database of the Stategraph tables, whose sessions carry the application name of
   this server: the guard of the switch counts the others. *)
let source_pool config db =
  let tls_config = Otls.Tls_config.create () in
  Otls.Tls_config.insecure_noverifycert tls_config;
  Otls.Tls_config.insecure_noverifyname tls_config;
  Pgsql_pool.create
    ?port:(Sgs_config.db_port config)
    ~tls_config:(`Prefer tls_config)
    ~passwd:(Sgs_config.db_password config)
    ~on_connect:(fun conn ->
      let open Abbs_fc.Infix_result_monad in
      Pgsql_io.Prepared_stmt.fetch
        conn
        (Sql.name_session ())
        ~f:CCFun.id
        Sgs_storage.application_name
      >>| fun (_ : string list) -> ())
    ~connect_timeout:(Sgs_config.db_connect_timeout config)
    ~host:(Sgs_config.db_host config)
    ~user:(Sgs_config.db_user config)
    ~max_conns:2
    db

let merge_databases_err = function
  | `Merge_databases_err msg -> `Layout_refused msg
  | (#Pgsql_io.err | #Pgsql_pool.err) as err -> err

(* The merge of Stategraph Cloud (RFD 3223, "ST to G on Stategraph Cloud"): the servers of the
   release before R copied the Stategraph tables into [public] of the database of DB_NAME, beside
   the orchestration tables, which are in [orchestration] since #3943.  This start catches up a last
   time, then, in one transaction, moves the orchestration objects that [public] still holds to
   [orchestration], leaving the copied tables in [public], and completes the copy: a failure before
   the commit leaves the databases as the copy left them. *)
let cloud_merge config storage =
  match Sgs_config.merge_from_db config with
  | None ->
      Abb.Future.return
        (refuse
           "The database of DB_NAME holds the copy of the Stategraph tables that Stategraph Cloud \
            makes before its merge (the schema merge_databases), beside the orchestration tables. \
            Set STATEGRAPH_MERGE_FROM_DB to the database of the Stategraph tables: the first start \
            of R catches it up, then switches.")
  | Some source ->
      let open Abb.Future.Infix_monad in
      source_pool config source
      >>= fun src ->
      Abbs_fc.with_finally
        ~finally:(fun () -> Pgsql_pool.destroy src)
        (fun () ->
          let open Abbs_fc.Infix_result_monad in
          Pgsql_pool.with_conn storage ~f:(fun db ->
              Pgsql_io.Prepared_stmt.fetch
                db
                (Sql.server_sessions ())
                ~f:CCFun.id
                source
                Sgs_storage.application_name)
          >>= (function
          | [] -> Abbs_fc.return_ok ()
          | sessions ->
              Abb.Future.return
                (refuse
                   (Printf.sprintf
                      "Other sessions of the database user of this server are connected: %s. A \
                       server of a release before R that still runs would write rows that the \
                       switch leaves behind. Scale stategraph-app to zero \
                       (docs/merge-databases.md, step 3), then start again. This start changed \
                       nothing."
                      (CCString.concat "; " sessions))))
          >>= fun () ->
          Abbs_fc.Result.map_err
            ~f:merge_databases_err
            (Sgs_merge_databases.final ~src ~dst:storage ())
          >>= fun () ->
          Pgsql_pool.with_conn storage ~f:(fun dst_db ->
              Pgsql_pool.with_conn src ~f:(fun src_db ->
                  Pgsql_io.tx dst_db ~f:(fun () ->
                      Sgs_merge_databases.ahead dst_db
                      >>= fun ahead ->
                      Sql.execute dst_db Sql.create_schema
                      >>= fun () ->
                      Pgsql_io.Prepared_stmt.fetch dst_db (Sql.move_statements ()) ~f:CCFun.id ahead
                      >>= fun stmts ->
                      Abbs_fc.List_result.iter ~f:(Sql.execute dst_db) stmts
                      >>= fun () ->
                      Logs.info (fun m ->
                          m
                            "Moved %d orchestration objects to the schema orchestration"
                            (CCList.length stmts));
                      Abbs_fc.Result.map_err
                        ~f:merge_databases_err
                        (Sgs_merge_databases.switch ~src_db ~dst_db)))))

let convert config storage layout =
  let open Abbs_fc.Infix_result_monad in
  match layout with
  | `T -> Pgsql_pool.with_conn storage ~f:(move ~guard:true)
  | `St schema ->
      Abbs_fc.Result.map_err
        ~f:merge_err
        (with_orchestration_db config ~f:(fun db ->
             let open Abbs_fc.Infix_result_monad in
             Sgs_cli_lib_merge.check_size config db schema
             >>= fun () ->
             (match schema with
               | `Public -> move db
               | `Orchestration -> Abbs_fc.return_ok ())
             >>| CCOption.return))
      >>= fun (_ : unit option) ->
      (* The bridge goes in the transaction of the copy: a copy that fails leaves it. *)
      Abbs_fc.Result.map_err
        ~f:merge_err
        (Sgs_cli_lib_merge.run config storage ~drop_bridge:drop_bridge_in_tx)
  | `Copied ->
      Abbs_fc.Result.map_err ~f:merge_err (Sgs_cli_lib_merge.retire ())
      >>| fun () ->
      Logs.info (fun m ->
          m "The orchestration database of TERRAT_DB_NAME is the old copy; it can be dropped")
  (* The one list creates the schema [orchestration] and the orchestration tables in every
     database, also where orchestration is off.  On S, the bridge goes in the transaction of the
     frozen lists: a start that stops in them leaves the database as the release before R left it,
     and a server of that release starts on it again. *)
  | `S ->
      Pgsql_pool.with_conn storage ~f:(fun db ->
          Pgsql_io.tx db ~f:(fun () ->
              drop_bridge_in_tx db
              >>= fun () ->
              Abbs_fc.Result.map_err
                ~f:(fun err -> `Migrations_err err)
                (Sgs_migrations.run_frozen config storage db)))
      >>| fun () ->
      Logs.info (fun m -> m "The orchestration tables are in the schema orchestration of DB_NAME")
  | `E ->
      Pgsql_pool.with_conn storage ~f:drop_bridge
      >>| fun () ->
      Logs.info (fun m -> m "The orchestration tables are in the schema orchestration of DB_NAME")
  | `Merging -> cloud_merge config storage
  | `G -> Abbs_fc.return_ok ()

let run config storage =
  let open Abbs_fc.Infix_result_monad in
  detect config storage
  >>= fun layout ->
  Logs.info (fun m -> m "Layout %a" pp layout);
  convert config storage layout >>| fun () -> layout

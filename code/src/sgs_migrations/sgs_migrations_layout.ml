let src = Logs.Src.create "layout"

module Logs = (val Logs.src_log src : Logs.LOG)

type place =
  [ `None
  | `Public
  | `Orchestration
  | `Several
  ]
[@@deriving show]

type err =
  [ `Layout_refused of string
  | Pgsql_io.err
  ]
[@@deriving show]

module Sql = struct
  (* [public.tenants] is created by the first Stategraph migration, and [github_installations] by
     the second orchestration migration. *)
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

  (* [format] quotes each name of the statements. *)
  let move_statements_sql = Mql_sql.read [%blob "sql/layout_move_statements.sql"]

  let move_statements () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* stmt *)
      Ret.text
      /^ move_statements_sql
      /% Var.(array (text "exclude")))

  let copying_sql = Mql_sql.read "select to_regclass('merge_databases.manifest') is not null"
  let copying () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ copying_sql)
  let retired_sql = Mql_sql.read "select to_regnamespace('premerge') is not null"
  let retired () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ retired_sql)
  let other_sessions_sql = Mql_sql.read [%blob "sql/layout_other_sessions.sql"]

  let other_sessions () =
    Pgsql_io.Typed_sql.(sql // Ret.text /^ other_sessions_sql /% Var.text "application_name")

  (* MQL reads no [create schema], thus it runs as text. *)
  let create_schema = "create schema if not exists orchestration"

  let execute db stmt =
    Pgsql_io.Prepared_stmt.execute db Pgsql_io.Typed_sql.(sql /^ Pgsql_io.clean_string stmt)
end

let place ~public ~orchestration =
  match (public, orchestration) with
  | false, false -> `None
  | true, false -> `Public
  | false, true -> `Orchestration
  | true, true -> `Several

let first = function
  | true :: _ -> true
  | false :: _ | [] -> false

let probe db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch db (Sql.probe ()) ~f:(fun stategraph public orchestration ->
      (stategraph, place ~public ~orchestration))
  >>= function
  | row :: _ -> Abbs_fc.return_ok row
  | [] -> Abbs_fc.return_err (`Bad_result [])

let copying db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch db (Sql.copying ()) ~f:CCFun.id >>| first

let retired db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch db (Sql.retired ()) ~f:CCFun.id >>| first

let move_objects ~exclude db =
  let open Abbs_fc.Infix_result_monad in
  Sql.execute db Sql.create_schema
  >>= fun () ->
  Pgsql_io.Prepared_stmt.fetch db (Sql.move_statements ()) ~f:CCFun.id exclude
  >>= fun stmts ->
  Abbs_fc.List_result.iter ~f:(Sql.execute db) stmts
  >>| fun () ->
  Logs.info (fun m ->
      m "Moved %d orchestration objects to the schema orchestration" (CCList.length stmts))

let refuse_other_sessions = function
  | [] -> Abbs_fc.return_ok ()
  | sessions ->
      Abbs_fc.return_err
        (`Layout_refused
           (Printf.sprintf
              "Other sessions are connected to the database of DB_NAME: %s. The conversion moves \
               the Terrateam tables, and a Terrateam server that still runs would then read and \
               write the Stategraph tables. Stop the Terrateam server, close the other sessions, \
               and start again. This start changed nothing."
              (CCString.concat "; " sessions)))

(* The guard and the move run in one transaction, after the probe: of two moves at once, the second
   fails on [create schema orchestration]. *)
let move ?guard db =
  Pgsql_io.tx db ~f:(fun () ->
      let open Abbs_fc.Infix_result_monad in
      probe db
      >>= function
      | _, `Public ->
          (match guard with
            | Some application_name ->
                Pgsql_io.Prepared_stmt.fetch db (Sql.other_sessions ()) ~f:CCFun.id application_name
                >>= refuse_other_sessions
            | None -> Abbs_fc.return_ok ())
          >>= fun () -> move_objects ~exclude:[] db
      | _, (`Orchestration | `None | `Several) -> Abbs_fc.return_ok ())

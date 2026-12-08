let src = Logs.Src.create "postconditions"

module Logs = (val Logs.src_log src : Logs.LOG)

type err =
  [ `Test_err of string
  | `Config_err of
    (Terrat_config.err
    [@printer fun fmt err -> Format.pp_print_string fmt (Terrat_config.show_err err)])
  | `Orchestration_db_err of string
  | Pgsql_io.err
  | Pgsql_pool.err
  ]
[@@deriving show]

module Test = struct
  type t = {
    name : string;
    guard : string option;  (** A query: the test runs only when it gives [true]. *)
    query : string;
  }

  (* MQL reads each query when the module loads. *)
  let v ?guard name query =
    { name; guard = CCOption.map Mql_sql.read guard; query = Mql_sql.read query }
end

let no_orchestration_in_public =
  Test.v
    "No orchestration table is left in public"
    "select to_regclass('public.github_installations') is null"

(* The kinds of objects that the move of T takes: no other kind is in the frozen histories. *)
let public_moved =
  Test.v
    "public holds no table, view, or routine, but the members of an extension"
    [%blob "sql/postconditions_public_moved.sql"]

let orchestration_tables =
  Test.v
    "The orchestration tables are tables of orchestration"
    {|select coalesce((select c.relkind = 'r' from pg_class c where c.oid = to_regclass('orchestration.github_installations')), false)|}

let stategraph_tables =
  Test.v
    "The Stategraph tables are tables of public"
    {|select coalesce((select c.relkind = 'r' from pg_class c where c.oid = to_regclass('public.tenants')), false)|}

let bridge_gone =
  Test.v
    "The bridge is gone"
    {|select not exists (select 1 from pg_foreign_server where srvname in ('terrateam_fdw', 'terrateam_admin_fdw'))|}

let one_history =
  Test.v
    ~guard:
      "select to_regclass('orchestration.migrations') is not null and \
       to_regclass('public.migrations') is not null"
    "The orchestration history is in one place only"
    "select not exists (select 1 from public.migrations where name like 'terrateam/%')"

(* In the database of TERRAT_DB_NAME. *)
let old_copy_in_premerge =
  Test.v
    "The database of TERRAT_DB_NAME holds its orchestration tables in premerge only"
    {|select to_regclass('premerge.github_installations') is not null and to_regclass('public.github_installations') is null and to_regclass('orchestration.github_installations') is null|}

let merge_state_gone =
  Test.v "The schema merge_databases is gone" "select to_regnamespace('merge_databases') is null"

let foreign_keys_valid =
  Test.v
    "Every foreign key of public is valid"
    {|select not exists (select 1 from pg_constraint where contype = 'f' and not convalidated and connamespace = 'public'::regnamespace)|}

let database_is_g =
  Test.v
    "The database is G"
    {|select coalesce((select c.relkind = 'r' from pg_class c where c.oid = to_regclass('public.tenants')), false) and coalesce((select c.relkind = 'r' from pg_class c where c.oid = to_regclass('orchestration.github_installations')), false)|}

let no_orchestration_history =
  Test.v
    "No orchestration.migrations is left"
    "select to_regclass('orchestration.migrations') is null"

(* [btree_gin] is not tested: an index names its operator classes by OID, thus it works in any
   schema. *)
let pgcrypto_in_public =
  Test.v
    "pgcrypto is in public"
    {|select exists (select 1 from pg_extension where extname = 'pgcrypto' and extnamespace = 'public'::regnamespace)|}

(* The functions that [pin-orchestration-trigger-search-path] pins.  A migration that pins or
   drops one changes the count. *)
let pinned_trigger_functions =
  Test.v
    "The 14 orchestration trigger functions are pinned"
    {|select count(*) = 14 from pg_proc where pronamespace = 'orchestration'::regnamespace and 'search_path=orchestration, public, pg_catalog' = any (proconfig)|}

let terrateam_admin_gone =
  Test.v "The schema terrateam_admin is gone" "select to_regnamespace('terrateam_admin') is null"

module Sql = struct
  let marker_sql = Mql_sql.read "select database from public.orchestration_merge"
  let marker () = Pgsql_io.Typed_sql.(sql // Ret.text /^ marker_sql)
  let names_sql = Mql_sql.read "select name from public.migrations order by date asc"
  let names () = Pgsql_io.Typed_sql.(sql // Ret.varchar /^ names_sql)
end

let first = function
  | true :: _ -> true
  | false :: _ | [] -> false

let layout_step = "the layout step"
let migrate_end = "the end of migrate"

let failed ~step msg =
  `Test_err (Printf.sprintf "A test of %s failed (RFD 3223, \"Post-conditions\"): %s" step msg)

let holds db text =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch db Pgsql_io.Typed_sql.(sql // Ret.boolean /^ text) ~f:CCFun.id
  >>| first

let check ~step db { Test.name; guard; query } =
  let open Abbs_fc.Infix_result_monad in
  CCOption.map_or ~default:(Abbs_fc.return_ok true) (holds db) guard
  >>= function
  | false -> Abbs_fc.return_ok ()
  | true -> (
      holds db query
      >>= function
      | true -> Abbs_fc.return_ok ()
      | false ->
          Abbs_fc.return_err
            (failed ~step (Printf.sprintf "%s. This query did not give true: %s" name query)))

let layout_tests = function
  | `E -> [ no_orchestration_in_public; bridge_gone; one_history ]
  | `S -> [ no_orchestration_in_public; stategraph_tables; bridge_gone; one_history ]
  | `T -> [ public_moved; orchestration_tables; bridge_gone; one_history ]
  | `G -> [ no_orchestration_in_public; orchestration_tables; bridge_gone; one_history ]
  | `St _ | `Copied ->
      [
        no_orchestration_in_public;
        orchestration_tables;
        stategraph_tables;
        bridge_gone;
        one_history;
      ]
  | `Merging ->
      [
        no_orchestration_in_public;
        orchestration_tables;
        stategraph_tables;
        bridge_gone;
        one_history;
        merge_state_gone;
        foreign_keys_valid;
      ]

(* The tests of a copy of ST, on both databases. *)
let after_copy config storage =
  match Sgs_terrat_config.create () with
  | Error err -> Abbs_fc.return_err (`Config_err err)
  | Ok terrat -> (
      let open Abbs_fc.Infix_result_monad in
      let database = Terrat_config.db terrat in
      Pgsql_pool.with_conn storage ~f:(fun db ->
          Pgsql_io.Prepared_stmt.fetch db (Sql.marker ()) ~f:CCFun.id)
      >>= (function
      | [ marked ] when CCString.equal marked database -> Abbs_fc.return_ok ()
      | marked ->
          Abbs_fc.return_err
            (failed
               ~step:layout_step
               (Printf.sprintf
                  "The merge marker names the database of TERRAT_DB_NAME, %s. It names: %s"
                  database
                  (CCString.concat ", " marked))))
      >>= fun () ->
      Sgs_cli_lib_layout.with_orchestration_db config ~f:(fun db_o ->
          check ~step:layout_step db_o old_copy_in_premerge >>| CCOption.return)
      >>= function
      | Some () -> Abbs_fc.return_ok ()
      | None ->
          Abbs_fc.return_err
            (failed
               ~step:layout_step
               (Printf.sprintf
                  "%s. The database %s does not exist any more"
                  old_copy_in_premerge.Test.name
                  database)))

let after_layout config storage layout =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_pool.with_conn storage ~f:(fun db ->
      Abbs_fc.List_result.iter ~f:(check ~step:layout_step db) (layout_tests layout))
  >>= fun () ->
  (match layout with
    | `St _ | `Copied -> after_copy config storage
    | `E | `S | `T | `Merging | `G -> Abbs_fc.return_ok ())
  >>| fun () -> Logs.info (fun m -> m "The tests of %s passed" layout_step)

(* The position of the first name that differs, with the two names there. *)
let rec first_difference idx = function
  | name :: names, expected :: list when CCString.equal name expected ->
      first_difference (idx + 1) (names, list)
  | names, list -> (idx, CCList.head_opt names, CCList.head_opt list)

let one_list names =
  match first_difference 0 (names, Sgs_migrations.names) with
  | _, None, None -> Abbs_fc.return_ok ()
  | idx, got, expected ->
      let show = CCOption.get_or ~default:"nothing" in
      Abbs_fc.return_err
        (failed
           ~step:migrate_end
           (Printf.sprintf
              "public.migrations holds the one list. At position %d, it holds %s, and the one list \
               %s"
              idx
              (show got)
              (show expected)))

let after_migrate storage =
  Pgsql_pool.with_conn storage ~f:(fun db ->
      let open Abbs_fc.Infix_result_monad in
      Abbs_fc.List_result.iter
        ~f:(check ~step:migrate_end db)
        [
          database_is_g;
          no_orchestration_history;
          pgcrypto_in_public;
          pinned_trigger_functions;
          terrateam_admin_gone;
        ]
      >>= fun () ->
      Pgsql_io.Prepared_stmt.fetch db (Sql.names ()) ~f:CCFun.id
      >>= one_list
      >>| fun () -> Logs.info (fun m -> m "The tests of %s passed" migrate_end))

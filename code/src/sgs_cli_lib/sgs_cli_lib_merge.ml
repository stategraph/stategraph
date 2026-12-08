let src = Logs.Src.create "merge"

module Logs = (val Logs.src_log src : Logs.LOG)

type err =
  [ `Merge_err of string
  | Pgsql_io.err
  | Pgsql_pool.err
  ]
[@@deriving show]

module Sql = struct
  (* The size of the orchestration tables, with their indexes and TOAST: the bytes that the copy
     moves. *)
  let size_mb_sql = Mql_sql.read [%blob "sql/merge_size_mb.sql"]
  let size_mb () = Pgsql_io.Typed_sql.(sql // Ret.integer /^ size_mb_sql /% Var.text "schema")
  let marker_sql = Mql_sql.read "select to_regclass('public.orchestration_merge') is not null"
  let marker () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ marker_sql)

  (* Whether the orchestration database still holds its tables in [orchestration]. *)
  let holds_tables_sql =
    Mql_sql.read
      {|select coalesce((select c.relkind = 'r' from pg_class c where c.oid = to_regclass('orchestration.github_installations')), false)|}

  let holds_tables () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ holds_tables_sql)

  (* The transactions of the orchestration database last the time of the copy, which the timeouts
     of its pool would end. *)
  let no_statement_timeout = Mql_sql.set ~local:true ~name:"statement_timeout" "0"
  let no_idle_tx_timeout = Mql_sql.set ~local:true ~name:"idle_in_transaction_session_timeout" "0"

  (* MQL reads none of the statements below, thus they run as text.  [format] quotes each name. *)
  let create_marker =
    "create table if not exists public.orchestration_merge (database text not null, merged_at \
     timestamptz not null default now())"

  let add_marker_sql =
    Mql_sql.read "insert into public.orchestration_merge (database) values ($database)"

  let add_marker () = Pgsql_io.Typed_sql.(sql /^ add_marker_sql /% Var.text "database")

  (* Every orchestration table: a partitioned table counts once, with its partitions. *)
  let tables =
    "from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = \
     'orchestration' and c.relkind in ('r', 'p') and not c.relispartition"

  (* In the orchestration database: a server of an earlier release that still runs can read the
     tables, and cannot write. *)
  let lock_statement_sql =
    "select 'lock table ' || string_agg(format('orchestration.%I', c.relname), ', ' order by \
     c.relname) || ' in exclusive mode' "
    ^ tables

  let lock_statement () = Pgsql_io.Typed_sql.(sql // Ret.text /^ lock_statement_sql)

  (* In the database of DB_NAME, in the transaction of the copy: for each orchestration table, a
     statement that gives its name, its rows, and the rows of the orchestration database, through
     the bridge. *)
  let count_statements_sql =
    "select format('select %L::text, (select count(*) from orchestration.%I), (select count(*) \
     from stategraph_merge.%I)', c.relname, c.relname, c.relname) "
    ^ tables

  let count_statements () = Pgsql_io.Typed_sql.(sql // Ret.text /^ count_statements_sql)

  let counts db stmt =
    Pgsql_io.Prepared_stmt.fetch
      db
      Pgsql_io.Typed_sql.(
        sql
        //
        (* table *)
        Ret.text
        //
        (* copied *)
        Ret.bigint
        //
        (* source *)
        Ret.bigint
        /^ Pgsql_io.clean_string stmt)
      ~f:(fun table copied source -> (table, copied, source))

  (* In the database of DB_NAME: the seeds of the one list go. *)
  let truncate_statement_sql =
    "select 'truncate ' || string_agg(format('orchestration.%I', c.relname), ', ' order by \
     c.relname) "
    ^ tables

  let truncate_statement () = Pgsql_io.Typed_sql.(sql // Ret.text /^ truncate_statement_sql)

  (* The user triggers maintain the [_map] and lock tables, which the copy writes too. *)
  let trigger_statements_sql =
    "select format('alter table orchestration.%I disable trigger user', c.relname), format('alter \
     table orchestration.%I enable trigger user', c.relname) "
    ^ tables
    ^ " and exists (select 1 from pg_trigger t where t.tgrelid = c.oid and not t.tgisinternal) \
       order by c.relname"

  let trigger_statements () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* disable *)
      Ret.text
      //
      (* enable *)
      Ret.text
      /^ trigger_statements_sql)

  (* In the orchestration database: each of its partitions, as a statement for the database of
     DB_NAME, with the same bounds.  The partitions of a partitioned index are in [pg_inherits] too,
     and their indexes come with the tables. *)
  let partition_statements_sql = Mql_sql.read [%blob "sql/merge_partition_statements.sql"]
  let partition_statements () = Pgsql_io.Typed_sql.(sql // Ret.text /^ partition_statements_sql)

  (* In the database of DB_NAME: the inserts of the copy, parents first.  A table comes after every
     table that its foreign keys name.  A stored generated column is left out, and the database
     computes it. *)
  let copy_statements_sql =
    {|with recursive
  tables as (
    select c.oid, c.relname
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'orchestration' and c.relkind in ('r', 'p') and not c.relispartition),
  fks as (
    select f.conrelid as child, f.confrelid as parent
    from pg_constraint f
    where f.contype = 'f' and f.conrelid <> f.confrelid
      and f.conrelid in (select oid from tables) and f.confrelid in (select oid from tables)),
  depth (oid, d) as (
    select t.oid, 0 from tables t
    union all
    select fks.child, depth.d + 1 from depth join fks on fks.parent = depth.oid where depth.d < 64),
  cols as (
    select a.attrelid, string_agg(quote_ident(a.attname), ', ' order by a.attnum) as list
    from pg_attribute a
    where a.attrelid in (select oid from tables) and a.attnum > 0 and not a.attisdropped
      and a.attgenerated = ''
    group by a.attrelid)
select format('insert into orchestration.%I (%s) select %s from stategraph_merge.%I',
              t.relname, cols.list, cols.list, t.relname)
from tables t
join (select oid, max(d) as d from depth group by oid) dd on dd.oid = t.oid
join cols on cols.attrelid = t.oid
order by dd.d, t.relname|}

  let copy_statements () = Pgsql_io.Typed_sql.(sql // Ret.text /^ copy_statements_sql)

  (* In the orchestration database: every table of [orchestration], its history included, moves to
     [premerge]. *)
  let retire_statements_sql = Mql_sql.read [%blob "sql/merge_retire_statements.sql"]
  let retire_statements () = Pgsql_io.Typed_sql.(sql // Ret.text /^ retire_statements_sql)

  let execute db stmt =
    Pgsql_io.Prepared_stmt.execute db Pgsql_io.Typed_sql.(sql /^ Pgsql_io.clean_string stmt)
end

let merge_err msg = Error (`Merge_err msg)

(* A single-quoted literal for an OPTIONS value. *)
let sql_literal v = "'" ^ CCString.replace ~which:`All ~sub:"'" ~by:"''" v ^ "'"

(* The server of the copy, in the database of DB_NAME: it reaches the orchestration database with
   the credentials of TERRAT_DB_*, at the host that the PostgreSQL server resolves
   (STATEGRAPH_FDW_HOST), and a foreign table for each of its orchestration tables. *)
let bridge_statements config terrat =
  [
    "create extension if not exists postgres_fdw";
    "drop server if exists stategraph_merge cascade";
    Printf.sprintf
      "create server stategraph_merge foreign data wrapper postgres_fdw options (host %s, port %s, \
       dbname %s, fetch_size '10000')"
      (sql_literal (Sgs_config.merge_fdw_host config))
      (sql_literal (CCInt.to_string (Sgs_config.merge_fdw_port config)))
      (sql_literal (Terrat_config.db terrat));
    Printf.sprintf
      "create user mapping for current_user server stategraph_merge options (user %s, password %s)"
      (sql_literal (Terrat_config.db_user terrat))
      (sql_literal (Terrat_config.db_password terrat));
    "drop schema if exists stategraph_merge cascade";
    "create schema stategraph_merge";
    "import foreign schema orchestration except (migrations) from server stategraph_merge into \
     stategraph_merge";
  ]

let drop_bridge_statements =
  [
    "drop server if exists stategraph_merge cascade";
    "drop schema if exists stategraph_merge cascade";
  ]

let execute_all db stmts = Abbs_fc.List_result.iter ~f:(Sql.execute db) stmts

let first = function
  | true :: _ -> true
  | false :: _ | [] -> false

let merged db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch db (Sql.marker ()) ~f:CCFun.id >>| first

let schema_name = function
  | `Public -> "public"
  | `Orchestration -> "orchestration"

let check_size config db schema =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch db (Sql.size_mb ()) ~f:CCFun.id (schema_name schema)
  >>= fun sizes ->
  let size_mb = CCOption.map_or ~default:0 Int32.to_int (CCList.head_opt sizes) in
  let limit_mb = Sgs_config.merge_size_limit_mb config in
  match (size_mb > limit_mb, Sgs_config.merge_above_size_limit config) with
  | false, _ | true, true ->
      Logs.info (fun m -> m "The orchestration database holds %d MB (limit %d MB)" size_mb limit_mb);
      Abbs_fc.return_ok ()
  | true, false ->
      Abb.Future.return
        (merge_err
           (Printf.sprintf
              "The orchestration database holds %d MB, above the limit of %d MB for a merge at \
               start. Set STATEGRAPH_MERGE_ABOVE_SIZE_LIMIT=true to merge at start anyway: the \
               start then lasts the time of a copy of that much data."
              size_mb
              limit_mb))

let migrations_err = function
  | `Migration_err (#Pgsql_io.err as err) -> `Merge_err (Pgsql_io.show_err err)
  | `Migration_err (#Pgsql_pool.err as err) -> `Merge_err (Pgsql_pool.show_err err)
  | `Migration_err (`Mql_err err) -> `Merge_err (Mql.Ast.show_err err)
  | `Consistency_err c -> `Merge_err (Data_mig.Error.Consistency.to_string c)
  | `Config_err err -> `Merge_err (Terrat_config.show_err err)

let without_timeouts db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.execute db Pgsql_io.Typed_sql.(sql /^ Sql.no_statement_timeout)
  >>= fun () -> Pgsql_io.Prepared_stmt.execute db Pgsql_io.Typed_sql.(sql /^ Sql.no_idle_tx_timeout)

(* A server of an earlier release that still runs then fails on a missing table instead of writing
   to the old orchestration database. *)
let move_to_premerge db_o =
  let open Abbs_fc.Infix_result_monad in
  Sql.execute db_o "create schema if not exists premerge"
  >>= fun () ->
  Pgsql_io.Prepared_stmt.fetch db_o (Sql.retire_statements ()) ~f:CCFun.id
  >>= fun moves -> execute_all db_o moves >>| fun () -> CCList.length moves

(* A pool of the orchestration path on the orchestration database. *)
let with_orchestration_storage terrat ~f =
  let open Abbs_fc.Infix_result_monad in
  Terrat_storage.try_create terrat
  >>= fun storage_o ->
  Abbs_fc.with_finally (fun () -> f storage_o) ~finally:(fun () -> Pgsql_pool.destroy storage_o)

let with_terrat ~f =
  match Sgs_terrat_config.create () with
  | Error err -> Abb.Future.return (merge_err (Terrat_config.show_err err))
  | Ok terrat -> f terrat

let retire () =
  with_terrat ~f:(fun terrat ->
      with_orchestration_storage terrat ~f:(fun storage_o ->
          Pgsql_pool.with_conn storage_o ~f:(fun db_o ->
              Pgsql_io.tx db_o ~f:(fun () ->
                  let open Abbs_fc.Infix_result_monad in
                  without_timeouts db_o
                  >>= fun () ->
                  Pgsql_io.Prepared_stmt.fetch db_o (Sql.holds_tables ()) ~f:CCFun.id
                  >>= function
                  | true :: _ ->
                      move_to_premerge db_o
                      >>| fun moved ->
                      Logs.warn (fun m ->
                          m
                            "The copy into the database of DB_NAME is complete. Moved %d tables of \
                             the orchestration database %s to the schema premerge"
                            moved
                            (Terrat_config.db terrat))
                  | false :: _ | [] -> Abbs_fc.return_ok ()))))

(* The test of the copy (RFD 3223, "Post-conditions") runs in its transaction: a failure rolls the
   copy back, and no merge marker lets a later start take the database for G. *)
let check_counts db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch db (Sql.count_statements ()) ~f:CCFun.id
  >>= fun stmts ->
  Abbs_fc.List_result.map ~f:(Sql.counts db) stmts
  >>= fun counts ->
  match
    CCList.filter
      (fun (_, copied, source) -> not (CCInt64.equal copied source))
      (CCList.flatten counts)
  with
  | [] -> Abbs_fc.return_ok ()
  | differ ->
      Abb.Future.return
        (merge_err
           (Printf.sprintf
              "A test of the copy failed (RFD 3223, \"Post-conditions\"): each orchestration table \
               has the rows of the orchestration database. %s. The copy rolled back, and the next \
               start copies again."
              (CCString.concat
                 "; "
                 (CCList.map
                    (fun (table, copied, source) ->
                      Printf.sprintf
                        "%s: %Ld rows copied, %Ld in the orchestration database"
                        table
                        copied
                        source)
                    differ))))

(* The copy, in one transaction of the database of DB_NAME.  It only reads the orchestration
   database, thus it commits once: when the commit fails, nothing changed, and the next start
   copies again. *)
(* The bridge lives in the transaction of the copy: a start that stops at any point leaves none. *)
(* The orchestration entries of the frozen lists set [search_path] for the rest of the transaction:
   the copy names every object with its schema, and gets back the path of the pool. *)
let reset_search_path = "select set_config('search_path', 'public', true)"

let copy config storage db_o db ~drop_bridge ~bridge ~database =
  Pgsql_io.tx db ~f:(fun () ->
      let open Abbs_fc.Infix_result_monad in
      without_timeouts db
      >>= fun () ->
      Abbs_fc.Result.map_err ~f:(fun (#Pgsql_io.err as err) -> err) (drop_bridge db)
      >>= fun () ->
      Abbs_fc.Result.map_err ~f:migrations_err (Sgs_migrations.run_frozen config storage db)
      >>= fun () ->
      Pgsql_io.Prepared_stmt.fetch
        db
        Pgsql_io.Typed_sql.(sql // Ret.text /^ reset_search_path)
        ~f:CCFun.id
      >>= fun (_ : string list) ->
      execute_all db bridge
      >>= fun () ->
      Pgsql_io.Prepared_stmt.fetch db (Sql.truncate_statement ()) ~f:CCFun.id
      >>= fun truncate ->
      execute_all db truncate
      >>= fun () ->
      Pgsql_io.Prepared_stmt.fetch db (Sql.trigger_statements ()) ~f:(fun disable enable ->
          (disable, enable))
      >>= fun triggers ->
      execute_all db (CCList.map fst triggers)
      >>= fun () ->
      Pgsql_io.Prepared_stmt.fetch db_o (Sql.partition_statements ()) ~f:CCFun.id
      >>= fun partitions ->
      execute_all db partitions
      >>= fun () ->
      Pgsql_io.Prepared_stmt.fetch db (Sql.copy_statements ()) ~f:CCFun.id
      >>= fun inserts ->
      execute_all db inserts
      >>= fun () ->
      check_counts db
      >>= fun () ->
      execute_all db (CCList.map snd triggers)
      >>= fun () ->
      Sql.execute db Sql.create_marker
      >>= fun () ->
      Pgsql_io.Prepared_stmt.execute db (Sql.add_marker ()) database
      >>= fun () ->
      execute_all db drop_bridge_statements
      >>| fun () ->
      Logs.info (fun m ->
          m "Copied %d orchestration tables into the database of DB_NAME" (CCList.length inserts)))

let merge config storage terrat ~drop_bridge =
  let open Abbs_fc.Infix_result_monad in
  with_orchestration_storage terrat ~f:(fun storage_o ->
      Abbs_fc.Result.map_err ~f:migrations_err (Terrat_migrations.run terrat storage_o)
      >>= fun () ->
      Pgsql_pool.with_conn storage_o ~f:(fun db_o ->
          Pgsql_io.tx db_o ~f:(fun () ->
              without_timeouts db_o
              >>= fun () ->
              Pgsql_io.Prepared_stmt.fetch db_o (Sql.lock_statement ()) ~f:CCFun.id
              >>= fun locks ->
              execute_all db_o locks
              >>= fun () ->
              Pgsql_pool.with_conn storage ~f:(fun db ->
                  copy
                    config
                    storage
                    db_o
                    db
                    ~drop_bridge
                    ~bridge:(bridge_statements config terrat)
                    ~database:(Terrat_config.db terrat))
              >>= fun () ->
              move_to_premerge db_o
              >>| fun moved ->
              Logs.info (fun m ->
                  m
                    "Moved %d tables of the orchestration database %s to the schema premerge"
                    moved
                    (Terrat_config.db terrat)))))

(* Of two starts that copy at once, the second waits for the locks of the first on the
   orchestration tables, and fails once they moved to [premerge]: it copies nothing. *)
let run config storage ~drop_bridge =
  with_terrat ~f:(fun terrat ->
      let open Abbs_fc.Infix_result_monad in
      Pgsql_pool.with_conn storage ~f:merged
      >>= function
      | true -> retire ()
      | false -> merge config storage terrat ~drop_bridge)

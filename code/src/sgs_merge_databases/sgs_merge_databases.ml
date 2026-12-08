let log_src = Logs.Src.create "merge_databases"

module Logs = (val Logs.src_log log_src : Logs.LOG)

type err =
  [ `Merge_databases_err of string
  | Pgsql_io.err
  | Pgsql_pool.err
  ]
[@@deriving show]

let default_batch_rows = 10_000

(* A slice does not catch up again a table that it caught up less than this ago: once every table
   is copied, the slices would otherwise scan the source without a pause. *)
let catch_up_pause = "5 minutes"

(* A slice checks the copy when the last check is this old. *)
let check_every = "1 hour"
let merge_err msg = Abbs_fc.return_err (`Merge_databases_err msg)
let commas = CCString.concat ", "

let first = function
  | true :: _ -> true
  | false :: _ | [] -> false

(* The statements name every object with its schema.  The catalog reads run with
   [search_path = pg_catalog], so that [format_type] and the [pg_get_*def] functions name every
   object of another schema with its schema, as [pg_dump] does.  MQL reads each static statement
   when the module loads (RFD 1724, "Static SQL in a File or String"), but two that it cannot read:
   [set transaction isolation level] and [create schema]. *)
module Sql = struct
  let repeatable_read = "set transaction isolation level repeatable read"
  let catalog_path = Mql_sql.set ~local:true ~name:"search_path" "pg_catalog"
  let work_mem = Mql_sql.set ~local:true ~name:"work_mem" "256MB"

  (* The switch leaves the Stategraph tables in [public] of the target, and drops the state of the
     copy. *)
  let switch_ran_sql =
    Mql_sql.read
      "select to_regclass('public.tenants') is not null and to_regnamespace('merge_databases') is \
       null"

  let switch_ran () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ switch_ran_sql)
  let set_up_sql = Mql_sql.read "select to_regclass('merge_databases.progress') is not null"
  let set_up () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ set_up_sql)

  (* Two servers that set up at once: one takes the lock, the other does nothing. *)
  let setup_lock_sql = Mql_sql.read "select pg_try_advisory_xact_lock(3223, 3226)"
  let setup_lock () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ setup_lock_sql)

  let target_relations_sql =
    Mql_sql.read
      "select c.relname::text, c.relkind::text from pg_class c where c.relnamespace = \
       'public'::regnamespace"

  let target_relations () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* relname *)
      Ret.text
      //
      (* relkind *)
      Ret.text
      /^ target_relations_sql)

  (* A table waits for the switch when it has no primary key: the copy deletes a row by its key. *)
  let split_sql = Mql_sql.read [%blob "./sql/split.sql"]

  let split () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* relname *)
      Ret.text
      //
      (* copied *)
      Ret.text
      //
      (* relkind *)
      Ret.text
      /^ split_sql)

  (* The relations that the copy makes in [public] of the target: the tables, their indexes, and
     the sequences that their columns own.  [deptype] is ['i'] for an identity, ['a'] for a serial. *)
  let made_relations_sql = Mql_sql.read [%blob "./sql/made_relations.sql"]

  let made_relations () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* relname *)
      Ret.text
      //
      (* kind: table, index, identity or serial *)
      Ret.text
      /^ made_relations_sql
      /% Var.(array (text "ahead")))

  let ddl_sql = Mql_sql.read [%blob "./sql/ddl.sql"]

  let ddl () =
    Pgsql_io.Typed_sql.(
      sql // Ret.text /^ ddl_sql /% Var.(array (text "ahead")) /% Var.boolean "uniques")

  (* A table of the source: its columns but the generated ones, and its primary key, as names, and
     the type of each column of its key, as a schema and a name, each a JSON array. *)
  let table_sql = Mql_sql.read [%blob "./sql/table.sql"]

  let table () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* cols *)
      Ret.text
      //
      (* pk *)
      Ret.text
      //
      (* pk types *)
      Ret.text
      /^ table_sql
      /% Var.text "relname")

  (* The columns of a table, with their types: they differ between the source and the target once
     a release migrated the Stategraph tables. *)

  (* The state of the copy. *)
  let create_schema = "create schema merge_databases"

  let create_manifest =
    Mql_sql.read
      "create table merge_databases.manifest (relname text primary key, copied text not null check \
       (copied in ('ahead', 'switch')))"

  let create_progress =
    Mql_sql.read
      "create table merge_databases.progress (relname text primary key, phase text not null check \
       (phase in ('copying', 'copied')), cursor text, rows bigint not null default 0, caught_up_at \
       timestamptz, worked_at timestamptz, uniques_built boolean not null default false)"

  let add_manifest_sql =
    Mql_sql.read "insert into merge_databases.manifest (relname, copied) values ($relname, $copied)"

  let add_manifest () =
    Pgsql_io.Typed_sql.(sql /^ add_manifest_sql /% Var.text "relname" /% Var.text "copied")

  let add_progress_sql =
    Mql_sql.read
      "insert into merge_databases.progress (relname, phase) values ($relname, 'copying')"

  let add_progress () = Pgsql_io.Typed_sql.(sql /^ add_progress_sql /% Var.text "relname")

  (* The table to work on: a table still to copy first, then the one caught up the longest ago,
     before [$since].  A slice passes no [$since]: it skips the tables that it caught up a moment
     ago, and those that another slice holds.  [final] passes its start: it takes each table once,
     alone. *)
  let pick_sql lock =
    Mql_sql.read
      (Printf.sprintf
         "select relname, phase, cursor, uniques_built from merge_databases.progress where phase = \
          'copying' or caught_up_at is null or caught_up_at < coalesce($since::timestamptz, now() \
          - interval '%s') order by phase = 'copying' desc, caught_up_at asc nulls first, relname \
          limit 1 %s"
         catch_up_pause
         lock)

  let pick_slice_sql = pick_sql "for update skip locked"
  let pick_final_sql = pick_sql "for update"

  let pick ~mode =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* relname *)
      Ret.text
      //
      (* phase *)
      Ret.text
      //
      (* cursor *)
      Ret.(option text)
      //
      (* uniques_built *)
      Ret.boolean
      /^ (match mode with
        | `Slice -> pick_slice_sql
        | `Final _ -> pick_final_sql)
      /% Var.(option (text "since")))

  let now_sql = Mql_sql.read "select now()::text"
  let now () = Pgsql_io.Typed_sql.(sql // Ret.text /^ now_sql)

  let advance_sql =
    Mql_sql.read
      "update merge_databases.progress set phase = $phase, cursor = $cursor, rows = rows + $rows, \
       worked_at = now() where relname = $relname"

  let advance () =
    Pgsql_io.Typed_sql.(
      sql
      /^ advance_sql
      /% Var.text "phase"
      /% Var.(option (text "cursor"))
      /% Var.bigint "rows"
      /% Var.text "relname")

  let caught_up_sql =
    Mql_sql.read
      "update merge_databases.progress set caught_up_at = now(), worked_at = now(), uniques_built \
       = true where relname = $relname"

  let caught_up () = Pgsql_io.Typed_sql.(sql /^ caught_up_sql /% Var.text "relname")

  let manifest_sql =
    Mql_sql.read "select relname, copied from merge_databases.manifest order by relname"

  let manifest () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* relname *)
      Ret.text
      //
      (* copied *)
      Ret.text
      /^ manifest_sql)

  (* The statements that set each identity sequence of the tables to its value in the source.  A
     sequence that never gave a value keeps its start. *)
  let sequences_sql = Mql_sql.read [%blob "./sql/sequences.sql"]

  let sequences () =
    Pgsql_io.Typed_sql.(sql // Ret.text /^ sequences_sql /% Var.(array (text "tables")))

  let storage_sql = Mql_sql.read [%blob "./sql/storage.sql"]

  let storage () =
    Pgsql_io.Typed_sql.(sql // Ret.text /^ storage_sql /% Var.(array (text "tables")))

  let progress_sql =
    Mql_sql.read
      "select count(*) filter (where phase = 'copied'), count(*), count(*) filter (where phase = \
       'copied' and caught_up_at is null), extract(epoch from now() - min(caught_up_at))::float8 \
       from merge_databases.progress"

  let progress () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* copied *)
      Ret.bigint
      //
      (* tables *)
      Ret.bigint
      //
      (* never caught up *)
      Ret.bigint
      //
      (* seconds since the oldest catch-up *)
      Ret.(option double)
      /^ progress_sql)

  let copying_sql =
    Mql_sql.read
      "select relname, rows from merge_databases.progress where phase = 'copying' order by relname"

  let copying () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* relname *)
      Ret.text
      //
      (* rows *)
      Ret.bigint
      /^ copying_sql)

  (* The planner's count of the rows of each table of the source: -1 before its first analyze. *)
  let estimates_sql =
    Mql_sql.read
      "select c.relname::text, c.reltuples::bigint from pg_catalog.pg_class c where c.relnamespace \
       = 'public'::regnamespace and c.relname::text = any ($names)"

  let estimates () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* relname *)
      Ret.text
      //
      (* reltuples *)
      Ret.bigint
      /^ estimates_sql
      /% Var.(array (text "names")))

  (* The temporary tables of a catch-up. *)
  let create_merge_seen =
    Mql_sql.read "create temp table merge_seen (merge_ctid tid, merge_xmin xid) on commit drop"

  let analyze_merge_seen = Mql_sql.read "analyze pg_temp.merge_seen"

  let create_merge_gone =
    Mql_sql.read "create temp table merge_gone (merge_ctid tid, merge_xmin xid) on commit drop"

  let gone_sql =
    Mql_sql.read "select gone_ctid, gone_xmin from pg_temp.merge_diff where gone_ctid is not null"

  (* The temporary tables of a catch-up, which the check drops after each table: the next table
     makes them again in the same transaction. *)
  let drop_source_temps = Mql_sql.read "drop table pg_temp.merge_seen, pg_temp.merge_diff"
  let drop_target_temps = Mql_sql.read "drop table pg_temp.merge_gone, pg_temp.merge_incoming"

  (* The check of the copy.  Two servers that check at once: one takes the lock, the other does
     nothing. *)
  let check_lock_sql = Mql_sql.read "select pg_try_advisory_xact_lock(3223, 3227)"
  let check_lock () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ check_lock_sql)

  let create_checks =
    Mql_sql.read
      "create table if not exists merge_databases.checks (checked_at timestamptz primary key \
       default now(), passed boolean not null, detail text not null)"

  (* A check is due once every table is copied, and the last check is [check_every] old.  The
     copy of a release before the check has no table [checks], which the check makes. *)
  let copying_left_sql =
    Mql_sql.read "select exists (select 1 from merge_databases.progress where phase = 'copying')"

  let copying_left () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ copying_left_sql)
  let checks_exist_sql = Mql_sql.read "select to_regclass('merge_databases.checks') is not null"
  let checks_exist () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ checks_exist_sql)

  let checked_lately_sql =
    Mql_sql.read
      (Printf.sprintf
         "select exists (select 1 from merge_databases.checks where checked_at > now() - interval \
          '%s')"
         check_every)

  let checked_lately () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ checked_lately_sql)

  let lock_progress_sql =
    Mql_sql.read
      "select relname, phase, uniques_built from merge_databases.progress order by relname for \
       update"

  let lock_progress () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* relname *)
      Ret.text
      //
      (* phase *)
      Ret.text
      //
      (* uniques_built *)
      Ret.boolean
      /^ lock_progress_sql)

  let add_check_sql =
    Mql_sql.read "insert into merge_databases.checks (passed, detail) values ($passed, $detail)"

  let add_check () =
    Pgsql_io.Typed_sql.(sql /^ add_check_sql /% Var.boolean "passed" /% Var.text "detail")

  (* A check runs longer than DB_IDLE_TX_TIMEOUT allows: each connection waits, idle, while the
     other works. *)
  let check_idle_timeout =
    Mql_sql.set ~local:true ~name:"idle_in_transaction_session_timeout" "30min"

  (* MQL reads no savepoint: text, as [repeatable_read]. *)
  let savepoint = "savepoint merge_check"
  let rollback_to_savepoint = "rollback to savepoint merge_check"

  (* The statements that add the foreign keys between the tables. *)
  let foreign_keys_sql = Mql_sql.read [%blob "./sql/foreign_keys.sql"]

  let foreign_keys () =
    Pgsql_io.Typed_sql.(sql // Ret.text /^ foreign_keys_sql /% Var.(array (text "tables")))
end

(* A table of the source.  The names are those of the catalog, unquoted.  The type of a column of
   the key is a schema and a name, without its modifier: the copy only compares the values. *)
module Table = struct
  type t = {
    name : string;
    cols : string list;
    pk : string list;
    pk_types : (string * string) list;
  }
end

(* The statements that name the tables and the columns of the catalog, as MQL trees: MQL writes
   each name of the catalog quoted (RFD 1724, "Dynamic SQL").  Three statements stay text, which
   MQL cannot read: the insert with [overriding system value] ({!insert_incoming}), and the
   definitions of the tables that [ddl.sql] reads from the catalog. *)
module Tree = struct
  module A = Mql_ast

  (* A name of the catalog, quoted. *)
  let name n = { A.name = n; quoted = true }

  (* A name of this module: a schema, a table or a column of the copy, an alias. *)
  let word n = { A.name = n; quoted = false }
  let column n = A.Identifier (name n)
  let own n = A.Identifier (word n)
  let of_ alias n = A.Field_select (A.Identifier (word alias), name n)
  let own_of alias n = A.Field_select (A.Identifier (word alias), word n)

  let type_ n =
    {
      A.type_ident = ({ A.qualifier = None; base = word n } : A.table_name);
      type_extra = A.No_extra;
      args = [];
      array_dims = 0;
    }

  (* A type of [pg_catalog], by its name: MQL writes no cast to a qualified type, and the copy reads
     with [search_path = pg_catalog].  The setup refuses a key of a type of another schema. *)
  let catalog_type (_schema, n) =
    {
      A.type_ident = ({ A.qualifier = None; base = name n } : A.table_name);
      type_extra = A.No_extra;
      args = [];
      array_dims = 0;
    }

  let table ?alias schema n =
    { A.table_qualifier = Some (word schema); name = name n; alias = CCOption.map word alias }

  let own_table ?alias schema n =
    { A.table_qualifier = Some (word schema); name = word n; alias = CCOption.map word alias }

  let table_name schema n : A.table_name = { A.qualifier = Some (word schema); base = name n }
  let from tables = CCList.map (fun t -> { A.fe_table = A.Table_ref t; fe_joins = [] }) tables
  let cols exprs = A.Columns (CCList.map (fun expr -> { A.expr; alias = None }) exprs)

  let func n args =
    A.Func
      ({
         A.qualifier = None;
         name = word n;
         distinct = false;
         args = A.Func_exprs (CCList.map (fun e -> A.Arg e) args);
         agg_order_by = None;
         filter = None;
         over = None;
       }
        : A.func)

  let query ?where ?order_by ?limit ?offset ~from select_list =
    A.Query
      {
        body =
          A.Select { A.distinct = None; select_list; from; where; group_by = None; having = None };
        order_by;
        offset;
        limit;
        locking = None;
      }

  let all = function
    | [] -> A.True
    | e :: es -> CCList.fold_left (fun a b -> A.And (a, b)) e es

  (* [a.k = b.k] for each column [k] of the key. *)
  let join a b pk = CCList.map (fun c -> A.Eq (of_ a c, of_ b c)) pk

  (* A row of one value is the value: MQL writes no tuple of one element. *)
  let row = function
    | [ e ] -> e
    | es -> A.Tuple es

  let key pk = row (CCList.map column pk)

  (* The key of a cursor, a JSON array of text, as a row of the types of the key:
     [((c::json ->> 0)::t0, (c::json ->> 1)::t1)]. *)
  let cursor_key pk_types cursor =
    row
      (CCList.mapi
         (fun i ty ->
           A.Cast (A.Json_text (A.Cast (cursor, type_ "json"), A.Int i), catalog_type ty))
         pk_types)

  (* [null::tid as merge_ctid, null::xid as merge_xmin], then [columns]. *)
  let with_version columns =
    A.Columns
      ({ A.expr = A.Cast (A.Null, type_ "tid"); alias = Some (word "merge_ctid") }
      :: { A.expr = A.Cast (A.Null, type_ "xid"); alias = Some (word "merge_xmin") }
      :: CCList.map (fun c -> { A.expr = column c; alias = None }) columns)

  (* The primary key of the row [$offset] after the row of [cursor], the first row when there is
     no cursor. *)
  let boundary { Table.name = t; pk; pk_types; cols = _ } ~cursor =
    query
      ~from:(from [ table "public" t ])
      ?where:(CCOption.map (fun c -> A.Gt (key pk, cursor_key pk_types c)) cursor)
      ~order_by:
        (CCList.map (fun c -> { A.ob_expr = column c; ob_order = None; ob_nulls = None }) pk)
      ~limit:(A.Int 1)
      ~offset:(A.Variable "offset")
      (cols
         [
           A.Cast
             ( func
                 "array_to_json"
                 [ A.Array_lit (CCList.map (fun c -> A.Cast (column c, type_ "text")) pk) ],
               type_ "text" );
         ])

  (* The rows after the key [cursor] and up to the key [last], which are literals. *)
  let batch_where { Table.pk; pk_types; name = _; cols = _ } ~cursor ~last =
    all
      (CCList.filter_map
         CCFun.id
         [
           CCOption.map (fun c -> A.Gt (key pk, cursor_key pk_types (A.String c))) cursor;
           CCOption.map (fun l -> A.Lte (key pk, cursor_key pk_types (A.String l))) last;
         ])

  let batch_keys ({ Table.name = t; pk; pk_types = _; cols = _ } as table') ~cursor ~last =
    query
      ~from:(from [ table "public" t ])
      ~where:(batch_where table' ~cursor ~last)
      (cols (own "ctid" :: own "xmin" :: CCList.map column pk))

  let batch_rows ({ Table.name = t; cols = columns; pk = _; pk_types = _ } as table') ~cursor ~last
      =
    query
      ~from:(from [ table "public" t ])
      ~where:(batch_where table' ~cursor ~last)
      (cols (CCList.map column columns))

  (* The count of the rows of a table. *)
  let count t = query ~from:(from [ table "public" t ]) (cols [ Mql.Build.count_star ])

  (* The rows of a table, whole. *)
  let whole { Table.name = t; cols = columns; pk = _; pk_types = _ } =
    query ~from:(from [ table "public" t ]) (cols (CCList.map column columns))

  (* The keys that the target holds. *)
  let seen_keys { Table.name = t; cols = _; pk = _; pk_types = _ } =
    query ~from:(from [ table "merge_databases" t ]) (cols [ own "merge_ctid"; own "merge_xmin" ])

  (* The versions that the keys name and that the source no longer has, and those that the source
     has and the keys do not name. *)
  let diff { Table.name = t; cols = _; pk = _; pk_types = _ } =
    Mql.Build.create_temp_table_as
      ~on_commit_drop:true
      "merge_diff"
      (query
         ~from:
           [
             {
               A.fe_table = A.Table_ref (own_table ~alias:"s" "pg_temp" "merge_seen");
               fe_joins =
                 [
                   {
                     A.join_type = A.Full;
                     table =
                       A.Derived_table
                         {
                           query =
                             query
                               ~from:(from [ table "public" t ])
                               (cols [ own "ctid"; own "xmin" ]);
                           alias = word "t";
                           columns = [];
                           lateral_ = false;
                         };
                     on_ =
                       A.On
                         (A.And
                            ( A.Eq (own_of "t" "ctid", own_of "s" "merge_ctid"),
                              A.Eq (own_of "t" "xmin", own_of "s" "merge_xmin") ));
                   };
                 ];
             };
           ]
         ~where:(A.Or (A.Is (own_of "t" "ctid", A.Null), A.Is (own_of "s" "merge_ctid", A.Null)))
         (A.Columns
            [
              { A.expr = own_of "s" "merge_ctid"; alias = Some (word "gone_ctid") };
              { A.expr = own_of "s" "merge_xmin"; alias = Some (word "gone_xmin") };
              { A.expr = own_of "t" "ctid"; alias = Some (word "new_ctid") };
            ]))

  (* The table of the new versions, in the target: the columns of the table there, with their
     types. *)
  let incoming_table { Table.name = t; cols = columns; pk = _; pk_types = _ } =
    Mql.Build.create_temp_table_as
      ~on_commit_drop:true
      "merge_incoming"
      (query ~from:(from [ table "public" t ]) ~limit:(A.Int 0) (with_version columns))

  (* The new versions, in the source. *)
  let incoming { Table.name = t; cols = columns; pk = _; pk_types = _ } =
    query
      ~from:(from [ table ~alias:"t" "public" t ])
      ~where:
        (A.Eq
           ( own_of "t" "ctid",
             func
               "any"
               [
                 A.Array_query
                   (query
                      ~from:(from [ own_table "pg_temp" "merge_diff" ])
                      ~where:(A.Is_not (own "new_ctid", A.Null))
                      (cols [ own "new_ctid" ]));
               ] ))
      (cols (own_of "t" "ctid" :: own_of "t" "xmin" :: CCList.map (of_ "t") columns))

  (* The rows of the versions gone, and the rows that the new versions replace. *)
  let delete_gone { Table.name = t; pk; cols = _; pk_types = _ } =
    A.Delete
      {
        table = table ~alias:"x" "public" t;
        using =
          from [ table ~alias:"k" "merge_databases" t; own_table ~alias:"g" "pg_temp" "merge_gone" ];
        where =
          Some
            (all
               (A.Eq (own_of "g" "merge_ctid", own_of "k" "merge_ctid")
               :: A.Eq (own_of "g" "merge_xmin", own_of "k" "merge_xmin")
               :: join "x" "k" pk));
        returning = None;
      }

  let delete_replaced { Table.name = t; pk; cols = _; pk_types = _ } =
    A.Delete
      {
        table = table ~alias:"x" "public" t;
        using = from [ own_table ~alias:"i" "pg_temp" "merge_incoming" ];
        where = Some (all (join "x" "i" pk));
        returning = None;
      }

  let keys_delete_gone { Table.name = t; cols = _; pk = _; pk_types = _ } =
    A.Delete
      {
        table = table ~alias:"k" "merge_databases" t;
        using = from [ own_table ~alias:"g" "pg_temp" "merge_gone" ];
        where =
          Some
            (all
               [
                 A.Eq (own_of "g" "merge_ctid", own_of "k" "merge_ctid");
                 A.Eq (own_of "g" "merge_xmin", own_of "k" "merge_xmin");
               ]);
        returning = None;
      }

  let keys_delete_replaced { Table.name = t; pk; cols = _; pk_types = _ } =
    A.Delete
      {
        table = table ~alias:"k" "merge_databases" t;
        using = from [ own_table ~alias:"i" "pg_temp" "merge_incoming" ];
        where = Some (all (join "k" "i" pk));
        returning = None;
      }

  let keys_insert { Table.name = t; pk; cols = _; pk_types = _ } =
    A.Insert
      {
        table = table "merge_databases" t;
        columns = word "merge_ctid" :: word "merge_xmin" :: CCList.map name pk;
        source =
          A.Insert_query
            (query
               ~from:(from [ own_table "pg_temp" "merge_incoming" ])
               (cols (own "merge_ctid" :: own "merge_xmin" :: CCList.map column pk)));
        on_conflict = None;
        returning = None;
      }

  (* The keys of a table: the columns of its primary key in the target, with their types, and the
     version of the row. *)
  let keys_table { Table.name = t; pk; cols = _; pk_types = _ } =
    A.Create_table
      {
        if_not_exists = false;
        temp = false;
        name = table_name "merge_databases" t;
        body =
          A.Table_as_query
            (query ~from:(from [ table "public" t ]) ~limit:(A.Int 0) (with_version pk));
        on_commit_drop = false;
        partition = None;
      }

  let keys_key { Table.name = t; pk; cols = _; pk_types = _ } =
    A.Alter_table
      {
        if_exists = false;
        only = false;
        name = table_name "merge_databases" t;
        actions =
          [
            A.Alter_column (word "merge_ctid", A.Set_not_null);
            A.Alter_column (word "merge_xmin", A.Set_not_null);
            A.Add_constraint (A.Tbl_primary_key { columns = CCList.map name pk; include_ = [] });
          ];
      }
end

module Phase = struct
  let of_string = function
    | "copying" -> Some `Copying
    | "copied" -> Some `Copied
    | _ -> None

  let to_string = function
    | `Copying -> "copying"
    | `Copied -> "copied"
end

(* When the copy takes a table: ahead of the switch, or at the switch. *)
module Split = struct
  let of_string = function
    | "ahead" -> Some `Ahead
    | "switch" -> Some `Switch
    | _ -> None

  let to_string = function
    | `Ahead -> "ahead"
    | `Switch -> "switch"
end

(* The state of the copy, which a slice logs once it ends: the tables copied, the rows that each
   table still copying has, against the planner's count of its rows in the source, and how long ago
   the oldest catch-up of a copied table ran. *)
module Progress = struct
  type t = {
    copied : int64;
    tables : int64;
    copying : (string * int64 * int64 option) list;
    catch_up : [ `No_table_copied | `Never | `Ago of Duration.t ];
  }

  let pp_table fmt = function
    | name, rows, Some estimate ->
        Format.fprintf
          fmt
          "%s %Ld/~%Ld (%Ld%%)"
          name
          rows
          estimate
          (Int64.div (Int64.mul rows 100L) estimate)
    | name, rows, None -> Format.fprintf fmt "%s %Ld" name rows

  let pp_copying fmt = function
    | [] -> Format.pp_print_string fmt "none"
    | copying ->
        Format.pp_print_list
          ~pp_sep:(fun fmt () -> Format.pp_print_string fmt ", ")
          pp_table
          fmt
          copying

  let pp_catch_up fmt = function
    | `No_table_copied -> Format.pp_print_string fmt "none"
    | `Never -> Format.pp_print_string fmt "never"
    | `Ago duration -> Duration.pp fmt duration

  let pp fmt { copied; tables; copying; catch_up } =
    Format.fprintf
      fmt
      "copied=%Ld/%Ld : copying=%a : oldest_catch_up=%a"
      copied
      tables
      pp_copying
      copying
      pp_catch_up
      catch_up
end

let execute db stmt = Pgsql_io.Prepared_stmt.execute db Pgsql_io.Typed_sql.(sql /^ stmt)

let mql_err (`Error (_, _, msg)) =
  `Merge_databases_err (Printf.sprintf "MQL cannot write a statement of the copy: %s" msg)

let write stmt = Abb.Future.return (CCResult.map_err mql_err (Mql_sql.write stmt))

(* A name of the catalog as MQL writes it, quoted, for a [COPY] that [Pgsql_io.copy_pipe] makes. *)
let quote_name n =
  Abb.Future.return (CCResult.map_err mql_err (Mql.Ast.expr_to_string (Tree.column n)))

let quote_names ns =
  Abb.Future.return
    (CCResult.map_err mql_err (CCResult.map_l (fun n -> Mql.Ast.expr_to_string (Tree.column n)) ns))

let now () = Abb.Future.map (fun t -> Ok t) (Abb.Sys.monotonic ())

let strings json =
  match Yojson.Safe.from_string json with
  | `List items ->
      CCOption.sequence_l
        (CCList.map
           (function
             | `String s -> Some s
             | _ -> None)
           items)
  | _ -> None
  | exception Yojson.Json_error _ -> None

(* A JSON array of pairs of strings. *)
let pairs json =
  match Yojson.Safe.from_string json with
  | `List items ->
      CCOption.sequence_l
        (CCList.map
           (function
             | `List [ `String a; `String b ] -> Some (a, b)
             | _ -> None)
           items)
  | _ -> None
  | exception Yojson.Json_error _ -> None

let table ?(need_key = true) db name =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch
    db
    (Sql.table ())
    ~f:(fun cols pk pk_types -> (cols, pk, pk_types))
    name
  >>= function
  | [ (cols, pk, pk_types) ] -> (
      match (strings cols, strings pk, pairs pk_types) with
      | Some cols, Some pk, Some pk_types
        when CCList.length pk = CCList.length pk_types && ((not need_key) || pk <> []) ->
          Abbs_fc.return_ok { Table.name; cols; pk; pk_types }
      | _ -> merge_err (Printf.sprintf "public.%s has no primary key in the source" name))
  | _ -> merge_err (Printf.sprintf "the source has no table public.%s" name)

(* The statements of [ddl.sql] for a table, in the catalog of [db]: those that the copy makes in
   the target, the unique constraints and the unique indexes once the first catch-up made them. *)
let definition db ~uniques_built name =
  let open Abbs_fc.Infix_result_monad in
  let fetch uniques = Pgsql_io.Prepared_stmt.fetch db (Sql.ddl ()) ~f:CCFun.id [ name ] uniques in
  fetch false
  >>= fun others ->
  match uniques_built with
  | false -> Abbs_fc.return_ok others
  | true -> fetch true >>| fun uniques -> others @ uniques

(* The columns of a [create table] of [ddl.sql], each with its type, its default and its
   [not null]: the commas in its list of columns, outside parentheses and quotes, separate them. *)
let columns stmt =
  let n = CCString.length stmt in
  let column start i = CCString.trim (CCString.sub stmt start (i - start)) in
  let rec scan i ~depth ~quote ~start acc =
    match i >= n with
    | true -> CCList.rev acc
    | false -> (
        match (quote, stmt.[i]) with
        | Some q, c when Char.equal c q -> scan (i + 1) ~depth ~quote:None ~start acc
        | Some _, _ -> scan (i + 1) ~depth ~quote ~start acc
        | None, (('\'' | '"') as c) -> scan (i + 1) ~depth ~quote:(Some c) ~start acc
        | None, '(' when CCInt.equal depth 0 -> scan (i + 1) ~depth:1 ~quote ~start:(i + 1) acc
        | None, '(' -> scan (i + 1) ~depth:(depth + 1) ~quote ~start acc
        | None, ')' when CCInt.equal depth 1 ->
            scan (i + 1) ~depth:0 ~quote ~start (column start i :: acc)
        | None, ')' -> scan (i + 1) ~depth:(depth - 1) ~quote ~start acc
        | None, ',' when CCInt.equal depth 1 ->
            scan (i + 1) ~depth ~quote ~start:(i + 1) (column start i :: acc)
        | None, _ -> scan (i + 1) ~depth ~quote ~start acc)
  in
  scan 0 ~depth:0 ~quote:None ~start:0 []

(* The statements of each definition that the other does not hold.  Of a [create table] that
   differs, the columns that differ alone: the line of [STOPPED] does not repeat every column of the
   table.  Columns that differ only in their order give both statements. *)
let differences source target =
  let only a b = CCList.filter (fun stmt -> not (Sln_list.String.mem stmt b)) a in
  let creates = CCList.partition (CCString.prefix ~pre:"create table ") in
  let source_only = only source target in
  let target_only = only target source in
  match (creates source_only, creates target_only) with
  | ([ create_source ], others_source), ([ create_target ], others_target) -> (
      let in_source = only (columns create_source) (columns create_target) in
      let in_target = only (columns create_target) (columns create_source) in
      match (in_source, in_target) with
      | [], [] -> (source_only, target_only)
      | _, _ ->
          ( CCList.map (( ^ ) "column ") in_source @ others_source,
            CCList.map (( ^ ) "column ") in_target @ others_target ))
  | _ -> (source_only, target_only)

let check_definition ~src_db ~dst_db ~uniques_built { Table.name; cols = _; pk = _; pk_types = _ } =
  let open Abbs_fc.Infix_result_monad in
  definition src_db ~uniques_built name
  >>= fun source ->
  definition dst_db ~uniques_built name
  >>= fun target ->
  match Sln_list.String.equal source target with
  | true -> Abbs_fc.return_ok ()
  | false ->
      let in_source, in_target = differences source target in
      let show = function
        | [] -> "none"
        | _ :: _ as stmts -> CCString.concat "; " stmts
      in
      merge_err
        (Printf.sprintf
           "the definition of public.%s differs between the source and the target: a release \
            migrated the Stategraph tables since the copy. Only in the source: %s. Only in the \
            target: %s"
           name
           (show in_source)
           (show in_target))

(* The primary key of the last row of the next batch: the row [batch_rows] after the cursor.  It
   takes the cursor as a parameter, so that each table prepares it once.  The [offset] does not
   page: it starts at the cursor, through the index of the primary key, and skips at most
   [batch_rows] rows. *)
let boundary ~batch_rows ~src_db table cursor =
  let open Abbs_fc.Infix_result_monad in
  let offset = Int64.of_int (batch_rows - 1) in
  match cursor with
  | None ->
      write (Tree.boundary table ~cursor:None)
      >>= fun stmt ->
      Pgsql_io.Prepared_stmt.fetch
        src_db
        Pgsql_io.Typed_sql.(sql // Ret.text /^ stmt /% Var.bigint "offset")
        ~f:CCFun.id
        offset
  | Some cursor ->
      write (Tree.boundary table ~cursor:(Some (Mql_ast.Variable "cursor")))
      >>= fun stmt ->
      Pgsql_io.Prepared_stmt.fetch
        src_db
        Pgsql_io.Typed_sql.(sql // Ret.text /^ stmt /% Var.text "cursor" /% Var.bigint "offset")
        ~f:CCFun.id
        cursor
        offset

(* One batch: the rows after the cursor, up to the boundary, and the keys of their versions, from
   one snapshot of the source.  A [COPY] takes no parameter, thus the cursor and the boundary are
   literals of the trees. *)
let copy_batch ~batch_rows ~src_db ~dst_db ({ Table.name; cols; pk; pk_types = _ } as table) cursor
    =
  let open Abbs_fc.Infix_result_monad in
  boundary ~batch_rows ~src_db table cursor
  >>= fun boundaries ->
  let last = CCList.head_opt boundaries in
  write (Tree.batch_keys table ~cursor ~last)
  >>= fun keys_select ->
  write (Tree.batch_rows table ~cursor ~last)
  >>= fun rows_select ->
  quote_name name
  >>= fun quoted ->
  quote_names pk
  >>= fun quoted_pk ->
  quote_names cols
  >>= fun quoted_cols ->
  Pgsql_io.copy_pipe
    ~src:src_db
    ~select:keys_select
    ~dst:dst_db
    ~table:("merge_databases." ^ quoted)
    ~cols:("merge_ctid" :: "merge_xmin" :: quoted_pk)
  >>= fun keys ->
  Pgsql_io.copy_pipe
    ~src:src_db
    ~select:rows_select
    ~dst:dst_db
    ~table:("public." ^ quoted)
    ~cols:quoted_cols
  >>= fun rows ->
  match keys = rows with
  | false ->
      merge_err (Printf.sprintf "a batch of public.%s copied %d rows and %d keys" name rows keys)
  | true ->
      let phase, next =
        match last with
        | Some last -> (`Copying, Some last)
        | None -> (`Copied, cursor)
      in
      Pgsql_io.Prepared_stmt.execute
        dst_db
        (Sql.advance ())
        (Phase.to_string phase)
        next
        (Int64.of_int rows)
        name
      >>| fun () -> (rows, phase)

(* The read of a catch-up, in one snapshot of the source: the versions that the keys name and that
   are gone go to [merge_gone] of the target, and the versions that they do not name go to
   [merge_incoming].  These two tables live until the transaction of the target ends, after the
   transaction of the source. *)
let catch_up_read ~src_db ~dst_db ({ Table.cols; name = _; pk = _; pk_types = _ } as table) =
  let open Abbs_fc.Infix_result_monad in
  write (Tree.seen_keys table)
  >>= fun seen_keys ->
  write (Tree.diff table)
  >>= fun diff ->
  write (Tree.incoming_table table)
  >>= fun incoming_table ->
  write (Tree.incoming table)
  >>= fun incoming_select ->
  quote_names cols
  >>= fun quoted_cols ->
  execute src_db Sql.work_mem
  >>= fun () ->
  execute src_db Sql.create_merge_seen
  >>= fun () ->
  Pgsql_io.copy_pipe
    ~src:dst_db
    ~select:seen_keys
    ~dst:src_db
    ~table:"pg_temp.merge_seen"
    ~cols:[ "merge_ctid"; "merge_xmin" ]
  >>= fun (_ : int) ->
  execute src_db Sql.analyze_merge_seen
  >>= fun () ->
  execute src_db diff
  >>= fun () ->
  execute dst_db Sql.create_merge_gone
  >>= fun () ->
  execute dst_db incoming_table
  >>= fun () ->
  Pgsql_io.copy_pipe
    ~src:src_db
    ~select:Sql.gone_sql
    ~dst:dst_db
    ~table:"pg_temp.merge_gone"
    ~cols:[ "merge_ctid"; "merge_xmin" ]
  >>= fun gone ->
  Pgsql_io.copy_pipe
    ~src:src_db
    ~select:incoming_select
    ~dst:dst_db
    ~table:"pg_temp.merge_incoming"
    ~cols:("merge_ctid" :: "merge_xmin" :: quoted_cols)
  >>| fun incoming -> (gone, incoming)

(* The statements that make the unique constraints and the unique indexes of a table, until the
   first catch-up of the table made them. *)
let uniques ~src_db ~uniques_built name =
  match uniques_built with
  | true -> Abbs_fc.return_ok []
  | false -> Pgsql_io.Prepared_stmt.fetch src_db (Sql.ddl ()) ~f:CCFun.id [ name ] true

(* MQL has no [overriding system value], which the insert into a table with an identity needs: the
   text names the table and its columns as MQL writes them, quoted. *)
let insert_incoming { Table.name; cols; pk = _; pk_types = _ } =
  let open Abbs_fc.Infix_result_monad in
  quote_name name
  >>= fun quoted ->
  quote_names cols
  >>| fun quoted_cols ->
  Printf.sprintf
    "insert into public.%s (%s) overriding system value select %s from pg_temp.merge_incoming"
    quoted
    (commas quoted_cols)
    (commas quoted_cols)

(* The writes of a catch-up, in the target alone.  The rows of the versions gone, and the rows that
   the new versions replace, leave the table before the new versions enter it: the table holds
   rows of one snapshot of the source at each statement, so the unique constraints and the unique
   indexes hold. *)
let catch_up_apply ~dst_db ~uniques ({ Table.name; cols = _; pk = _; pk_types = _ } as table) =
  let open Abbs_fc.Infix_result_monad in
  Abbs_fc.List_result.map ~f:write [ Tree.delete_gone table; Tree.delete_replaced table ]
  >>= fun deletes ->
  insert_incoming table
  >>= fun insert ->
  Abbs_fc.List_result.map
    ~f:write
    [ Tree.keys_delete_gone table; Tree.keys_delete_replaced table; Tree.keys_insert table ]
  >>= fun keys ->
  Abbs_fc.List_result.iter ~f:(execute dst_db) (deletes @ (insert :: keys) @ uniques)
  >>= fun () -> Pgsql_io.Prepared_stmt.execute dst_db (Sql.caught_up ()) name

(* One step: a batch of a table still to copy, or the catch-up of a copied table.  The row of the
   table in [progress] stays locked until the step commits.  The transaction of the source ends
   before the writes of a catch-up in the target: it does not wait, idle, while they run. *)
let step ~mode ~batch_rows ~src_db ~dst_db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.tx dst_db ~f:(fun () ->
      execute dst_db Sql.catalog_path
      >>= fun () ->
      Pgsql_io.Prepared_stmt.fetch
        dst_db
        (Sql.pick ~mode)
        ~f:(fun relname phase cursor uniques_built -> (relname, phase, cursor, uniques_built))
        (match mode with
        | `Slice -> None
        | `Final since -> Some since)
      >>= function
      | [] -> Abbs_fc.return_ok `Nothing
      | (name, phase, cursor, uniques_built) :: _ -> (
          match Phase.of_string phase with
          | None -> merge_err (Printf.sprintf "public.%s has the unknown phase %s" name phase)
          | Some phase -> (
              Pgsql_io.tx src_db ~f:(fun () ->
                  execute src_db Sql.repeatable_read
                  >>= fun () ->
                  execute src_db Sql.catalog_path
                  >>= fun () ->
                  table src_db name
                  >>= fun table ->
                  check_definition ~src_db ~dst_db ~uniques_built table
                  >>= fun () ->
                  match phase with
                  | `Copying ->
                      copy_batch ~batch_rows ~src_db ~dst_db table cursor
                      >>| fun (rows, phase) -> `Batch (rows, phase)
                  | `Copied ->
                      catch_up_read ~src_db ~dst_db table
                      >>= fun (gone, incoming) ->
                      uniques ~src_db ~uniques_built name
                      >>| fun uniques -> `Catch_up (table, gone, incoming, uniques))
              >>= function
              | `Batch (rows, phase) -> (
                  Logs.info (fun m ->
                      m "COPY : table=%s : rows=%d : phase=%s" name rows (Phase.to_string phase));
                  match phase with
                  | `Copying -> Abbs_fc.return_ok `Worked
                  | `Copied -> Abbs_fc.return_ok `Copied_table)
              | `Catch_up (table, gone, incoming, uniques) ->
                  catch_up_apply ~dst_db ~uniques table
                  >>| fun () ->
                  Logs.info (fun m ->
                      m
                        "CATCH_UP : table=%s : gone=%d : new=%d : uniques=%d"
                        name
                        gone
                        incoming
                        (CCList.length uniques));
                  `Worked)))

(* The tables of the source, with when the copy takes them, and their kind. *)
let split_tables src_db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch src_db (Sql.split ()) ~f:(fun name split kind ->
      (name, Split.of_string split, kind))
  >>= fun rows ->
  match
    CCOption.sequence_l
      (CCList.map
         (fun (name, split, kind) -> CCOption.map (fun split -> (name, split, kind)) split)
         rows)
  with
  | Some tables -> Abbs_fc.return_ok tables
  | None -> merge_err "split.sql gave a value other than ahead and switch"

(* The first slice makes the state and the tables in the target, in one transaction. *)
let setup ~src_db ~dst_db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.tx dst_db ~f:(fun () ->
      execute dst_db Sql.catalog_path
      >>= fun () ->
      Pgsql_io.Prepared_stmt.fetch dst_db (Sql.setup_lock ()) ~f:CCFun.id
      >>= fun locked ->
      Pgsql_io.Prepared_stmt.fetch dst_db (Sql.set_up ()) ~f:CCFun.id
      >>= fun set_up ->
      match (first locked, first set_up) with
      | false, _ -> Abbs_fc.return_ok `Busy
      | true, true -> Abbs_fc.return_ok `Ready
      | true, false ->
          Pgsql_io.Prepared_stmt.fetch dst_db (Sql.target_relations ()) ~f:(fun name kind ->
              (name, kind))
          >>= fun relations ->
          Pgsql_io.tx src_db ~f:(fun () ->
              execute src_db Sql.repeatable_read
              >>= fun () ->
              execute src_db Sql.catalog_path
              >>= fun () ->
              split_tables src_db
              >>= fun split ->
              let ahead =
                CCList.filter_map
                  (function
                    | name, `Ahead, _ -> Some name
                    | _, `Switch, _ -> None)
                  split
              in
              Pgsql_io.Prepared_stmt.fetch
                src_db
                (Sql.made_relations ())
                ~f:(fun name kind -> (name, kind))
                ahead
              >>= fun made ->
              let partitioned =
                CCList.filter_map
                  (function
                    | name, _, "p" -> Some name
                    | _ -> None)
                  split
              in
              let serials =
                CCList.filter_map
                  (function
                    | name, "serial" -> Some name
                    | _ -> None)
                  made
              in
              let taken =
                CCList.filter
                  (fun (name, _) -> Sln_list.String.mem name (CCList.map fst relations))
                  made
              in
              let reserved =
                CCList.filter
                  (fun name -> Sln_list.String.mem name [ "manifest"; "progress" ])
                  ahead
              in
              match (partitioned, serials, taken, reserved) with
              | _ :: _, _, _, _ ->
                  merge_err
                    (Printf.sprintf
                       "the copy does not take partitioned tables: %s"
                       (commas partitioned))
              | [], _ :: _, _, _ ->
                  merge_err
                    (Printf.sprintf
                       "the copy does not take sequences owned by a column that is not an \
                        identity: %s"
                       (commas serials))
              | [], [], _ :: _, _ ->
                  merge_err
                    (Printf.sprintf
                       "the target has in public the names of relations that the copy makes: %s"
                       (commas (CCList.map fst taken)))
              | [], [], [], _ :: _ ->
                  merge_err
                    (Printf.sprintf
                       "the copy keeps its state under the names of these tables: %s"
                       (commas reserved))
              | [], [], [], [] -> (
                  Pgsql_io.Prepared_stmt.fetch src_db (Sql.ddl ()) ~f:CCFun.id ahead false
                  >>= fun ddl ->
                  Abbs_fc.List_result.map ~f:(table src_db) ahead
                  >>= fun tables ->
                  match
                    CCList.filter
                      (fun { Table.pk_types; name = _; cols = _; pk = _ } ->
                        CCList.exists
                          (fun (schema, _) -> not (CCString.equal schema "pg_catalog"))
                          pk_types)
                      tables
                  with
                  | [] -> Abbs_fc.return_ok (split, ddl, tables)
                  | others ->
                      merge_err
                        (Printf.sprintf
                           "the copy does not take a primary key of a type outside pg_catalog: %s"
                           (commas
                              (CCList.map
                                 (fun { Table.name; cols = _; pk = _; pk_types = _ } -> name)
                                 others)))))
          >>= fun (split, ddl, tables) ->
          Abbs_fc.List_result.map
            ~f:(fun table ->
              write (Tree.keys_table table)
              >>= fun create -> write (Tree.keys_key table) >>| fun key -> [ create; key ])
            tables
          >>= fun keys ->
          Abbs_fc.List_result.iter
            ~f:(execute dst_db)
            ([ Sql.create_schema; Sql.create_manifest; Sql.create_progress ]
            @ ddl
            @ CCList.flatten keys)
          >>= fun () ->
          Abbs_fc.List_result.iter
            ~f:(fun (name, split, _) ->
              Pgsql_io.Prepared_stmt.execute
                dst_db
                (Sql.add_manifest ())
                name
                (Split.to_string split))
            split
          >>= fun () ->
          Abbs_fc.List_result.iter
            ~f:(fun { Table.name; cols = _; pk = _; pk_types = _ } ->
              Pgsql_io.Prepared_stmt.execute dst_db (Sql.add_progress ()) name)
            tables
          >>| fun () ->
          Logs.info (fun m ->
              m
                "SETUP : ahead=%d : switch=%s"
                (CCList.length tables)
                (commas
                   (CCList.filter_map
                      (function
                        | name, `Switch, _ -> Some name
                        | _, `Ahead, _ -> None)
                      split)));
          `Ready)

let with_conns ~src ~dst f =
  Pgsql_pool.with_conn dst ~f:(fun dst_db ->
      Pgsql_pool.with_conn src ~f:(fun src_db -> f ~src_db ~dst_db))

let progress ~src_db ~dst_db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch dst_db (Sql.progress ()) ~f:(fun copied tables never oldest ->
      (copied, tables, never, oldest))
  >>= function
  | [] -> merge_err "merge_databases.progress gave no count"
  | (copied, tables, never, oldest) :: _ ->
      Pgsql_io.Prepared_stmt.fetch dst_db (Sql.copying ()) ~f:(fun name rows -> (name, rows))
      >>= fun copying ->
      (match copying with
        | [] -> Abbs_fc.return_ok []
        | _ :: _ ->
            Pgsql_io.Prepared_stmt.fetch
              src_db
              (Sql.estimates ())
              ~f:(fun name estimate -> (name, estimate))
              (CCList.map fst copying))
      >>| fun estimates ->
      {
        Progress.copied;
        tables;
        copying =
          CCList.map
            (fun (name, rows) ->
              ( name,
                rows,
                CCOption.filter
                  (fun estimate -> Int64.compare estimate 0L > 0)
                  (Sln_list.String.assoc_opt name estimates) ))
            copying;
        catch_up =
          (match (copied, oldest) with
          | 0L, _ -> `No_table_copied
          | _, Some seconds when Int64.equal never 0L ->
              `Ago (Duration.of_f (CCFloat.max 0.0 seconds))
          | _, (Some _ | None) -> `Never);
      }

(* The tables of the source that the manifest does not name, which a release made after the setup
   of the copy, with their kind, and the tables of the manifest that the source no longer has. *)
let new_and_gone_tables ~src_db ~manifest =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch src_db (Sql.split ()) ~f:(fun name _ kind -> (name, kind))
  >>| fun source ->
  ( CCList.filter (fun (name, _) -> not (Sln_list.String.mem name manifest)) source,
    CCList.filter (fun name -> not (Sln_list.String.mem name (CCList.map fst source))) manifest )

let count db name =
  let open Abbs_fc.Infix_result_monad in
  write (Tree.count name)
  >>= fun stmt ->
  Pgsql_io.Prepared_stmt.fetch db Pgsql_io.Typed_sql.(sql // Ret.bigint /^ stmt) ~f:CCFun.id
  >>| fun counts -> CCOption.get_or ~default:0L (CCList.head_opt counts)

(* The foreign keys, one after the other, until one does not hold. *)
let add_foreign_keys dst_db stmts =
  let open Abb.Future.Infix_monad in
  let rec add = function
    | [] -> Abbs_fc.return_ok `Held
    | stmt :: rest -> (
        execute dst_db stmt
        >>= function
        | Ok () -> add rest
        | Error (#Pgsql_io.err as err) -> Abbs_fc.return_ok (`Broken (stmt, err)))
  in
  add stmts

(* An error of [Pgsql_io] on one line, as the log and [checks] keep it: the code of PostgreSQL, its
   message, and its detail, which names the row of a key that does not hold.  Another error is its
   record, on one line. *)
let show_pgsql_err =
  let line code message = function
    | Some detail -> Printf.sprintf "%s %s (%s)" code message detail
    | None -> Printf.sprintf "%s %s" code message
  in
  function
  | `Foreign_key_err
      {
        Pgsql_io.code;
        message;
        detail;
        constraint_name = _;
        table_name = _;
        schema_name = _;
        column_name = _;
      }
  | `Integrity_err
      {
        Pgsql_io.code;
        message;
        detail;
        constraint_name = _;
        table_name = _;
        schema_name = _;
        column_name = _;
      }
  | `Unique_violation_err
      {
        Pgsql_io.code;
        message;
        detail;
        constraint_name = _;
        table_name = _;
        schema_name = _;
        column_name = _;
      } -> line code message detail
  | `Pgsql_err { Pgsql_io.code; message; detail; hint = _ }
  | `Deadlock_detected { Pgsql_io.code; message; detail; hint = _ }
  | `Lock_timeout { Pgsql_io.code; message; detail; hint = _ }
  | `Syntax_err { Pgsql_io.code; message; detail; hint = _ } -> line code message detail
  | (#Pgsql_io.frame_err | `Bad_result _ | `Statement_timeout | #Pgsql_io.sql_parse_err) as err ->
      CCString.concat " " (CCList.map CCString.trim (CCString.lines (Pgsql_io.show_err err)))

let show_err_line = function
  | `Merge_databases_err msg -> msg
  | #Pgsql_io.err as err -> show_pgsql_err err
  | #Pgsql_pool.err as err -> Pgsql_pool.show_err err

(* What the switch checks of the tables [names], once they hold their rows: the count of the rows of
   each table against the source, in the snapshot of [src_db], then the foreign keys between the
   tables, from the catalog of the source.  [`Keep] keeps the foreign keys, as the switch does;
   [`Take_back] takes them back to a savepoint, as the check does.  It gives the count of the
   foreign keys, and what does not hold: each table whose rows differ, and the first foreign key that
   does not hold, after which the transaction of [dst_db] failed unless [`Take_back]. *)
let verify ~keys ~src_db ~dst_db names =
  let open Abbs_fc.Infix_result_monad in
  Abbs_fc.List_result.map
    ~f:(fun name ->
      count src_db name
      >>= fun source ->
      count dst_db name
      >>| fun target ->
      match CCInt64.equal source target with
      | true -> None
      | false ->
          Some (Printf.sprintf "public.%s has %Ld rows, %Ld in the source" name target source))
    names
  >>= fun counts ->
  Pgsql_io.Prepared_stmt.fetch src_db (Sql.foreign_keys ()) ~f:CCFun.id names
  >>= fun foreign_keys ->
  (match keys with
    | `Keep -> add_foreign_keys dst_db foreign_keys
    | `Take_back ->
        execute dst_db Sql.savepoint
        >>= fun () ->
        add_foreign_keys dst_db foreign_keys
        >>= fun added -> execute dst_db Sql.rollback_to_savepoint >>| fun () -> added)
  >>| fun added ->
  ( CCList.length foreign_keys,
    CCList.filter_map CCFun.id counts
    @
    match added with
    | `Held -> []
    | `Broken (stmt, err) -> [ Printf.sprintf "%s does not hold: %s" stmt (show_pgsql_err err) ] )

(* The check, in the transaction of [dst_db] that holds its lock.  The row of each table in
   [progress] stays locked until the transaction ends: the slices skip the tables, and the catch-ups
   of the check read the source in one snapshot.  A count that differs, or a foreign key that does
   not hold, fails the check; an error stops it, as it stops a slice. *)
let check_locked ~src_db ~dst_db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch dst_db (Sql.lock_progress ()) ~f:(fun name phase uniques_built ->
      (name, phase, uniques_built))
  >>= fun rows ->
  match CCList.exists (fun (_, phase, _) -> not (CCString.equal phase "copied")) rows with
  | true -> Abbs_fc.return_ok `Copying
  | false -> (
      now ()
      >>= fun start ->
      Pgsql_io.tx src_db ~f:(fun () ->
          execute src_db Sql.repeatable_read
          >>= fun () ->
          execute src_db Sql.catalog_path
          >>= fun () ->
          execute src_db Sql.check_idle_timeout
          >>= fun () ->
          Abbs_fc.List_result.map
            ~f:(fun (name, _, uniques_built) ->
              table src_db name
              >>= fun table ->
              check_definition ~src_db ~dst_db ~uniques_built table
              >>= fun () ->
              catch_up_read ~src_db ~dst_db table
              >>= fun (gone, incoming) ->
              uniques ~src_db ~uniques_built name
              >>= fun uniques ->
              catch_up_apply ~dst_db ~uniques table
              >>= fun () ->
              execute src_db Sql.drop_source_temps
              >>= fun () -> execute dst_db Sql.drop_target_temps >>| fun () -> gone + incoming)
            rows
          >>= fun caught_up ->
          verify ~keys:`Take_back ~src_db ~dst_db (CCList.map (fun (name, _, _) -> name) rows)
          >>| fun (foreign_keys, problems) -> (caught_up, foreign_keys, problems))
      >>= fun (caught_up, foreign_keys, problems) ->
      now ()
      >>= fun at ->
      let summary =
        Printf.sprintf
          "tables=%d : foreign keys=%d : rows caught up=%d : seconds=%.1f"
          (CCList.length rows)
          foreign_keys
          (CCList.fold_left ( + ) 0 caught_up)
          (at -. start)
      in
      match problems with
      | [] ->
          Pgsql_io.Prepared_stmt.execute dst_db (Sql.add_check ()) true summary
          >>| fun () ->
          Logs.info (fun m -> m "VALID : %s" summary);
          `Passed summary
      | _ :: _ ->
          let detail = CCString.concat "; " problems ^ " : " ^ summary in
          Pgsql_io.Prepared_stmt.execute dst_db (Sql.add_check ()) false detail
          >>| fun () ->
          Logs.err (fun m -> m "INVALID : %s" detail);
          `Failed detail)

(* The check, when no other server checks.  [`Due] checks only when no check ran since a slice of
   this server found one due. *)
let check_copy ~timing ~src_db ~dst_db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.tx dst_db ~f:(fun () ->
      execute dst_db Sql.catalog_path
      >>= fun () ->
      execute dst_db Sql.check_idle_timeout
      >>= fun () ->
      Pgsql_io.Prepared_stmt.fetch dst_db (Sql.check_lock ()) ~f:CCFun.id
      >>= fun locked ->
      match first locked with
      | false -> Abbs_fc.return_ok `Busy
      | true -> (
          execute dst_db Sql.create_checks
          >>= fun () ->
          (match timing with
            | `Now -> Abbs_fc.return_ok false
            | `Due ->
                Pgsql_io.Prepared_stmt.fetch dst_db (Sql.checked_lately ()) ~f:CCFun.id >>| first)
          >>= function
          | true -> Abbs_fc.return_ok `Busy
          | false -> check_locked ~src_db ~dst_db))

(* Due once every table is copied, and no check ran for [check_every]. *)
let check_due dst_db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch dst_db (Sql.copying_left ()) ~f:CCFun.id
  >>= fun copying ->
  match first copying with
  | true -> Abbs_fc.return_ok false
  | false -> (
      Pgsql_io.Prepared_stmt.fetch dst_db (Sql.checks_exist ()) ~f:CCFun.id
      >>= fun exist ->
      match first exist with
      | false -> Abbs_fc.return_ok true
      | true ->
          Pgsql_io.Prepared_stmt.fetch dst_db (Sql.checked_lately ()) ~f:CCFun.id
          >>| fun lately -> not (first lately))

let check ~src ~dst () =
  with_conns ~src ~dst (fun ~src_db ~dst_db -> check_copy ~timing:`Now ~src_db ~dst_db)

let slice ?(batch_rows = default_batch_rows) ~budget ~src ~dst () =
  let open Abbs_fc.Infix_result_monad in
  with_conns ~src ~dst (fun ~src_db ~dst_db ->
      now ()
      >>= fun start ->
      let deadline = start +. Duration.to_f budget in
      (* The next step starts when the budget allows a step as long as the last one. *)
      let rec steps ~last ~count ~finished =
        now ()
        >>= fun at ->
        match at +. last > deadline with
        | true -> Abbs_fc.return_ok (count, finished)
        | false -> (
            step ~mode:`Slice ~batch_rows ~src_db ~dst_db
            >>= function
            | `Nothing -> Abbs_fc.return_ok (count, finished)
            | `Worked ->
                now () >>= fun after -> steps ~last:(after -. at) ~count:(count + 1) ~finished
            | `Copied_table ->
                now ()
                >>= fun after ->
                steps ~last:(after -. at) ~count:(count + 1) ~finished:`Finished_a_table)
      in
      Pgsql_io.Prepared_stmt.fetch dst_db (Sql.switch_ran ()) ~f:CCFun.id
      >>= fun switched ->
      match first switched with
      | true ->
          Logs.info (fun m -> m "SWITCHED : the target holds the Stategraph tables");
          Abbs_fc.return_ok ()
      | false -> (
          setup ~src_db ~dst_db
          >>= function
          | `Busy -> Abbs_fc.return_ok ()
          | `Ready -> (
              Pgsql_io.Prepared_stmt.fetch dst_db (Sql.manifest ()) ~f:(fun name _ -> name)
              >>= fun manifest ->
              new_and_gone_tables ~src_db ~manifest
              >>= fun (added, gone) ->
              (match added with
              | [] -> ()
              | _ :: _ ->
                  Logs.warn (fun m ->
                      m
                        "NEW_TABLES : the source has tables that a release made after the copy \
                         started, which the switch copies whole: %s"
                        (commas (CCList.map fst added))));
              (match gone with
              | [] -> ()
              | _ :: _ ->
                  Logs.err (fun m ->
                      m
                        "GONE_TABLES : the source no longer has these tables of the copy: %s"
                        (commas gone)));
              steps ~last:0.0 ~count:0 ~finished:`No_table_finished
              >>= fun (count, finished) ->
              check_due dst_db
              >>= fun due ->
              (match due with
                | true ->
                    check_copy ~timing:`Due ~src_db ~dst_db
                    >>| fun (_ : [ `Busy | `Copying | `Failed of string | `Passed of string ]) -> ()
                | false -> Abbs_fc.return_ok ())
              >>= fun () ->
              now ()
              >>= fun at ->
              progress ~src_db ~dst_db
              >>| fun progress ->
              Logs.info (fun m ->
                  m "SLICE : steps=%d : seconds=%.1f : %a" count (at -. start) Progress.pp progress);
              (* The slice that copied the last batch of the last table to copy says so. *)
              match (finished, progress.Progress.copying) with
              | `Finished_a_table, [] ->
                  Logs.info (fun m ->
                      m "COPIED : every table is copied : tables=%Ld" progress.Progress.tables)
              | `Finished_a_table, _ :: _ | `No_table_finished, _ -> ())))

let final ?(batch_rows = default_batch_rows) ~src ~dst () =
  let open Abbs_fc.Infix_result_monad in
  with_conns ~src ~dst (fun ~src_db ~dst_db ->
      let rec steps since =
        step ~mode:(`Final since) ~batch_rows ~src_db ~dst_db
        >>= function
        | `Nothing -> Abbs_fc.return_ok ()
        | `Worked | `Copied_table -> steps since
      in
      Pgsql_io.Prepared_stmt.fetch dst_db (Sql.set_up ()) ~f:CCFun.id
      >>= fun set_up ->
      match first set_up with
      | false -> merge_err "the copy has not run: the target has no merge_databases.progress"
      | true -> (
          Pgsql_io.Prepared_stmt.fetch dst_db (Sql.now ()) ~f:CCFun.id
          >>= function
          | since :: _ -> steps since
          | [] -> merge_err "the target gave no time"))

let ahead db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch db (Sql.manifest ()) ~f:(fun name copied -> (name, copied))
  >>| CCList.filter_map (function
    | name, "ahead" -> Some name
    | _ -> None)

(* The rows of a table, whole: a table that waits for the switch is small. *)
let copy_table ~src_db ~dst_db ({ Table.name; cols; pk = _; pk_types = _ } as table) =
  let open Abbs_fc.Infix_result_monad in
  write (Tree.whole table)
  >>= fun select ->
  quote_name name
  >>= fun quoted ->
  quote_names cols
  >>= fun quoted_cols ->
  Pgsql_io.copy_pipe ~src:src_db ~select ~dst:dst_db ~table:("public." ^ quoted) ~cols:quoted_cols

let switch ~src_db ~dst_db =
  let open Abbs_fc.Infix_result_monad in
  execute dst_db Sql.catalog_path
  >>= fun () ->
  Pgsql_io.Prepared_stmt.fetch dst_db (Sql.manifest ()) ~f:(fun name copied -> (name, copied))
  >>= fun manifest ->
  Pgsql_io.tx src_db ~f:(fun () ->
      execute src_db Sql.repeatable_read
      >>= fun () ->
      execute src_db Sql.catalog_path
      >>= fun () ->
      (* The tables that a release made after the setup of the copy: the switch makes them and
         copies them whole, as the tables that wait for it, but those that the setup refuses. *)
      new_and_gone_tables ~src_db ~manifest:(CCList.map fst manifest)
      >>= fun (added, (_ : string list)) ->
      Pgsql_io.Prepared_stmt.fetch
        src_db
        (Sql.made_relations ())
        ~f:(fun name kind -> (name, kind))
        (CCList.map fst added)
      >>= fun made ->
      let partitioned =
        CCList.filter_map
          (function
            | name, "p" -> Some name
            | _ -> None)
          added
      in
      let serials =
        CCList.filter_map
          (function
            | name, "serial" -> Some name
            | _ -> None)
          made
      in
      (match (partitioned, serials) with
        | _ :: _, _ ->
            merge_err
              (Printf.sprintf
                 "the switch does not take partitioned tables, which a release made after the copy \
                  started: %s"
                 (commas partitioned))
        | [], _ :: _ ->
            merge_err
              (Printf.sprintf
                 "the switch does not take sequences owned by a column that is not an identity, of \
                  tables that a release made after the copy started: %s"
                 (commas serials))
        | [], [] -> Abbs_fc.return_ok (CCList.map fst added))
      >>= fun added ->
      (match added with
      | [] -> ()
      | _ :: _ ->
          Logs.info (fun m ->
              m "SWITCH : tables made after the copy started, copied whole: %s" (commas added)));
      let names = CCList.map fst manifest @ added in
      let at_switch =
        CCList.filter_map
          (function
            | name, "switch" -> Some name
            | _ -> None)
          manifest
        @ added
      in
      Pgsql_io.Prepared_stmt.fetch src_db (Sql.ddl ()) ~f:CCFun.id at_switch false
      >>= fun ddl ->
      Abbs_fc.List_result.iter ~f:(execute dst_db) ddl
      >>= fun () ->
      Abbs_fc.List_result.map ~f:(table ~need_key:false src_db) at_switch
      >>= fun switched ->
      Abbs_fc.List_result.map ~f:(copy_table ~src_db ~dst_db) switched
      >>= fun rows ->
      (* The rows of these tables are of one snapshot: their unique constraints and their unique
         indexes come after them, as at the first catch-up of a table copied ahead. *)
      Pgsql_io.Prepared_stmt.fetch src_db (Sql.ddl ()) ~f:CCFun.id at_switch true
      >>= fun uniques ->
      Abbs_fc.List_result.iter ~f:(execute dst_db) uniques
      >>= fun () ->
      (* The storage parameters and the comments of the tables, which the copy does not make: those
         of the source at the switch. *)
      Pgsql_io.Prepared_stmt.fetch src_db (Sql.storage ()) ~f:CCFun.id names
      >>= fun storage ->
      Abbs_fc.List_result.iter ~f:(execute dst_db) storage
      >>= fun () ->
      Pgsql_io.Prepared_stmt.fetch src_db (Sql.sequences ()) ~f:CCFun.id names
      >>= fun sequences ->
      (* [setval] gives the value that it sets. *)
      Abbs_fc.List_result.iter
        ~f:(fun stmt ->
          Pgsql_io.Prepared_stmt.fetch
            dst_db
            Pgsql_io.Typed_sql.(sql // Ret.bigint /^ stmt)
            ~f:CCFun.id
          >>| fun (_ : int64 list) -> ())
        sequences
      >>= fun () ->
      verify ~keys:`Keep ~src_db ~dst_db names
      >>= fun (foreign_keys, problems) ->
      match problems with
      | [] ->
          Logs.info (fun m ->
              m
                "SWITCH : tables=%d : copied at the switch=%d rows : sequences=%d : foreign keys=%d"
                (CCList.length names)
                (CCList.fold_left ( + ) 0 rows)
                (CCList.length sequences)
                foreign_keys);
          Abbs_fc.return_ok ()
      | _ :: _ ->
          merge_err
            (Printf.sprintf
               "the target does not hold what the source holds: %s"
               (CCString.concat "; " problems)))
  >>= fun () -> execute dst_db "drop schema merge_databases cascade"

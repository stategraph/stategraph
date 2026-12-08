(** The tests at the end of the steps of [migrate] (RFD 3223, "Post-conditions"). A test is a query
    that gives [true] when the step left what it must leave. [migrate] runs the tests of a step at
    its end, and stops before the next step when one fails. A failure gives [`Test_err], with the
    step, the test and its query. The tests read the catalog and a few rows: they cost a start
    little. *)

type err =
  [ `Test_err of string
  | `Config_err of Terrat_config.err
  | `Orchestration_db_err of string
  | Pgsql_io.err
  | Pgsql_pool.err
  ]
[@@deriving show]

(** [after_layout config storage layout] runs the tests of the layout step, on the database of
    DB_NAME, for [layout], the layout that the step detected:

    - every layout: the bridge is gone, and the orchestration history is not both in
      [orchestration.migrations] and in [public.migrations];
    - [`T]: [public] holds no table, view, or routine, but the members of an extension;
    - [`E], [`S], [`St], [`Copied] and [`G]: no orchestration table is left in [public];
    - [`T], [`St], [`Copied] and [`G]: the orchestration tables are tables of [orchestration];
    - [`S], [`St] and [`Copied]: the Stategraph tables are tables of [public];
    - [`St] and [`Copied]: the merge marker names the database of TERRAT_DB_NAME, and that database
      holds its orchestration tables in [premerge] only;
    - [`Merging]: the orchestration tables are tables of [orchestration], the Stategraph tables are
      tables of [public], the schema [merge_databases] is gone, and every foreign key of [public] is
      valid. *)
val after_layout :
  Sgs_config.t -> Sgs_storage.t -> Sgs_cli_lib_layout.t -> (unit, [> err ]) result Abb.Future.t

(** [after_migrate storage] runs the tests of the end of [migrate], on the database of DB_NAME: the
    database is G, [public.migrations] holds {!Sgs_migrations.names}, no [orchestration.migrations]
    is left, [pgcrypto] is in [public], the 14 orchestration trigger functions are pinned, and the
    schema [terrateam_admin] is gone. *)
val after_migrate : Sgs_storage.t -> (unit, [> err ]) result Abb.Future.t

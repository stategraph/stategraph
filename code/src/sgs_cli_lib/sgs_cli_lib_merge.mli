(** ST to G on a self-hosted server (RFD 3223): the copy of the orchestration database into the
    database of DB_NAME, at start. DB_NAME does not change.

    The layout detection runs the first steps: {!check_size}, and the move of the orchestration
    tables of the orchestration database to the schema [orchestration].
    [run config storage ~drop_bridge], on the database of DB_NAME, then:

    + runs the orchestration history alone on the orchestration database ({!Terrat_migrations.run});
    + in a transaction of the orchestration database, locks its orchestration tables in [exclusive]
      mode;
    + in one transaction of the database of DB_NAME: drops its bridge ([drop_bridge], which runs in
      that transaction), runs the one list up to its last frozen orchestration entry
      ({!Sgs_migrations.run_frozen}), which creates the orchestration tables there as the
      orchestration database has them, creates the bridge of the copy, a [postgres_fdw] server at
      STATEGRAPH_FDW_HOST and STATEGRAPH_FDW_PORT, empties its orchestration tables, disables their
      user triggers, creates the partitions of the orchestration database, copies every table
      through the bridge, parents first, checks that each table has as many rows as the
      orchestration database, enables the triggers again, writes the merge marker, the table
      [public.orchestration_merge], and drops the bridge. A table whose rows differ rolls the copy
      back;
    + in the transaction that holds the locks, moves the orchestration tables of the orchestration
      database to the schema [premerge].

    [migrate] then runs the rest of the one list, the new migrations, on the copied rows. A copy
    that fails leaves the database of DB_NAME as it was: a server of the release before R starts on
    it again.

    A start that finds the marker copies nothing, and {!retire}s the orchestration database. Of two
    starts that copy at once, the second waits for the locks of the first, and fails once the tables
    moved: it copies nothing. *)

type err =
  [ `Merge_err of string
  | Pgsql_io.err
  | Pgsql_pool.err
  ]
[@@deriving show]

(** [check_size config db schema] stops when the orchestration tables of [db], in [schema], are
    above STATEGRAPH_MERGE_SIZE_LIMIT_MB and STATEGRAPH_MERGE_ABOVE_SIZE_LIMIT is not set. The
    message names that variable. It writes nothing. *)
val check_size :
  Sgs_config.t ->
  Pgsql_io.t ->
  [ `Public | `Orchestration ] ->
  (unit, [> `Merge_err of string | Pgsql_io.err ]) result Abb.Future.t

(** [merged db] is whether the database of [db] holds the merge marker: its copy is complete. *)
val merged : Pgsql_io.t -> (bool, [> Pgsql_io.err ]) result Abb.Future.t

(** [retire ()] moves the orchestration tables of the orchestration database to the schema
    [premerge], when it still holds them: the copy committed, and its move did not. *)
val retire : unit -> (unit, [> err ]) result Abb.Future.t

val run :
  Sgs_config.t ->
  Sgs_storage.t ->
  drop_bridge:(Pgsql_io.t -> (unit, Pgsql_io.err) result Abb.Future.t) ->
  (unit, [> err ]) result Abb.Future.t

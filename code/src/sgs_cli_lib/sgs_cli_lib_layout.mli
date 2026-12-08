(** The layout of the databases at the start of [migrate] (RFD 3223, "Layout detection"), and the
    conversions that every release from R on makes.

    The server reads the database of DB_NAME. When TERRAT_DB_NAME names another database, it reads
    that database too, also with orchestration off. A layout that matches none is refused.

    A database whose conversion completed at an earlier start is [`G], and the server reads nothing
    else: its [public.migrations] holds the first migration after the frozen lists
    ({!Sgs_migrations.past_frozen}). TERRAT_DB_* can then be stale. *)

(** The schema that holds the orchestration tables of the orchestration database: [`Public] before
    their move, [`Orchestration] after it. *)
type schema =
  [ `Public
  | `Orchestration
  ]
[@@deriving show]

type t =
  [ `E  (** No table. *)
  | `S  (** The Stategraph tables in [public], no orchestration table. *)
  | `T  (** The orchestration tables in [public] of DB_NAME, no Stategraph table. *)
  | `St of schema
    (** Two databases: the Stategraph tables in [public] of DB_NAME, and the orchestration tables in
        the database of TERRAT_DB_NAME. Also an ST copy that stopped before the copy: the
        orchestration tables of DB_NAME then hold no data. *)
  | `Copied
    (** An ST copy that committed: the database of DB_NAME holds the merge marker, and the
        orchestration database still holds its tables. *)
  | `Merging
    (** The database of DB_NAME of the merge of Stategraph Cloud: the orchestration tables, in
        [orchestration] since #3943, and the Stategraph tables that the servers of the release
        before R copied into [public], with the state of the copy in [merge_databases]
        ({!Sgs_merge_databases}). *)
  | `G
    (** One database: the Stategraph tables in [public], the orchestration tables in
        [orchestration]. *)
  ]
[@@deriving show]

type err =
  [ `Layout_refused of string
  | `Config_err of Terrat_config.err
  | `Orchestration_db_err of string
  | `Migrations_err of Sgs_migrations.err
  | Pgsql_io.err
  | Pgsql_pool.err
  ]
[@@deriving show]

(** [run config storage] detects the layout, refuses a layout that matches none, converts it to G,
    and returns the layout that it detected, on which the tests of the step run
    ({!Sgs_cli_lib_postconditions}):

    - [`T] refuses while another session is connected to the database, and moves its orchestration
      tables to [orchestration].
    - [`St] checks the size of the orchestration database, moves its orchestration tables to
      [orchestration] when they are in [public], then, in one transaction of the database of
      DB_NAME, drops its bridge and copies the orchestration tables into it ({!Sgs_cli_lib_merge}).
      DB_NAME does not change.
    - [`Copied] moves the orchestration tables of the orchestration database to [premerge].
    - [`E] drops a stale bridge, with its foreign schemas once empty: the one list creates the
      schema [orchestration] and the orchestration tables there, also where orchestration is off.
    - [`S] does the same, and runs the one list up to its last frozen orchestration entry in the
      transaction that drops the bridge ({!Sgs_migrations.run_frozen}): a start that stops before
      that commit leaves the database as the release before R left it.
    - [`Merging] refuses without STATEGRAPH_MERGE_FROM_DB, and while another session of its database
      user is connected to either database. It catches up from the database of
      STATEGRAPH_MERGE_FROM_DB ({!Sgs_merge_databases.final}), then, in one transaction, moves the
      orchestration objects that [public] still holds beside the copied tables to [orchestration],
      and completes the copy ({!Sgs_merge_databases.switch}).

    With STATEGRAPH_MERGE_FROM_DB, it refuses every other layout, but [`G] whose database holds the
    Stategraph tables: the switch committed at an earlier start. A database that the copy of
    Stategraph Cloud did not reach would otherwise convert without the Stategraph tables of the
    source. A database that converted at an earlier start is not refused.

    Each move runs in one transaction and does nothing on a database that moved already. Of two
    starts that convert at once, one may fail; it changes nothing, and its next start continues. A
    refusal comes before any write. *)
val run : Sgs_config.t -> Sgs_storage.t -> (t, [> err ]) result Abb.Future.t

(** [with_orchestration_db config ~f] runs [f] on a connection to the database of TERRAT_DB_NAME,
    and gives [None] when TERRAT_DB_NAME names the database of DB_NAME, or a database that does not
    exist. Any other error of the connection stops: a server that guessed on a network error could
    create a second, empty orchestration schema. *)
val with_orchestration_db :
  Sgs_config.t ->
  f:
    (Pgsql_io.t ->
    ( 'a option,
      ([> `Config_err of Terrat_config.err | `Orchestration_db_err of string ] as 'e) )
    result
    Abb.Future.t) ->
  ('a option, 'e) result Abb.Future.t

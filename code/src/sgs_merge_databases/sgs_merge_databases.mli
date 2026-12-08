(** The copy of the Stategraph tables into the orchestration database of Stategraph Cloud, before
    the downtime of its merge (RFD 3223, "ST to G on Stategraph Cloud").

    The source is the database of the Stategraph tables. The target is the orchestration database,
    whose schema [orchestration] holds the orchestration tables. The copy makes in [public] of the
    target every Stategraph table but the tables without a primary key, which wait for the switch,
    and refuses a target whose [public] already holds a relation of the names that it makes, and a
    table whose primary key has a type outside [pg_catalog]. It makes their checks, their primary
    keys and their other indexes before their rows, their unique constraints and their unique
    indexes at the first catch-up of each table, and never their foreign keys: the switch adds them.
    Until its first catch-up, a table holds rows of several snapshots of the source, which can break
    a unique constraint: a row copied before an update gave its name to another row, and that other
    row, copied after the update.

    The copy keeps its state in the schema [merge_databases] of the target:

    - [manifest]: each Stategraph table, and whether it is copied [ahead] or at the [switch];
    - [progress]: for each table copied ahead, [copying] with the primary key of the last row that
      it copied, or [copied] with the time of its last catch-up, the time of its last batch or
      catch-up ([worked_at]), and whether its unique constraints and its unique indexes exist;
    - for each table copied ahead, a table of keys of the same name: the primary key, the [ctid] and
      the [xmin] of each version of a row that the copy wrote. An insert, an update or a delete in
      the source since then makes or removes a version of another [(ctid, xmin)];
    - [checks]: the time, the result and the detail of each check ({!check}).

    The copy writes nothing in the source: it reads it, in transactions whose temporary tables go
    with them. *)

type err =
  [ `Merge_databases_err of string
  | Pgsql_io.err
  | Pgsql_pool.err
  ]
[@@deriving show]

(** [show_err_line err] is [err] on one line, as the log keeps it: the message of a
    [`Merge_databases_err], or the code, the message and the detail of an error of PostgreSQL. *)
val show_err_line : err -> string

(** [slice ?batch_rows ~budget ~src ~dst ()] works on the copy for about [budget] at most:

    + The first slice makes the state and the tables in the target.
    + Each slice then takes a table that no other slice holds. It copies the table by batches of
      [batch_rows] rows, 10000 by default, in the order of its primary key. Once the table is
      copied, it catches it up: in one snapshot of the source, it compares the versions of the table
      with the keys, deletes the rows of the versions gone, and copies the new versions. The first
      catch-up of a table also makes its unique constraints and its unique indexes. It goes on with
      the next table while the budget allows another step as long as the last one.

    Each batch, and each catch-up of a table, is one snapshot of [src] and one transaction of [dst]
    that also records the progress: a slice that stops loses the step that it was in, and the next
    slice goes on from the last step recorded. Slices on several servers at once take different
    tables. A slice does nothing once the target holds the Stategraph tables, and no state of the
    copy: the switch ran.

    A step that fails the same way at each try stops the copy: it records nothing, so its table
    stays the next one to work on, and each slice fails on it until the copy starts again. A table
    whose definition differs between the source and the target does so: its columns with their
    types, collations, identities, generated expressions, defaults and [not null], its checks, its
    primary key and its other indexes, and its unique constraints and its unique indexes once made.
    A release migrated it since the copy started. So does a table that the source no longer has,
    which a release dropped, and a unique constraint or a unique index that the first catch-up of a
    table cannot make.

    Once it ends, a slice logs the state of the copy: the tables copied out of the tables copied
    ahead, the rows that each table still copying has, against the planner's count of its rows in
    the source, and how long ago the oldest catch-up of a copied table ran. The slice that copies
    the last batch of the last table to copy logs that every table is copied.

    Each slice also compares the tables of the source with its manifest. It warns of the tables that
    a release made after the setup, which the switch copies whole, and logs an error for the tables
    of the manifest that the source no longer has, which stop the copy and the switch.

    Once every table is copied, a slice whose steps succeeded checks the copy ({!check}) when no
    check ran for an hour. *)
val slice :
  ?batch_rows:int ->
  budget:Duration.t ->
  src:Pgsql_pool.t ->
  dst:Pgsql_pool.t ->
  unit ->
  (unit, [> err ]) result Abb.Future.t

(** [check ~src ~dst ()] checks that the target would pass the switch, with no budget: in one
    transaction of the target, it catches up every table from one snapshot of the source, compares
    the count of the rows of each table with the source, and adds the foreign keys between the
    copied tables, as the switch does. Then it takes the foreign keys back: the copy goes on. It
    records the result in [checks], and logs [VALID], or [INVALID] with the counts that differ and
    the first foreign key that does not hold, with the row that breaks it, on one line.

    It gives [`Copying] while a table is still copying, and [`Busy] while another server checks. A
    table whose definition differs, or that the source no longer has, stops it with an error, as it
    stops a slice. *)
val check :
  src:Pgsql_pool.t ->
  dst:Pgsql_pool.t ->
  unit ->
  ([ `Busy | `Copying | `Failed of string | `Passed of string ], [> err ]) result Abb.Future.t

(** [final ?batch_rows ~src ~dst ()] copies the rest of each table, then catches up each table one
    time, with no budget. The switch runs it once no server writes the source. It keeps the state of
    the copy, which the switch drops: after a [final] that stops, or a switch that fails, the slices
    or the next [final] continue the copy, also if servers wrote the source in between. *)
val final :
  ?batch_rows:int ->
  src:Pgsql_pool.t ->
  dst:Pgsql_pool.t ->
  unit ->
  (unit, [> err ]) result Abb.Future.t

(** [ahead db] is the tables that the copy copies before the downtime, from the manifest of the
    target [db]. *)
val ahead : Pgsql_io.t -> (string list, [> Pgsql_io.err ]) result Abb.Future.t

(** [switch ~src_db ~dst_db] completes the copy in the transaction of [dst_db] that the caller
    holds, once {!final} ran and the orchestration objects of [public] of the target moved: it makes
    the tables that waited for the switch, copies their rows, then makes their unique constraints
    and their unique indexes, gives every table the storage parameters and the comments that it has
    in the source, which the copy does not make, sets the identity sequences of the Stategraph
    tables to their values in the source, adds their foreign keys, which it validates, checks that
    each table has the rows of the source, and drops the schema [merge_databases]. It reads the
    source in one snapshot.

    A table of the source that the manifest does not name, which a release made after the setup of
    the copy, it makes and copies whole, as the tables that waited for the switch. It refuses, as
    the setup does, partitioned tables and sequences owned by a column that is not an identity. *)
val switch : src_db:Pgsql_io.t -> dst_db:Pgsql_io.t -> (unit, [> err ]) result Abb.Future.t

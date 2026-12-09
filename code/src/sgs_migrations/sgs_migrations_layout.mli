(** What one database holds before the one list runs on it (RFD 3223, "Layout detection"), and the
    move of the orchestration tables of [public] to [orchestration] ("T to G"). The [migrate] of the
    Stategraph server and the [migrate] of the Terrateam server both convert a database with it. *)

(** Where a database holds the orchestration tables: [`Public] before their move, [`Orchestration]
    after it, [`Several] in both schemas, [`None] in neither. *)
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

(** [probe db] is whether [db] holds the Stategraph tables ([public.tenants]), and where it holds
    the orchestration tables ([github_installations]). *)
val probe : Pgsql_io.t -> (bool * place, [> Pgsql_io.err ]) result Abb.Future.t

(** [copying db] is whether [db] holds the copy of the Stategraph tables that Stategraph Cloud makes
    before its merge (the schema [merge_databases], {!Sgs_merge_databases}). *)
val copying : Pgsql_io.t -> (bool, [> Pgsql_io.err ]) result Abb.Future.t

(** [retired db] is whether [db] holds the schema [premerge]: [db] is the orchestration database of
    an ST whose copy into the database of DB_NAME completed, and its orchestration tables are an old
    copy. *)
val retired : Pgsql_io.t -> (bool, [> Pgsql_io.err ]) result Abb.Future.t

(** [move_objects ~exclude db] creates the schema [orchestration] and moves the objects of [public]
    there, in the transaction that the caller holds on [db]: the tables, but those named in
    [exclude], with their indexes, constraints, triggers and owned sequences, then the views, the
    materialized views and the routines. The members of an extension stay in [public]. *)
val move_objects :
  exclude:string list -> Pgsql_io.t -> (unit, [> Pgsql_io.err ]) result Abb.Future.t

(** [move ?guard db] moves the orchestration objects of [public] to [orchestration] with
    {!move_objects}, in one transaction, when [db] holds them in [public]; else it does nothing.

    With [~guard:application_name], it refuses while a session other than the one of [db], and whose
    [application_name] is not [application_name], is connected to the database: a Terrateam server
    that still runs would read and write the tables of [public] through its default path. A refusal
    changes nothing.

    Of two moves at once, the second fails and changes nothing. *)
val move : ?guard:string -> Pgsql_io.t -> (unit, [> err ]) result Abb.Future.t

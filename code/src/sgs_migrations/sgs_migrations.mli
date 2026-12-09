(** The errors of the one list. *)
type run_err =
  [ `Migration_err of [ Pgsql_io.err | Pgsql_pool.err | `Mql_err of Mql.Ast.err ]
  | `Consistency_err of Data_mig.Error.Consistency.t
  ]
[@@deriving show]

type err =
  [ run_err
  | `Config_err of Terrat_config.err
  ]
[@@deriving show]

(** [run config storage] runs the one list of RFD 3223: the Stategraph history, the orchestration
    history ({!Terrat_migrations}), then every new migration. [public.migrations] records it. An
    entry of the orchestration history runs with [search_path = orchestration, public], and its
    tables go to the schema [orchestration], which the last entry of the Stategraph history,
    [create-schema-orchestration], creates. Each entry of the two histories, frozen at R, runs in
    its transaction, written without [CONCURRENTLY]: a start that stops in one rolls it back, and
    the next start runs it again.

    A database that ran the orchestration list holds its names in [orchestration.migrations], once
    the conversion of the layout moved its tables. [run] adopts them first, once: it checks that
    they are a prefix of the orchestration history, runs the Stategraph history to its end, writes
    the names with the prefix [terrateam/] into [public.migrations] after every Stategraph row, and
    drops [orchestration.migrations], in one transaction with the names: of two starts that adopt at
    once, one commits, and the other fails and changes nothing.

    After the list, [run] logs each stored sensitive value that is still the MQL mask; a failed
    report does not fail [run]. *)
val run : Sgs_config.t -> Pgsql_pool.t -> (unit, [> err ]) result Abb.Future.t

(** [run_terrat terrat_config storage] runs the one list as {!run} does, for a Terrateam server,
    which has no Stategraph configuration: [terrat_config] is its configuration, and [storage] is a
    pool on the database of [terrat_config] whose connections set [search_path = public]. It does
    not log the masked sensitive values: a Terrateam server does not use the Stategraph tables. *)
val run_terrat : Terrat_config.t -> Pgsql_pool.t -> (unit, [> run_err ]) result Abb.Future.t

(** The names of the one list, in its order: after {!run}, [public.migrations] holds them, in the
    order of its dates. *)
val names : string list

(** [past_frozen db] is whether [public.migrations] of [db] holds the first migration after the
    frozen lists, [pin-orchestration-trigger-search-path]: a complete {!run} of R or of a later
    release ran on [db]. {!run_frozen} stops before that migration. *)
val past_frozen : Pgsql_io.t -> (bool, [> Pgsql_io.err ]) result Abb.Future.t

(** [run_frozen config storage db] runs the one list up to its last frozen orchestration entry,
    after the adoption step, every entry in the transaction that the caller holds on [db]. The copy
    of an ST (RFD 3223, "ST to G on a self-hosted server") runs it in its transaction of the
    database of DB_NAME: both sides then have the tables of the frozen histories, a copy that fails
    leaves the database of DB_NAME as it was, and the new migrations run after the copy, on the
    copied rows. The conversion of an S runs it in the transaction that drops the bridge. The
    background part of an orchestration entry does not run: the copied rows come from the
    orchestration database, which ran it, and the orchestration tables of an S are empty. *)
val run_frozen : Sgs_config.t -> Pgsql_pool.t -> Pgsql_io.t -> (unit, [> err ]) result Abb.Future.t

module Tests : sig
  (** Run the statements of the migration [restore-masked-sensitive-values] on [db]. *)
  val restore_masked_sensitive_values :
    Pgsql_io.t -> (unit, [> `Mql_err of Mql.Ast.err | Pgsql_io.err ]) result Abb.Future.t
end

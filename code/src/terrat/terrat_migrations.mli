(** The orchestration history (RFD 3223): the migrations of the orchestration tables, frozen at R.
    They run in the schema [orchestration], as entries of the one list of {!Sgs_migrations}, which
    names each [terrateam/<name>]. A new migration goes at the end of the one list, not here. Each
    entry runs in its transaction, written without [CONCURRENTLY]. *)

module Migrate : sig
  type tx = Pgsql_io.t

  type 'a t = {
    config : Terrat_config.t;
    storage : Terrat_storage.t;  (** The pool of the orchestration path. *)
    tx : 'a;
  }

  type err =
    [ Pgsql_io.err
    | Pgsql_pool.err
    | `Mql_err of Mql.Ast.err
    ]
end

(** The entries, each in the form that [Data_mig] runs. *)
val migrations :
  (string
  * (Migrate.tx Migrate.t ->
    ( [ `Sync | `Async of unit Migrate.t -> (unit, Migrate.err) result Abb.Future.t ],
      Migrate.err )
    result
    Abb.Future.t))
  list

(** [run config storage] runs this history alone, recorded in [orchestration.migrations] of the
    database of [storage], a pool of the orchestration path. The copy of a self-hosted ST (RFD 3223,
    "ST to G on a self-hosted server") brings the old orchestration database up to date with it: the
    copy needs the same tables on both sides. *)
val run :
  Terrat_config.t ->
  Terrat_storage.t ->
  ( unit,
    [> `Migration_err of [ Pgsql_io.err | Pgsql_pool.err | `Mql_err of Mql.Ast.err ]
    | `Consistency_err of Data_mig.Error.Consistency.t
    ] )
  result
  Abb.Future.t

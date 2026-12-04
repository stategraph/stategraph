type t = Pgsql_pool.t

(** The TLS mode of the pools: TLS when the server offers it, without verification. *)
val tls_config : unit -> Otls.Tls_config.t

(** The pool of the orchestration database. Each connection sets
    [search_path = orchestration, public]: PostgreSQL skips a schema of the path that does not
    exist, so it supports the schema being either [public] or [orchestration].

    The pool closes a connection that cannot set the path, and the {!Pgsql_pool.with_conn} that
    asked for it returns [`Pgsql_pool_error].

    Compared to [create], this function returns the error instead of raising [Failure]. *)
val try_create : Terrat_config.t -> (t, [> Pgsql_io.err | Pgsql_pool.err ]) result Abb.Future.t

(* TODO Delete [create] after the one-database migration (#3225 and follow-ups). *)
val create : Terrat_config.t -> t Abb.Future.t

(** Pool for the database that holds the Infracost price book. It uses the pool settings of
    {!create}, except the [search_path], and connects with the settings of the given record.

    Its connections keep the default path of the server: the price book is a database of its own,
    which the move of the orchestration tables to the schema [orchestration] does not touch. *)
val create_pricing : Terrat_config.t -> Terrat_config.Infracost.price_book -> t Abb.Future.t

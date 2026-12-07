type t = Pgsql_pool.t

val create : Sgs_config.t -> t Abb.Future.t

(** [create_for_db ~db ~max_conns config] is a pool on the database [db] of the server of [config],
    with the credentials of [config]. It reports no metrics: the metrics of {!create} are those of
    the pool on DB_NAME. It sets no [idle_in_transaction_session_timeout]: a transaction of this
    pool can wait, idle, for a long statement on another connection. *)
val create_for_db : db:string -> max_conns:int -> Sgs_config.t -> t Abb.Future.t

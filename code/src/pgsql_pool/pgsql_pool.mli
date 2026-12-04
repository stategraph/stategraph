(** A bounded pool of PostgreSQL connections.

    Cross-task communication with the pool task uses the [Chan]-based request/reply pattern from RFD
    675 (via {!Abbs_service_local}), so callers and the pool's server task may live on different
    domains.

    {b Domain-safety of [~f]:} the [~f] callback you pass to {!with_conn} is invoked on the caller's
    chain (not the pool task's), so it runs wherever you invoked [with_conn]. The connection handle
    ([Pgsql_io.t]) passed to [f] should only be used from within that closure; do not stash it in
    shared mutable state that another task or domain might read. *)

exception Pgsql_pool_closed

module Metrics : sig
  type t = {
    num_conns : int;
    idle_conns : int;
    queue_time : float option;
  }
end

type err = [ `Pgsql_pool_error ]

(** The error of an [on_connect] hook: an error of the database, or [`Pgsql_pool_on_connect_err]
    when the hook refuses the connection for any other reason. *)
type on_connect_err =
  [ Pgsql_io.err
  | `Pgsql_pool_on_connect_err of string
  ]
[@@deriving show]

type t

(** Create a pool which will create [Pgsql] connections with the given configuration. No connections
    are made on creation.

    - [idle_check] specifies how long between uses of a connection to check if it is still
      connected. This is tested on the next use of the connection. The check translates to a ping
      being sent to the database to verify the connection is still alive. By default this check is 1
      year. A value of [0] checks it on every use. If the connection has been disconnected, the next
      connection is verified, and so on, until a connection is found.

    - [conn_timeout_check] specifies how long a connection can be idle for before timing out and
      being closed, shrinking the pool when it is not in active use. By default, this is 1 minute.

    - [max_uses] specifies the maximum number of times a connection can be used before it is
      recycled. After reaching this limit, the connection is destroyed on return and a new one will
      be created on demand. This guards against long-lived connection issues such as memory leaks in
      the PostgreSQL backend or stale prepared statements. By default, this is 10.

    - [on_connect] runs on each new connection, before the pool hands it out. When it returns an
      error, the pool logs the error and closes the connection, and the {!with_conn} that asked for
      it returns [`Pgsql_pool_error]. A step whose failure leaves the connection usable logs its
      error itself and returns [Ok ()]. By default, it does nothing. *)
val create :
  ?metrics:(Metrics.t -> unit Abb.Future.t) ->
  ?idle_check:Duration.t ->
  ?conn_timeout_check:Duration.t ->
  ?max_uses:int ->
  ?tls_config:[ `Require of Otls.Tls_config.t | `Prefer of Otls.Tls_config.t ] ->
  ?passwd:string ->
  ?port:int ->
  ?on_connect:(Pgsql_io.t -> (unit, on_connect_err) result Abb.Future.t) ->
  connect_timeout:float ->
  host:string ->
  user:string ->
  max_conns:int ->
  string ->
  t Abb.Future.t

(** Destroy the pool. Rejects all waiters, closes every idle connection immediately, and waits for
    in-use connections to be returned and closed. Blocks until draining completes or [timeout]
    elapses.

    If [timeout] elapses before all in-use connections are returned (a connection leak), a warning
    is logged, the underlying channel is closed, and the future resolves; any eventual [Return] of
    the leaked connection will find the channel closed and destroy the connection via [with_conn]'s
    finally handler.

    [timeout] defaults to 30 seconds. *)
val destroy : ?timeout:Duration.t -> t -> unit Abb.Future.t

(** Perform an operation with a connection. If there is no available idle connection and there are
    fewer than [max_conns] created, then create a new one and use it, otherwise wait until a
    connection is idle.

    This function expects that the pool will always be available and it throws an exception if it is
    not. This error means retrying the operion will consistently fail.

    However if the pool is available but there are issues with creating new connections to the
    database, it will return a [`Pgsql_pool_error] error. This error is temporarily and retrying the
    operation may succeed. *)
val with_conn :
  t -> f:(Pgsql_io.t -> ('a, ([> err ] as 'e)) result Abb.Future.t) -> ('a, 'e) result Abb.Future.t

val pp_err : Format.formatter -> err -> unit
val show_err : err -> string

module type IO = Openapic.IO

(** [Make (Io)] is the client that sends every request through the transport module [Io]. The
    transport value type is the wrapped module's own [Io.t], and [create] accepts a value of that
    type. *)
module Make (Io : IO) : sig
  (** How the transport's own request can fail. *)
  type err = Io.err

  val pp_err : Format.formatter -> err -> unit

  module Authorization : sig
    type t =
      [ `None
      | `Token of string
      | `Bearer of string
      ]
  end

  (** How a call can fail. [`Rate_limit_err] is produced by [call] itself: when the client's
      rate-limit instance computes a pre-request pause above the ceiling the instance itself holds,
      the request is refused with this error instead of slept. *)
  type call_err =
    [ `Conversion_err of string * string Openapi.Response.t
    | `Missing_response of string Openapi.Response.t
    | `Io_err of err
    | `Timeout
    | `Rate_limit_err
    ]
  [@@deriving show]

  module Log : sig
    type 'a t =
      [ `Req of 'a Openapi.Request.t | `Resp of 'a Openapi.Response.t | `Err of call_err ] -> unit
  end

  module Page : sig
    type 'a t = 'a Openapi.Request.t -> 'a Openapi.Response.t -> 'a Openapi.Request.t option

    (** [header name resp] is the value of the response header [name]. Header names are matched
        without case. *)
    val header : string -> 'a Openapi.Response.t -> string option

    val github : 'a t
    val gitlab : 'a t
  end

  (** How a rate-limit instance answers the client's pre-request question. [`Cont] lets the request
      go out: the instance has already taken any pause it wanted. [`Rate_limit_exceeded] means the
      pause the instance computed is above the ceiling the instance itself holds: the instance slept
      nothing, and [call] refuses the request with [`Rate_limit_err]. The type keeps its name under
      the convention's exemption for a helper type beside its only use. *)
  type decision =
    [ `Cont
    | `Rate_limit_exceeded
    ]

  (** What a client needs from a rate limiter: a cold-start state, a fold of the latest response
      into that state, and the pre-request pause. The implementor owns its policy, its ceiling, its
      logging, its observer, its clock and the pause itself. *)
  module type RATE_LIMIT = sig
    type t

    (** The cold-start state: no response has been seen, so the next request is not paced. *)
    val create : unit -> t

    (** [update t ~status ~headers] folds the latest response into [t]. [status] is the response
        status, for an instance that gates on it. An undeclared status still arrives with its
        headers, so both [Ok] and [`Missing_response] responses are worth reading. When several
        responses record concurrently, the last write wins. *)
    val update : t -> status:int -> headers:(string * string) list -> unit

    (** [decide t] answers the pre-request question: it reads the clock, applies the policy and the
        ceiling, reports the pause, takes it, and answers [`Cont]. A computed pause above the
        ceiling is [`Rate_limit_exceeded] with nothing slept. *)
    val decide : t -> decision Abb.Future.t
  end

  (** A rate-limit instance of any implementation together with the state it holds. A client holds
      one; a caller builds one and never unpacks it. A client may serve several calls at once, so
      the recorded state moves under those calls and each pause is best-effort. *)
  module Rate_limit_state : sig
    type t = Rate_limit : (module RATE_LIMIT with type t = 'a) * 'a -> t
  end

  type t

  (** [create ?user_agent ?call_timeout ?rate_limit ?io ~base_url auth] builds a client.
      [user_agent] names the client on the [user-agent] header and defaults to ["Openapic_abb"].
      [call_timeout] is the per-request timeout [call] enforces, if one is wanted. [rate_limit] is
      the instance the client asks before every request and feeds every response to; without one the
      client sends every request at once. A supplied [io] is forwarded unchanged. See
      [Openapic.Make.create] for the rule that [create] applies when [io] is omitted. *)
  val create :
    ?user_agent:string ->
    ?call_timeout:float ->
    ?rate_limit:Rate_limit_state.t ->
    ?io:Io.t ->
    base_url:Uri.t ->
    Authorization.t ->
    t

  (** The per-request timeout [call] enforces, if one was configured. Exposed so that a caller
      deciding how long to back off before retrying can refuse to wait longer than the call itself
      would have been allowed to run. *)
  val call_timeout : t -> float option

  module Tests : sig
    (** [authorization t] is the value of the [authorization] header that [call] attaches to
        requests that carry a credential, for example ["Bearer abc"] or ["token abc"]. The
        credential format is part of the contract with the server, so it stays readable. [""] when
        the request carries no [authorization] header. *)
    val authorization : t -> string

    (** [user_agent t] is the value of the [user-agent] header that [call] attaches to requests:
        ["Openapic_abb"] unless the caller named one at [create]. *)
    val user_agent : t -> string
  end

  (** A request URL that names its own origin goes out on the client's scheme, host and port. Every
      request uses the client's stored transport, so concurrent calls share one transport value. A
      timeout aborts the in-flight call. The client has no close or release operation, so the caller
      owns the lifetime of a supplied transport. Every outcome is logged: the request before it is
      dispatched, then the response or the error once one is determined. A response that determines
      before the timeout feeds the rate-limit instance even when the timeout wins the race. *)
  val call :
    ?log:'a Log.t ->
    t ->
    'a Openapi.Request.t ->
    ('a Openapi.Response.t, [> call_err ]) result Abb.Future.t

  (** Iterate all of the pages in a paginated response and combine them. They are returned in the
      order they were received. The caller bounds the page function: the walk ends only when the
      page function answers no next request. A failure restarts from page 1. *)
  val collect_all :
    page:([> `OK of 'a list ] as 'b) Page.t ->
    t ->
    'b Openapi.Request.t ->
    ('a list, [> call_err | `Error ]) result Abb.Future.t

  (** [fold ~page t ~init ~f req] folds [f] over every page of a paginated response. The caller
      bounds the page function: the walk ends only when the page function answers no next request. A
      failure restarts from page 1. *)
  val fold :
    page:'b Page.t ->
    t ->
    init:'a ->
    f:('a -> 'b Openapi.Response.t -> ('a, ([> call_err ] as 'e)) result Abb.Future.t) ->
    'b Openapi.Request.t ->
    ('a, 'e) result Abb.Future.t
end

(** The transport contract the client's [Curl_io] module implements: the value type [create]
    accepts, the future the client answers on, and the call the client issues through the value. *)
module Curl_io : IO with type err = Abb_curl.Make(Abb).request_err

(** The names at this level are the [Make (Curl_io)] application: the transport every unconfigured
    client uses. The transport value type is [Curl_io.t]. *)
include module type of Make (Curl_io)

module Authorization : sig
  type t =
    [ `None
    | `Token of string
    | `Bearer of string
    ]
end

(** How a call can fail. [`Rate_limit_err] is the odd one out: [call] below never returns it. It is
    declared here so that every error type already built on [call_err] admits it without change, and
    it is produced by the retry wrappers that sit on top of [call] -- a wrapper that refuses to
    sleep longer than [call_timeout] has to say so somehow. *)
type call_err =
  [ `Conversion_err of string * string Openapi.Response.t
  | `Missing_response of string Openapi.Response.t
  | `Io_err of Abb_curl.Make(Abb).request_err
  | `Timeout
  | `Rate_limit_err
  ]
[@@deriving show]

type 'a log =
  [ `Req of 'a Openapi.Request.t | `Resp of 'a Openapi.Response.t | `Err of call_err ] -> unit

module Page : sig
  type 'a t = 'a Openapi.Request.t -> 'a Openapi.Response.t -> 'a Openapi.Request.t option

  val github : 'a t
  val gitlab : 'a t
end

type t

val create : ?user_agent:string -> ?call_timeout:float -> base_url:Uri.t -> Authorization.t -> t

(** The per-request timeout [call] enforces, if one was configured. Exposed so that a caller
    deciding how long to back off before retrying can refuse to wait longer than the call itself
    would have been allowed to run. *)
val call_timeout : t -> float option

module Tests : sig
  (** [authorization t] is the value of the [authorization] header that [call] attaches to requests
      that carry a credential, for example ["Bearer abc"] or ["token abc"]. The credential format is
      part of the contract with the server, so it stays readable. [""] when the request carries no
      [authorization] header. *)
  val authorization : t -> string
end

val call :
  ?log:'a log ->
  t ->
  'a Openapi.Request.t ->
  ('a Openapi.Response.t, [> call_err ]) result Abb.Future.t

(** Iterate all of the pages in a paginated response and combine them. They are returned in the
    order they were received. *)
val collect_all :
  page:([> `OK of 'a list ] as 'b) Page.t ->
  t ->
  'b Openapi.Request.t ->
  ('a list, [> call_err | `Error ]) result Abb.Future.t

val fold :
  page:'b Page.t ->
  t ->
  init:'a ->
  f:('a -> 'b Openapi.Response.t -> ('a, ([> call_err ] as 'e)) result Abb.Future.t) ->
  'b Openapi.Request.t ->
  ('a, 'e) result Abb.Future.t

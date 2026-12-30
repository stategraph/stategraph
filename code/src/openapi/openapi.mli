type err = [ `Error of string ]

module Response : sig
  type 'a t [@@deriving show]

  val make : headers:(string * string) list -> request_uri:Uri.t -> status:int -> 'a -> 'a t
  val value : 'a t -> 'a
  val headers : 'a t -> (string * string) list
  val status : 'a t -> int
end

module Request : sig
  module Var : sig
    type _ v =
      | Array : 'a v -> 'a list v
      | Option : 'a v -> 'a option v
      | Int : int v
      | Int64 : int64 v
      | String : string v
      | Bool : bool v
      | Null : unit v
      | Enum : ('a -> Yojson.Safe.t) -> 'a v

    type t = Var : ('a * 'a v) -> t
  end

  type 'a t [@@deriving show]

  val make :
    ?body:Yojson.Safe.t ->
    headers:(string * Var.t) list ->
    url_params:(string * Var.t) list ->
    query_params:(string * Var.t) list ->
    url:string ->
    responses:(string * (string -> ('a, string) result)) list ->
    [ `Get | `Post | `Delete | `Patch | `Put ] ->
    'a t

  val with_base_url : Uri.t -> 'a t -> 'a t
  val with_url : Uri.t -> 'a t -> 'a t
  val url : 'a t -> Uri.t
  val add_headers : (string * string) list -> 'a t -> 'a t
end

module type IO = sig
  type 'a fut
  type t
  type err

  val ( >>= ) : 'a fut -> ('a -> 'b fut) -> 'b fut
  val return : 'a -> 'a fut

  (** A transport value. [create] makes one; [call] sends a request through the value it is handed,
      so a caller that wants to share or observe state across requests builds one transport and
      passes it to every call. [Make.call] never calls [create]: a caller that wants a default
      transport must call [create ()] itself. *)
  val create : unit -> t

  (** Perform an HTTP call through the given transport value, returning a response with body, if
      present. *)
  val call :
    ?body:string ->
    headers:(string * string) list ->
    meth:[ `Get | `Post | `Delete | `Patch | `Put ] ->
    t ->
    Uri.t ->
    (string Response.t, [> `Io_err of err ]) result fut
end

module Make (Io : IO) : sig
  (** [call io req] sends [req] through [io], which it passes to [Io.call], and returns the
      response. It uses the supplied [Io.t] for [Io.call] and never calls [Io.create]. *)
  val call :
    Io.t ->
    'a Request.t ->
    ( 'a Response.t,
      [> `Conversion_err of string * string Response.t
      | `Missing_response of string Response.t
      | `Io_err of Io.err
      ] )
    result
    Io.fut
end

val of_json_body :
  ('a -> 'b) -> (Yojson.Safe.t -> ('a, string) result) -> string -> ('b, string) result

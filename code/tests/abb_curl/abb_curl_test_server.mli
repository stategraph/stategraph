(** A scripted HTTP/1.1 loopback server for the [abb_curl] tests. It binds a loopback port chosen by
    the kernel and serves one request per connection. The script for each request comes from the
    handler the test supplies. *)

module Request : sig
  type t = {
    meth_ : string;
    path : string;
    headers : (string * string) list;  (** Header names are lowercase. *)
    body : string;
  }
end

(** A gate that starts closed. The server stops at the gate until [release] is called. *)
type gate

val gate : unit -> gate
val release : gate -> unit Abb_scheduler_luv.Future.t

type step =
  | Data of string  (** One chunked-transfer chunk. *)
  | Wait of gate  (** Block until the gate is released. *)

type body =
  | Empty
  | Fixed of string  (** A complete body with an added [Content-Length] header. *)
  | Truncated of int * string
      (** [Truncated (length, prefix)] declares [length] body bytes and sends only [prefix]. *)
  | Chunked of {
      steps : step list;
      trailers : (string * string) list;
    }
  | Trailer_cut of {
      steps : step list;
      trailers : (string * string) list;
    }
      (** Chunked framing like [Chunked]: the steps, the zero chunk and the trailer lines are
          written, but the final blank line is not. The connection close is the only end-of-transfer
          signal. *)
  | Hold_open of unit Abb_scheduler_luv.Future.Promise.t
      (** Send the response headers with chunked framing, then hold the connection open with no body
          data until the client closes it. The promise is resolved when the server observes the
          close. Each connection that scripts [Hold_open] carries its own promise. *)
  | Abort  (** Close the connection without a response. *)

module Response : sig
  type t = {
    status : string list;
        (** Status lines. Every status but the last is an informational block sent before the final
            response; the last status is the final response status line. *)
    headers : (string * string) list;
    body : body;
  }
end

type t

(** [create handler] binds a loopback listener on a kernel-selected port and starts serving. The
    handler is called for each request read from a connection. *)
val create : (Request.t -> Response.t) -> t Abb_scheduler_luv.Future.t

val uri : t -> string -> Uri.t

(** Stop accepting new connections and close every connection still being served. *)
val shutdown : t -> unit Abb_scheduler_luv.Future.t

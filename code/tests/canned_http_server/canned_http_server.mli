(** An HTTP/1.1 server on the loopback interface for the tests of HTTP clients. It hands out canned
    responses in order, one per connection, and keeps serving until the test is done, so that a test
    bug cannot hang the suite. *)

(** A raw response with [headers], the JSON [body] and the headers that describe the body.
    [status_line] is ["200 OK"] by default, and [body] is ["{}"]. *)
val response : ?status_line:string -> ?body:string -> (string * string) list -> string

(** [with_server responses f] runs [f] with the base URL of a server that answers with [responses].
    A connection past the last response is closed without an answer. [on_request] receives the
    target (path and query) and the body of each request, and [on_request_head] receives the raw
    head of each request (the request line and the headers, without the blank line and the body), on
    the thread of the server, before the answer is sent. *)
val with_server :
  ?on_request:(target:string -> body:string -> unit) ->
  ?on_request_head:(string -> unit) ->
  string list ->
  (Uri.t -> 'a Abb.Future.t) ->
  'a Abb.Future.t

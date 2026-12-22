(** Curl interface using the multi interface. This runs each [Connector] in its own domain with its
    own luv event loop. This is because libcurl expects that every operation requested in the
    [socket_function] callback is completed by the end of the callback. This is not possible in Abb
    because we do not have access to the scheduler in the callback. This is especially problematic
    because after the [POLL_REMOVE] request, libcurl might close the file descriptor before we
    remove it from the event loop. So, instead, we implement its own luv event loop that can
    interact directly with the poll handles in the [socket_function] callback. *)

module Method : sig
  type body = string

  type t =
    [ `GET
    | `PUT of body option
    | `POST of body option
    | `DELETE of body option
    | `PATCH of body option
    | `Custom of string * body option
    ]
end

module Status : sig
  type t =
    [ `Continue
    | `Switching_protocols
    | `Processing_webdav_rfc_2518
    | `Checkpoint
    | `Ok
    | `Created
    | `Accepted
    | `Non_authoritative_information_since_http_1_1
    | `No_content
    | `Reset_content
    | `Partial_content
    | `Multi_status_webdav_rfc_4918
    | `Already_reported_webdav_rfc_5842
    | `Im_used_rfc_3229
    | `Multiple_choices
    | `Moved_permanently
    | `Found
    | `See_other
    | `Not_modified
    | `Use_proxy_since_http_1_1
    | `Switch_proxy
    | `Temporary_redirect_since_http_1_1
    | `Permanent_redirect
    | `Bad_request
    | `Unauthorized
    | `Payment_required
    | `Forbidden
    | `Not_found
    | `Method_not_allowed
    | `Not_acceptable
    | `Proxy_authentication_required
    | `Request_timeout
    | `Conflict
    | `Gone
    | `Length_required
    | `Precondition_failed
    | `Request_entity_too_large
    | `Request_uri_too_long
    | `Unsupported_media_type
    | `Requested_range_not_satisfiable
    | `Expectation_failed
    | `Im_a_teapot_rfc_2324
    | `Enhance_your_calm
    | `Unprocessable_entity_webdav_rfc_4918
    | `Locked_webdav_rfc_4918
    | `Failed_dependency_webdav_rfc_4918
    | `Upgrade_required_rfc_2817
    | `Precondition_required
    | `Too_many_requests
    | `Request_header_fields_too_large
    | `No_response
    | `Retry_with
    | `Blocked_by_windows_parental_controls
    | `Wrong_exchange_server
    | `Client_closed_request
    | `Internal_server_error
    | `Not_implemented
    | `Bad_gateway
    | `Service_unavailable
    | `Gateway_timeout
    | `Http_version_not_supported
    | `Variant_also_negotiates_rfc_2295
    | `Insufficient_storage_webdav_rfc_4918
    | `Loop_detected_webdav_rfc_5842
    | `Bandwidth_limit_exceeded_apache_bw_limited_extension
    | `Not_extended_rfc_2774
    | `Network_authentication_required
    | `Network_read_timeout_error
    | `Network_connect_timeout_error
    | `Unknown of int
    ]

  val of_int : int -> t
  val to_int : t -> int
  val is_success : t -> bool
  val to_string : t -> string
end

module Headers : sig
  type t

  val empty : t
  val add : string -> string -> t -> t
  val add_if_not_present : string -> string -> t -> t
  val rem : string -> t -> t
  val get : string -> t -> string option
  val to_list : t -> (string * string) list
  val of_list : (string * string) list -> t
end

module Request_err : sig
  type t =
    [ `Closed_err
    | `Cancelled_err
    | `Curl_err of string
    | `Body_limit_err
    ]
  [@@deriving show]
end

module Response : sig
  type t

  (** The terminal state of a streamed response body. *)
  module Completion : sig
    type t = {
      result : [ `Completed | `Terminated of Request_err.t ];
          (** [`Completed] reports a normal transfer; [`Terminated] carries the error that ended it.
          *)
      trailers : Headers.t;  (** The header fields received after the body data. *)
    }
  end

  val status : t -> Status.t
  val headers : t -> Headers.t
end

module Options : sig
  type opt =
    | Follow_location
    | Http_version of [ `Http2 | `Http1_1 ]
    | Curlopts of Curl.curlOption list

  type t = opt list

  val default : t
  val with_opt : opt -> t -> t
  val without_opt : opt -> t -> t
end

module Make (Abb : Abb_intf.S with type Native.t = Unix.file_descr) : sig
  module Method = Method
  module Status = Status
  module Headers = Headers
  module Response = Response
  module Options = Options

  module Connector : sig
    type t

    val create : unit -> t Abb.Future.t
    val destroy : t -> unit Abb.Future.t
  end

  type request_err = Request_err.t [@@deriving show]

  (** The largest body the buffered verbs accumulate unless the caller passes a smaller or larger
      cap. *)
  val default_max_body_size : int

  (** [drain_body ?max_body_size body] accumulates the body channel into one string and returns it
      when the channel closes. A chunk that would push the accumulated size past [max_body_size]
      ends the drain with [Body_limit_err]: no partial body is returned, the channel closes, and no
      later chunk is read. A cap of zero allows only an empty body. *)
  val drain_body :
    ?max_body_size:int -> string Abb.Chan.t -> (string, [> request_err ]) result Abb.Future.t

  (** Streaming verbs. Each returns the initial [Response.t] built from the final initial header
      block, a completion future, and a body channel. Body chunks arrive on the channel in transfer
      order; the channel closes before the completion future resolves. An error before the initial
      headers is the outer [Error]; an error after them travels only through the completion future.

      Cancellation contract:

      - Aborting the call future before the initial headers cancels the request.
      - Aborting the completion future after the initial headers cancels the request without closing
        the body channel.
      - Closing the body channel requests cancellation when the next body send observes the close.
      - Closing the events channel requests cancellation only before the server closes that channel
        after the head.
      - Cancellation resolves the completion to [Terminated `Cancelled_err] unless a real upstream
        terminal result was already reported; that result is never replaced.
      - Dropping a future without aborting it does not cancel the request. *)
  val call' :
    ?connector:Connector.t ->
    ?options:Options.t ->
    ?headers:Headers.t ->
    Method.t ->
    Uri.t ->
    (Response.t * Response.Completion.t Abb.Future.t * string Abb.Chan.t, [> request_err ]) result
    Abb.Future.t

  val get' :
    ?connector:Connector.t ->
    ?options:Options.t ->
    ?headers:Headers.t ->
    Uri.t ->
    (Response.t * Response.Completion.t Abb.Future.t * string Abb.Chan.t, [> request_err ]) result
    Abb.Future.t

  val put' :
    ?connector:Connector.t ->
    ?options:Options.t ->
    ?headers:Headers.t ->
    ?body:string ->
    Uri.t ->
    (Response.t * Response.Completion.t Abb.Future.t * string Abb.Chan.t, [> request_err ]) result
    Abb.Future.t

  val post' :
    ?connector:Connector.t ->
    ?options:Options.t ->
    ?headers:Headers.t ->
    ?body:string ->
    Uri.t ->
    (Response.t * Response.Completion.t Abb.Future.t * string Abb.Chan.t, [> request_err ]) result
    Abb.Future.t

  val delete' :
    ?connector:Connector.t ->
    ?options:Options.t ->
    ?headers:Headers.t ->
    Uri.t ->
    (Response.t * Response.Completion.t Abb.Future.t * string Abb.Chan.t, [> request_err ]) result
    Abb.Future.t

  (** The buffered verbs drain the response body into one string and keep HTTP error statuses as
      [Ok]. The body never grows past [max_body_size]: a chunk that would overflow the cap returns
      [Body_limit_err] after the transfer ends, with no partial body. *)
  val call :
    ?connector:Connector.t ->
    ?options:Options.t ->
    ?headers:Headers.t ->
    ?max_body_size:int ->
    Method.t ->
    Uri.t ->
    (Response.t * string, [> request_err ]) result Abb.Future.t

  val get :
    ?connector:Connector.t ->
    ?options:Options.t ->
    ?headers:Headers.t ->
    ?max_body_size:int ->
    Uri.t ->
    (Response.t * string, [> request_err ]) result Abb.Future.t

  val put :
    ?connector:Connector.t ->
    ?options:Options.t ->
    ?headers:Headers.t ->
    ?max_body_size:int ->
    ?body:string ->
    Uri.t ->
    (Response.t * string, [> request_err ]) result Abb.Future.t

  val post :
    ?connector:Connector.t ->
    ?options:Options.t ->
    ?headers:Headers.t ->
    ?max_body_size:int ->
    ?body:string ->
    Uri.t ->
    (Response.t * string, [> request_err ]) result Abb.Future.t

  val delete :
    ?connector:Connector.t ->
    ?options:Options.t ->
    ?headers:Headers.t ->
    ?max_body_size:int ->
    Uri.t ->
    (Response.t * string, [> request_err ]) result Abb.Future.t
end

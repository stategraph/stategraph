let () = Curl.global_init Curl.CURLINIT_GLOBALALL
let src = Logs.Src.create "abb_curl"

module Logs = (val Logs.src_log src : Logs.LOG)
module Int_map = CCMap.Make (CCInt)

external unsafe_int_of_file_descr : Unix.file_descr -> int = "%identity"

module Method = struct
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

module Status = struct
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

  let of_int = function
    | 100 -> `Continue
    | 101 -> `Switching_protocols
    | 102 -> `Processing_webdav_rfc_2518
    | 103 -> `Checkpoint
    | 200 -> `Ok
    | 201 -> `Created
    | 202 -> `Accepted
    | 203 -> `Non_authoritative_information_since_http_1_1
    | 204 -> `No_content
    | 205 -> `Reset_content
    | 206 -> `Partial_content
    | 207 -> `Multi_status_webdav_rfc_4918
    | 208 -> `Already_reported_webdav_rfc_5842
    | 226 -> `Im_used_rfc_3229
    | 300 -> `Multiple_choices
    | 301 -> `Moved_permanently
    | 302 -> `Found
    | 303 -> `See_other
    | 304 -> `Not_modified
    | 305 -> `Use_proxy_since_http_1_1
    | 306 -> `Switch_proxy
    | 307 -> `Temporary_redirect_since_http_1_1
    | 308 -> `Permanent_redirect
    | 400 -> `Bad_request
    | 401 -> `Unauthorized
    | 402 -> `Payment_required
    | 403 -> `Forbidden
    | 404 -> `Not_found
    | 405 -> `Method_not_allowed
    | 406 -> `Not_acceptable
    | 407 -> `Proxy_authentication_required
    | 408 -> `Request_timeout
    | 409 -> `Conflict
    | 410 -> `Gone
    | 411 -> `Length_required
    | 412 -> `Precondition_failed
    | 413 -> `Request_entity_too_large
    | 414 -> `Request_uri_too_long
    | 415 -> `Unsupported_media_type
    | 416 -> `Requested_range_not_satisfiable
    | 417 -> `Expectation_failed
    | 418 -> `Im_a_teapot_rfc_2324
    | 420 -> `Enhance_your_calm
    | 422 -> `Unprocessable_entity_webdav_rfc_4918
    | 423 -> `Locked_webdav_rfc_4918
    | 424 -> `Failed_dependency_webdav_rfc_4918
    | 426 -> `Upgrade_required_rfc_2817
    | 428 -> `Precondition_required
    | 429 -> `Too_many_requests
    | 431 -> `Request_header_fields_too_large
    | 444 -> `No_response
    | 449 -> `Retry_with
    | 450 -> `Blocked_by_windows_parental_controls
    | 451 -> `Wrong_exchange_server
    | 499 -> `Client_closed_request
    | 500 -> `Internal_server_error
    | 501 -> `Not_implemented
    | 502 -> `Bad_gateway
    | 503 -> `Service_unavailable
    | 504 -> `Gateway_timeout
    | 505 -> `Http_version_not_supported
    | 506 -> `Variant_also_negotiates_rfc_2295
    | 507 -> `Insufficient_storage_webdav_rfc_4918
    | 508 -> `Loop_detected_webdav_rfc_5842
    | 509 -> `Bandwidth_limit_exceeded_apache_bw_limited_extension
    | 510 -> `Not_extended_rfc_2774
    | 511 -> `Network_authentication_required
    | 598 -> `Network_read_timeout_error
    | 599 -> `Network_connect_timeout_error
    | code -> `Unknown code

  let to_int = function
    | `Continue -> 100
    | `Switching_protocols -> 101
    | `Processing_webdav_rfc_2518 -> 102
    | `Checkpoint -> 103
    | `Ok -> 200
    | `Created -> 201
    | `Accepted -> 202
    | `Non_authoritative_information_since_http_1_1 -> 203
    | `No_content -> 204
    | `Reset_content -> 205
    | `Partial_content -> 206
    | `Multi_status_webdav_rfc_4918 -> 207
    | `Already_reported_webdav_rfc_5842 -> 208
    | `Im_used_rfc_3229 -> 226
    | `Multiple_choices -> 300
    | `Moved_permanently -> 301
    | `Found -> 302
    | `See_other -> 303
    | `Not_modified -> 304
    | `Use_proxy_since_http_1_1 -> 305
    | `Switch_proxy -> 306
    | `Temporary_redirect_since_http_1_1 -> 307
    | `Permanent_redirect -> 308
    | `Bad_request -> 400
    | `Unauthorized -> 401
    | `Payment_required -> 402
    | `Forbidden -> 403
    | `Not_found -> 404
    | `Method_not_allowed -> 405
    | `Not_acceptable -> 406
    | `Proxy_authentication_required -> 407
    | `Request_timeout -> 408
    | `Conflict -> 409
    | `Gone -> 410
    | `Length_required -> 411
    | `Precondition_failed -> 412
    | `Request_entity_too_large -> 413
    | `Request_uri_too_long -> 414
    | `Unsupported_media_type -> 415
    | `Requested_range_not_satisfiable -> 416
    | `Expectation_failed -> 417
    | `Im_a_teapot_rfc_2324 -> 418
    | `Enhance_your_calm -> 420
    | `Unprocessable_entity_webdav_rfc_4918 -> 422
    | `Locked_webdav_rfc_4918 -> 423
    | `Failed_dependency_webdav_rfc_4918 -> 424
    | `Upgrade_required_rfc_2817 -> 426
    | `Precondition_required -> 428
    | `Too_many_requests -> 429
    | `Request_header_fields_too_large -> 431
    | `No_response -> 444
    | `Retry_with -> 449
    | `Blocked_by_windows_parental_controls -> 450
    | `Wrong_exchange_server -> 451
    | `Client_closed_request -> 499
    | `Internal_server_error -> 500
    | `Not_implemented -> 501
    | `Bad_gateway -> 502
    | `Service_unavailable -> 503
    | `Gateway_timeout -> 504
    | `Http_version_not_supported -> 505
    | `Variant_also_negotiates_rfc_2295 -> 506
    | `Insufficient_storage_webdav_rfc_4918 -> 507
    | `Loop_detected_webdav_rfc_5842 -> 508
    | `Bandwidth_limit_exceeded_apache_bw_limited_extension -> 509
    | `Not_extended_rfc_2774 -> 510
    | `Network_authentication_required -> 511
    | `Network_read_timeout_error -> 598
    | `Network_connect_timeout_error -> 599
    | `Unknown code -> code

  let is_success t =
    let code = to_int t in
    200 <= code && code < 300

  let to_string = function
    | `Continue -> "Continue"
    | `Switching_protocols -> "Switching protocols"
    | `Processing_webdav_rfc_2518 -> "Processing webdav rfc 2518"
    | `Checkpoint -> "Checkpoint"
    | `Ok -> "Ok"
    | `Created -> "Created"
    | `Accepted -> "Accepted"
    | `Non_authoritative_information_since_http_1_1 ->
        "Non-authoritative information since_http/1.1"
    | `No_content -> "No content"
    | `Reset_content -> "Reset content"
    | `Partial_content -> "Partial content"
    | `Multi_status_webdav_rfc_4918 -> "Multi status webdav rfc 4918"
    | `Already_reported_webdav_rfc_5842 -> "Already reported webdav rfc 5842"
    | `Im_used_rfc_3229 -> "I'm used rfc 3229"
    | `Multiple_choices -> "Multiple choices"
    | `Moved_permanently -> "Moved permanently"
    | `Found -> "Found"
    | `See_other -> "See other"
    | `Not_modified -> "Not modified"
    | `Use_proxy_since_http_1_1 -> "Use proxy since http/1.1"
    | `Switch_proxy -> "Switch proxy"
    | `Temporary_redirect_since_http_1_1 -> "Temporary redirect since http/1.1"
    | `Permanent_redirect -> "Permanent redirect"
    | `Bad_request -> "Bad request"
    | `Unauthorized -> "Unauthorized"
    | `Payment_required -> "Payment required"
    | `Forbidden -> "Forbidden"
    | `Not_found -> "Not found"
    | `Method_not_allowed -> "Method not allowed"
    | `Not_acceptable -> "Not acceptable"
    | `Proxy_authentication_required -> "Proxy authentication required"
    | `Request_timeout -> "Request timeout"
    | `Conflict -> "Conflict"
    | `Gone -> "Gone"
    | `Length_required -> "Length required"
    | `Precondition_failed -> "Precondition failed"
    | `Request_entity_too_large -> "Request entity too large"
    | `Request_uri_too_long -> "Request uri too long"
    | `Unsupported_media_type -> "Unsupported media type"
    | `Requested_range_not_satisfiable -> "Requested range not satisfiable"
    | `Expectation_failed -> "Expectation failed"
    | `Im_a_teapot_rfc_2324 -> "I'm a teapot rfc 2324"
    | `Enhance_your_calm -> "Enhance your calm"
    | `Unprocessable_entity_webdav_rfc_4918 -> "Unprocessable entity webdav rfc 4918"
    | `Locked_webdav_rfc_4918 -> "Locked webdav rfc 4918"
    | `Failed_dependency_webdav_rfc_4918 -> "Failed dependency webdav rfc 4918"
    | `Upgrade_required_rfc_2817 -> "Upgrade required rfc 2817"
    | `Precondition_required -> "Precondition required"
    | `Too_many_requests -> "Too many requests"
    | `Request_header_fields_too_large -> "Request header fields too large"
    | `No_response -> "No response"
    | `Retry_with -> "Retry with"
    | `Blocked_by_windows_parental_controls -> "Blocked by windows parental controls"
    | `Wrong_exchange_server -> "Wrong exchange server"
    | `Client_closed_request -> "Client closed request"
    | `Internal_server_error -> "Internal server error"
    | `Not_implemented -> "Not implemented"
    | `Bad_gateway -> "Bad gateway"
    | `Service_unavailable -> "Service unavailable"
    | `Gateway_timeout -> "Gateway timeout"
    | `Http_version_not_supported -> "Http version not supported"
    | `Variant_also_negotiates_rfc_2295 -> "Variant also negotiates rfc 2295"
    | `Insufficient_storage_webdav_rfc_4918 -> "Insufficient storage webdav rfc 4918"
    | `Loop_detected_webdav_rfc_5842 -> "Loop detected webdav rfc 5842"
    | `Bandwidth_limit_exceeded_apache_bw_limited_extension ->
        "Bandwidth limit exceeded apache bw limited extension"
    | `Not_extended_rfc_2774 -> "Not extended rfc 2774"
    | `Network_authentication_required -> "Network authentication required"
    | `Network_read_timeout_error -> "Network read timeout error"
    | `Network_connect_timeout_error -> "Network connect timeout error"
    | `Unknown code -> CCInt.to_string code
end

module Headers = struct
  module M = Sln_map.String

  type t = string M.t

  let empty = M.empty
  let add k v t = M.add (CCString.lowercase_ascii k) v t
  let get k t = M.get (CCString.lowercase_ascii k) t

  let add_if_not_present k v t =
    match get k t with
    | Some _ -> t
    | None -> add k v t

  let rem k t = M.remove (CCString.lowercase_ascii k) t
  let to_list = M.to_list
  let of_list ls = M.of_list (CCList.map (fun (k, v) -> (CCString.lowercase_ascii k, v)) ls)
end

module Request_err = struct
  type t =
    [ `Closed_err
    | `Cancelled_err
    | `Curl_err of string
    | `Body_limit_err
    ]
  [@@deriving show]
end

module Response = struct
  type t = {
    status : Status.t;
    headers : Headers.t;
  }

  module Completion = struct
    type t = {
      result : [ `Completed | `Terminated of Request_err.t ];
      trailers : Headers.t;
    }
  end

  let status t = t.status
  let headers t = t.headers
end

module Options = struct
  type opt =
    | Follow_location
    | Http_version of [ `Http2 | `Http1_1 ]
    | Curlopts of Curl.curlOption list

  type t = opt list

  let default = [ Follow_location ]

  let with_opt opt t =
    opt
    :: CCList.remove
         ~eq:(fun v1 v2 ->
           match (v1, v2) with
           | Http_version _, Http_version _ -> true
           | v1, v2 -> v1 = v2)
         ~key:opt
         t

  let without_opt opt = CCList.filter (( <> ) opt)
end

module Id = struct
  module Gen = struct
    type t = int

    let make () = 0
    let next t = (CCInt.to_string t, t + 1)
  end

  type t = string
end

module Make (Abb : Abb_intf.S with type Native.t = Unix.file_descr) = struct
  module Service_local = Abb_service_local.Make (Abb)
  module Fc = Abb_fc.Make (Abb.Future)
  module Method = Method
  module Status = Status
  module Headers = Headers
  module Response = Response
  module Options = Options

  type request_err = Request_err.t [@@deriving show]

  module Stream_event = struct
    type t =
      | Headers of Response.t
      | Terminal of Response.Completion.t
  end

  module Stream = struct
    type t = {
      events : Stream_event.t Abb.Chan.t;
      body : string Abb.Chan.t;
      completion : Response.Completion.t Abb.Future.Promise.t;
    }
  end

  module Connector = struct
    module Id_map = Sln_map.String

    module Reply = struct
      type t =
        | Accepted
        | Cancelled
    end

    module Request = struct
      type t = {
        options : Options.t;
        headers : Headers.t;
        stream : Stream.t;
        meth_ : Method.t;
        uri : Uri.t;
        id : Id.t;
      }
    end

    module In_event = struct
      type t =
        | Request of Request.t
        | Cancel of Id.t
        | Shutdown
    end

    module Out_event = struct
      type t =
        | Body of (Id.t * string)
        | Headers of (Id.t * Response.t)
        | Done of (Id.t * Response.Completion.t)
        | Failed of (Id.t * request_err)
        | Loop_failed of request_err
    end

    (* Per-request HTTP parsing state for a streaming request. Owned by the curl loop domain:
       the header and body callbacks run there and only there. *)
    module Stream_state = struct
      type t = {
        follow_location : bool;
        mutable pending_status : Status.t;
        mutable pending_headers : Headers.t;
        mutable initial_sent : bool;
        mutable body_started : bool;
        mutable trailers : Headers.t;
      }
    end

    let is_informational status =
      let code = Status.to_int status in
      code >= 100 && code < 200

    let is_redirect status =
      let code = Status.to_int status in
      code >= 300 && code < 400

    (* Whether the pending header block is complete and is not an informational block. *)
    let pending_block_is_final state =
      let status = state.Stream_state.pending_status in
      Status.to_int status <> 0 && not (is_informational status)

    (* Whether curl will follow the pending redirect block and replace it with the next block. *)
    let pending_block_is_followable_redirect state =
      state.Stream_state.follow_location
      && is_redirect state.Stream_state.pending_status
      && CCOption.is_some (Headers.get "location" state.Stream_state.pending_headers)

    let trigger_bytes = Bytes.of_string "0"

    let trigger_eventfd eventfd =
      try ignore (UnixLabels.write eventfd ~buf:trigger_bytes ~pos:0 ~len:1)
      with Unix.Unix_error (Unix.EAGAIN, _, _) | Unix.Unix_error (Unix.EWOULDBLOCK, _, _) ->
        Logs.debug (fun m -> m "TRIGGER_EVENTFD_FULL : pipe already signaled, skipping")

    let consume_eventfd eventfd =
      let buf = Bytes.create 4 in
      try ignore (UnixLabels.read eventfd ~buf ~pos:0 ~len:(Bytes.length buf))
      with Unix.Unix_error (Unix.EAGAIN, _, _) | Unix.Unix_error (Unix.EWOULDBLOCK, _, _) -> ()

    module Loop = struct
      type t = {
        loop : Luv.Loop.t;
        timer : Luv.Timer.t;
        trigger_eventfd : Unix.file_descr;
        wait_eventfd : Unix.file_descr;
        in_event : In_event.t Queue.t;
        out_event : Out_event.t Queue.t;
        mutex : Mutex.t;
        mt : Curl.Multi.mt;
        curl_opts : Curl.curlOption list;
        (* Descriptors we could not arm a poll on, and the idle handle that
           drains them.  [socket_function] runs inside libcurl and must not call
           back into it, so the recovery is deferred to the next loop turn. *)
        fail_idle : Luv.Idle.t;
        mutable failed_fds : Unix.file_descr list;
        mutable polls : Luv.Poll.t Int_map.t;
        mutable requests : Request.t Id_map.t;
        mutable handles : Curl.t Id_map.t;
        mutable streams : Stream_state.t Id_map.t;
        mutable shutdown : bool;
        failed : bool Atomic.t;
      }

      let trigger_out_events t =
        Mutex.protect t.mutex (fun () ->
            if Queue.length t.out_event > 0 then trigger_eventfd t.trigger_eventfd)

      (* Report a loop-domain failure to the server exactly once: log it, queue one internal
         failure event under the existing mutex, and wake the server. An Atomic compare-and-set
         makes the notification idempotent, and no curl call is made from the server domain. *)
      let notify_loop_failure t exn =
        if Atomic.compare_and_set t.failed false true then (
          Logs.err (fun m ->
              m "LOOP_FAILED : %s %s" (Printexc.to_string exn) (Printexc.get_backtrace ()));
          let err = `Curl_err (Printf.sprintf "curl loop failed: %s" (Printexc.to_string exn)) in
          Mutex.protect t.mutex (fun () -> Queue.add (Out_event.Loop_failed err) t.out_event);
          trigger_out_events t)

      (* Run a luv callback with an exception boundary: an escaping exception would make luv's
         default handler exit the process. The failure is reported to the server and stops this
         loop. *)
      let protect_callback t f =
        try f ()
        with exn ->
          notify_loop_failure t exn;
          ignore (Luv.Loop.stop t.loop)

      (* Queue the pending header block as the initial response. The callers own their eligibility
         rules; this helper owns the test-and-set, the response construction and the queue
         operation, so [initial_sent] flips in one place. *)
      let queue_initial_head t id state =
        state.Stream_state.initial_sent <- true;
        Mutex.protect t.mutex (fun () ->
            Queue.add
              (Out_event.Headers
                 ( id,
                   {
                     Response.status = state.Stream_state.pending_status;
                     headers = state.Stream_state.pending_headers;
                   } ))
              t.out_event)

      (* Terminal event of a streaming request: deliver a complete pending header block that was
         never sent (a final response curl chose not to redirect), then queue Done when the
         initial headers were delivered, or Failed when the transfer died before them. *)
      let finish_stream t id state exit_code =
        if
          (not state.Stream_state.initial_sent)
          && exit_code = Curl.CURLE_OK
          && pending_block_is_final state
        then queue_initial_head t id state;
        let completion =
          if exit_code = Curl.CURLE_OK then
            { Response.Completion.result = `Completed; trailers = state.Stream_state.trailers }
          else
            {
              Response.Completion.result = `Terminated (`Curl_err (Curl.strerror exit_code));
              trailers = state.Stream_state.trailers;
            }
        in
        let terminal =
          if state.Stream_state.initial_sent then Out_event.Done (id, completion)
          else Out_event.Failed (id, `Curl_err (Curl.strerror exit_code))
        in
        Mutex.protect t.mutex (fun () -> Queue.add terminal t.out_event)

      let rec process_finished t =
        match Curl.Multi.remove_finished t.mt with
        | Some (handle, exit_code) -> (
            let id =
              match Curl.getinfo handle Curl.CURLINFO_PRIVATE with
              | Curl.CURLINFO_String id -> id
              | Curl.CURLINFO_Long _ -> assert false
              | Curl.CURLINFO_Double _ -> assert false
              | Curl.CURLINFO_StringList _ -> assert false
              | Curl.CURLINFO_StringListList _ -> assert false
              | Curl.CURLINFO_Socket _ -> assert false
              | Curl.CURLINFO_Version _ -> assert false
            in
            Curl.cleanup handle;
            match Id_map.get id t.streams with
            | Some state ->
                (* Terminal per-request state is removed before the terminal event is queued, so a
                   later cancel of a finished request is a no-op. *)
                t.requests <- Id_map.remove id t.requests;
                t.handles <- Id_map.remove id t.handles;
                t.streams <- Id_map.remove id t.streams;
                finish_stream t id state exit_code;
                process_finished t
            | None -> assert false)
        | None -> ()

      (* Drive curl so it observes that [fd] is unusable and completes the
         transfer with an error.  Only ever called from [Loop.run] -- the poll's
         own error callback, or [drain_failed_fds] -- never from inside one of
         libcurl's callbacks. *)
      let fail_socket t fd =
        ignore (Curl.Multi.action t.mt fd Curl.Multi.EV_IN);
        process_finished t;
        trigger_out_events t

      (* Runs from [Loop.run], not from inside libcurl, so driving curl here is
         legal.  Stops itself once the backlog is empty. *)
      let drain_failed_fds t =
        ignore (Luv.Idle.stop t.fail_idle);
        let fds = t.failed_fds in
        t.failed_fds <- [];
        CCList.iter (fail_socket t) fds

      let socket_function t fd poll =
        let fd_int = unsafe_int_of_file_descr fd in
        let ensure_poll events =
          let poll_handle =
            match Int_map.get fd_int t.polls with
            | Some p ->
                ignore (Luv.Poll.stop p);
                Some p
            | None -> (
                (* [uv_poll_init] is fallible: curl may have closed this
                   descriptor already, or it may be one epoll refuses.  Report it
                   as a failed transfer rather than raising -- luv's default
                   handler for an exception escaping a callback prints it and
                   calls [exit 2], so this would end the whole process. *)
                match Luv.Poll.init ~loop:t.loop fd_int with
                | Ok p ->
                    t.polls <- Int_map.add fd_int p t.polls;
                    Some p
                | Error err ->
                    Logs.err (fun m ->
                        m "SOCKET_FUNCTION : fd=%d : POLL_INIT : %s" fd_int (Luv.Error.strerror err));
                    None)
          in
          match poll_handle with
          | None ->
              (* Hand the descriptor to the idle handle rather than driving curl
                 from here.  Two reasons it cannot be done inline: this runs
                 inside [curl_multi_socket_action], so calling [action] /
                 [remove_handle] / [easy_cleanup] would re-enter libcurl from one
                 of its own callbacks, and curl re-registering the same socket
                 would recurse straight back into us.  Nor can the transfer
                 simply be left alone: curl reports timeout [-1] once it is only
                 waiting on socket readiness, which STOPS [t.timer], so with no
                 poll armed and no timer there is nothing left to complete the
                 request and the caller waits forever. *)
              t.failed_fds <- fd :: t.failed_fds;
              ignore
                (Luv.Idle.start t.fail_idle (fun () ->
                     protect_callback t (fun () -> drain_failed_fds t)))
          | Some poll_handle ->
              ignore
                (Luv.Poll.start poll_handle events (fun result ->
                     protect_callback t (fun () ->
                         match result with
                         | Ok events ->
                             let has_readable = CCList.mem `READABLE events in
                             let has_writable = CCList.mem `WRITABLE events in
                             if has_readable then
                               ignore (Curl.Multi.action t.mt fd Curl.Multi.EV_IN);
                             if has_writable then
                               ignore (Curl.Multi.action t.mt fd Curl.Multi.EV_OUT);
                             process_finished t;
                             trigger_out_events t
                         | Error _ -> fail_socket t fd)))
        in
        match poll with
        | Curl.Multi.POLL_NONE -> ()
        | Curl.Multi.POLL_IN ->
            Logs.debug (fun m -> m "SOCKET_FUNCTION : fd=%d : POLL_IN" fd_int);
            ensure_poll [ `READABLE ]
        | Curl.Multi.POLL_OUT ->
            Logs.debug (fun m -> m "SOCKET_FUNCTION : fd=%d : POLL_OUT" fd_int);
            ensure_poll [ `WRITABLE ]
        | Curl.Multi.POLL_INOUT ->
            Logs.debug (fun m -> m "SOCKET_FUNCTION : fd=%d : POLL_INOUT" fd_int);
            ensure_poll [ `READABLE; `WRITABLE ]
        | Curl.Multi.POLL_REMOVE -> (
            Logs.debug (fun m -> m "SOCKET_FUNCTION : fd=%d : POLL_REMOVE" fd_int);
            match Int_map.get fd_int t.polls with
            | Some p ->
                ignore (Luv.Poll.stop p);
                Luv.Handle.close p CCFun.id;
                t.polls <- Int_map.remove fd_int t.polls
            | None -> ())

      let maybe_set_body_writer handle = function
        | Some body ->
            let pos = ref 0 in
            let length = CCString.length body in
            Curl.set_postfieldsize handle length;
            Curl.set_readfunction handle (fun n ->
                if !pos < length then (
                  let len = length - !pos in
                  let pos' = !pos in
                  pos := !pos + CCInt.min n len;
                  CCString.sub body pos' (CCInt.min n len))
                else "");
            (* The body lives entirely in memory, so let curl rewind it whenever
               it needs to resend the request: following a redirect,
               re-establishing a connection that was dropped mid-send, replaying
               after a proxy or TLS-inspecting middlebox interrupts the stream,
               etc.  Without a seek function curl cannot rewind the read callback
               and fails these resends with CURLE_SEND_FAIL_REWIND ("Send failed
               since rewinding of the data stream failed"). *)
            Curl.set_seekfunction handle (fun offset cmd ->
                let target =
                  match cmd with
                  | Curl.SEEK_SET -> Int64.to_int offset
                  | Curl.SEEK_CUR -> !pos + Int64.to_int offset
                  | Curl.SEEK_END -> length + Int64.to_int offset
                in
                if target >= 0 && target <= length then (
                  pos := target;
                  Curl.SEEKFUNC_OK)
                else Curl.SEEKFUNC_FAIL)
        | None -> ()

      let setup_request handle meth_ headers uri =
        let debug_enabled = ref false in
        Logs.debug (fun m ->
            debug_enabled := true;
            m "Verbose enabled");
        Curl.set_verbose handle !debug_enabled;
        Curl.set_url handle (Uri.to_string uri);
        (match meth_ with
        | `GET -> ()
        | `PUT body ->
            Curl.set_put handle true;
            maybe_set_body_writer handle body
        | `POST body ->
            Curl.set_post handle true;
            (* Use set_postfields for POST - set_readfunction alone doesn't work without set_postfieldsize *)
            Curl.set_postfields handle (CCOption.get_or ~default:"" body)
        | `DELETE body ->
            Curl.set_customrequest handle "DELETE";
            maybe_set_body_writer handle body
        | `PATCH body ->
            (* CUSTOMREQUEST on its own only rewrites the method token: the
               request stays in GET send-mode, postfieldsize is ignored and the
               body never leaves.  POST send-mode makes curl read the callback,
               and CUSTOMREQUEST still names the verb. *)
            (match body with
            | Some _ -> Curl.set_post handle true
            | None -> ());
            Curl.set_customrequest handle "PATCH";
            maybe_set_body_writer handle body
        | `Custom (meth_, body) ->
            Curl.set_customrequest handle meth_;
            maybe_set_body_writer handle body);
        let response_body = Buffer.create 100 in
        Curl.set_writefunction handle (fun s ->
            Buffer.add_string response_body s;
            CCString.length s);
        Curl.set_httpheader
          handle
          (CCList.map (fun (k, v) -> k ^ ": " ^ v) (Headers.to_list headers))

      (* Status-line parsing: the code is the second space-separated token of
         [HTTP/<version> <code> ...]. *)
      let status_line_code line =
        match CCString.split_on_char ' ' line with
        | _version :: code :: _ -> CCInt.of_string (CCString.trim code)
        | _ -> None

      (* Streaming header and body callbacks. Header blocks before the body replace the pending
         initial response; the first complete non-informational, non-redirected block is queued
         as the initial Headers event, before any body event. Header lines after body data are
         trailers and never touch the initial response. *)
      let setup_stream_response t handle id state =
        let queue_event event = Mutex.protect t.mutex (fun () -> Queue.add event t.out_event) in
        let flush_initial state =
          if
            (not state.Stream_state.initial_sent)
            && pending_block_is_final state
            && not (pending_block_is_followable_redirect state)
          then queue_initial_head t id state
        in
        let add_header_line headers s =
          CCOption.map_or
            ~default:headers
            (fun (k, v) -> Headers.add (CCString.trim k) (CCString.trim v) headers)
            (CCString.Split.left ~by:":" s)
        in
        let handle_trailer_line s =
          state.Stream_state.trailers <- add_header_line state.Stream_state.trailers s
        in
        let handle_initial_line s =
          let line = CCString.trim s in
          if line = "" then (
            if pending_block_is_final state && not (pending_block_is_followable_redirect state) then
              flush_initial state)
          else if CCString.prefix ~pre:"HTTP/" line then
            match status_line_code line with
            | Some code ->
                state.Stream_state.pending_status <- Status.of_int code;
                state.Stream_state.pending_headers <- Headers.empty;
                state.Stream_state.body_started <- false
            | None -> ()
          else
            state.Stream_state.pending_headers <-
              add_header_line state.Stream_state.pending_headers line
        in
        Curl.set_headerfunction handle (fun s ->
            let line = CCString.trim s in
            if CCString.prefix ~pre:"HTTP/" line then handle_initial_line line
            else if state.Stream_state.body_started then handle_trailer_line s
            else handle_initial_line s;
            CCString.length s);
        Curl.set_writefunction handle (fun s ->
            (* A followed redirect without a Location header never gets another header block;
               the pending block is the final initial response. An ineligible block keeps
               [initial_sent] false, so its body is dropped and [body_started] stays false. *)
            flush_initial state;
            if state.Stream_state.initial_sent then (
              state.Stream_state.body_started <- true;
              queue_event (Out_event.Body (id, s)));
            CCString.length s)

      let process_request t ({ Request.options; headers; meth_; uri; id; _ } as request) =
        Logs.debug (fun m -> m "process_request : id=%s : uri=%a" id Uri.pp uri);
        let handle = Curl.init () in
        t.requests <- Id_map.add id request t.requests;
        t.handles <- Id_map.add id handle t.handles;
        CCList.iter (fun opt -> Curl.setopt handle opt) t.curl_opts;
        CCList.iter
          (function
            | Options.Follow_location -> Curl.set_followlocation handle true
            | Options.Http_version `Http1_1 -> Curl.set_httpversion handle Curl.HTTP_VERSION_1_1
            | Options.Http_version `Http2 -> Curl.set_httpversion handle Curl.HTTP_VERSION_2
            | Options.Curlopts opts -> CCList.iter (fun opt -> Curl.setopt handle opt) opts)
          options;
        (* Use our id to track this *)
        Curl.setopt handle (Curl.CURLOPT_PRIVATE id);
        setup_request handle meth_ headers uri;
        let state =
          {
            Stream_state.follow_location =
              CCList.exists
                (function
                  | Options.Follow_location -> true
                  | Options.Http_version _ | Options.Curlopts _ -> false)
                options;
            Stream_state.pending_status = Status.of_int 0;
            Stream_state.pending_headers = Headers.empty;
            Stream_state.initial_sent = false;
            Stream_state.body_started = false;
            Stream_state.trailers = Headers.empty;
          }
        in
        t.streams <- Id_map.add id state t.streams;
        setup_stream_response t handle id state;
        Curl.Multi.add t.mt handle

      let process_cancel t id =
        match Id_map.get id t.handles with
        | Some handle -> (
            Curl.Multi.remove t.mt handle;
            Curl.cleanup handle;
            t.requests <- Id_map.remove id t.requests;
            t.handles <- Id_map.remove id t.handles;
            match Id_map.get id t.streams with
            | Some state ->
                t.streams <- Id_map.remove id t.streams;
                Mutex.protect t.mutex (fun () ->
                    Queue.add
                      (Out_event.Done
                         ( id,
                           {
                             Response.Completion.result = `Terminated `Cancelled_err;
                             trailers = state.Stream_state.trailers;
                           } ))
                      t.out_event)
            | None -> ())
        | None -> ()

      let process_shutdown t =
        Id_map.iter (fun id _ -> process_cancel t id) t.handles;
        Curl.Multi.cleanup t.mt;
        t.shutdown <- true

      let rec process_in_events t =
        Logs.debug (fun m -> m "process_in_events");
        let event = Mutex.protect t.mutex (fun () -> Queue.take_opt t.in_event) in
        match event with
        | Some (In_event.Request request) ->
            process_request t request;
            process_in_events t
        | Some (In_event.Cancel id) ->
            (* A finish curl already reported keeps its real terminal result; the cancel produces
               the synthetic verdict only when the handle is still registered. *)
            process_finished t;
            process_cancel t id;
            process_in_events t
        | Some In_event.Shutdown -> process_shutdown t
        | None -> ()

      let curlopts_of_env () =
        CCList.filter_map
          (fun (env, f) -> CCOption.flat_map f (Sys.getenv_opt env))
          [
            ( "CURL_SSL_OPTS",
              function
              | "n" -> Some (Curl.CURLOPT_SSL_OPTIONS [ Curl.CURLSSLOPT_NATIVE_CA ])
              | _ -> None );
            ("SSL_CERT_DIR", fun path -> Some (Curl.CURLOPT_CAPATH path));
            ("SSL_CERT_FILE", fun path -> Some (Curl.CURLOPT_CAINFO path));
          ]

      (* Body of the curl loop domain.  Named rather than inlined in
         [Domain.spawn] so the [Luv.Poll.init] result can be matched without the
         match colliding with the caller's [try ... with]. *)
      let run_loop_domain' t =
        (* If we cannot watch the wake pipe there is no loop to run.  Say so
           plainly rather than raising out of a [get_ok] and relying on the
           caller's [try ... with] to turn a bare [Invalid_argument] into a log
           line that does not name the cause. *)
        match Luv.Poll.init ~loop:t.loop (unsafe_int_of_file_descr t.wait_eventfd) with
        | Error err -> Logs.err (fun m -> m "LOOP : WAIT_POLL_INIT : %s" (Luv.Error.strerror err))
        | Ok wait_poll ->
            ignore
              (Luv.Poll.start wait_poll [ `READABLE ] (fun _result ->
                   protect_callback t (fun () ->
                       consume_eventfd t.wait_eventfd;
                       process_in_events t;
                       if t.shutdown then (
                         ignore (Luv.Timer.stop t.timer);
                         Luv.Handle.close t.timer CCFun.id;
                         ignore (Luv.Idle.stop t.fail_idle);
                         Luv.Handle.close t.fail_idle CCFun.id;
                         t.failed_fds <- [];
                         ignore (Luv.Poll.stop wait_poll);
                         Luv.Handle.close wait_poll CCFun.id;
                         Int_map.iter
                           (fun _ p ->
                             ignore (Luv.Poll.stop p);
                             Luv.Handle.close p CCFun.id)
                           t.polls;
                         t.polls <- Int_map.empty)
                       else (
                         process_finished t;
                         trigger_out_events t))));
            ignore (Curl.Multi.action_timeout' t.mt);
            ignore (Luv.Loop.run ~loop:t.loop ());
            ignore (Luv.Loop.close t.loop)

      let run_loop_domain t =
        try
          run_loop_domain' t;
          (* A graceful shutdown sets [t.shutdown]; any other normal return is a failure. *)
          if not t.shutdown then
            notify_loop_failure t (Failure "the curl loop domain returned unexpectedly")
        with exn -> notify_loop_failure t exn

      let start () =
        let wait_loop_eventfd, trigger_server_eventfd = Unix.pipe ~cloexec:true () in
        let wait_server_eventfd, trigger_loop_eventfd = Unix.pipe ~cloexec:true () in
        UnixLabels.set_nonblock wait_loop_eventfd;
        UnixLabels.set_nonblock trigger_loop_eventfd;
        UnixLabels.set_nonblock wait_server_eventfd;
        UnixLabels.set_nonblock trigger_server_eventfd;
        let loop = Luv.Loop.init () |> CCResult.get_ok in
        let timer = Luv.Timer.init ~loop () |> CCResult.get_ok in
        let fail_idle = Luv.Idle.init ~loop () |> CCResult.get_ok in
        let t =
          {
            loop;
            timer;
            fail_idle;
            failed_fds = [];
            trigger_eventfd = trigger_loop_eventfd;
            wait_eventfd = wait_loop_eventfd;
            in_event = Queue.create ();
            out_event = Queue.create ();
            mutex = Mutex.create ();
            mt = Curl.Multi.create ();
            curl_opts = curlopts_of_env ();
            polls = Int_map.empty;
            requests = Id_map.empty;
            handles = Id_map.empty;
            streams = Id_map.empty;
            shutdown = false;
            failed = Atomic.make false;
          }
        in
        Curl.Multi.set_socket_function t.mt (socket_function t);
        Curl.Multi.set_timer_function t.mt (function
          | -1 ->
              Logs.debug (fun m -> m "TIMER : DISABLE");
              ignore (Luv.Timer.stop t.timer)
          | timeout_ms ->
              Logs.debug (fun m -> m "TIMER : SET : %d" timeout_ms);
              ignore (Luv.Timer.stop t.timer);
              ignore
                (Luv.Timer.start t.timer timeout_ms (fun () ->
                     protect_callback t (fun () ->
                         ignore (Curl.Multi.action_timeout' t.mt);
                         process_finished t;
                         trigger_out_events t))));
        ignore (Domain.spawn (fun () -> run_loop_domain t));
        (wait_server_eventfd, trigger_server_eventfd, t.mutex, t.in_event, t.out_event)
    end

    module Server = struct
      (* The only reply a request gets on the envelope is the streaming acceptance
         acknowledgement; the response itself travels on the request-owned stream channels. *)
      type response_envelope = (Request.t, Reply.t) Service_local.Request.t

      (* A pure two-list FIFO: the server loop keeps it immutable between messages. *)
      module Pending = struct
        type 'a t = {
          front : 'a list;
          rear : 'a list;
        }

        let empty = { front = []; rear = [] }
        let push x t = { t with rear = x :: t.rear }

        let pop t =
          match t.front with
          | x :: rest -> Some (x, { t with front = rest })
          | [] -> (
              match CCList.rev t.rear with
              | [] -> None
              | x :: rest -> Some (x, { front = rest; rear = [] }))
      end

      (* Per-request delivery state. One worker drains one event at a time and reports
         [Msg.Delivered]; the server loop then applies the result and starts the next item, so
         the order within a request is headers, body chunks, then the terminal event. *)
      module Delivery = struct
        type event =
          | Body of string
          | Headers of Response.t
          | Terminal of Response.Completion.t

        type result =
          | Body_sent of (unit, [ `Chan_closed ]) Stdlib.result
          | Headers_sent of (unit, [ `Chan_closed ]) Stdlib.result
          | Terminal_sent

        type t = {
          pending : event Pending.t;
          running : bool;
        }
      end

      module Msg = struct
        type t =
          | Request of response_envelope
          | Cancel of Id.t
          | Iterate
          | Delivered of Id.t * Delivery.result
      end

      (* [wait_eventfd] and [iterate_fut] are kept on the record to anchor the resources
         for their lifetime; the rest of the code reads through other fields. *)
      type t = {
        wait_eventfd : Unix.file_descr;
        trigger_eventfd : Unix.file_descr;
        mutex : Mutex.t;
        in_event : In_event.t Queue.t;
        out_event : Out_event.t Queue.t;
        iterate_fut : unit Abb.Future.t;
        streams : Stream.t Id_map.t;
        cancelled : unit Id_map.t;
        responses : response_envelope Id_map.t;
        loop_error : request_err option;
        deliveries : Delivery.t Id_map.t;
      }
      [@@warning "-69"]

      (* Send the acceptance acknowledgement on the envelope's reply chan. The caller may have
         aborted and closed the chan already; the failure is reported so the ack path can roll
         the request back. *)
      let send_reply (req : response_envelope) reply =
        let open Abb.Future.Infix_monad in
        Abb.Chan.send (Service_local.Request.reply_chan req) (`Det reply)
        >>| function
        | Ok () -> Ok ()
        | Error `Chan_closed -> Error `Chan_closed

      (* Drop every per-request registration: the stream entry, the cancel mark, the response
         envelope, and the delivery state. Every terminal path and the ack rollback prune through
         this helper. *)
      let prune_request t id =
        {
          t with
          streams = Id_map.remove id t.streams;
          cancelled = Id_map.remove id t.cancelled;
          responses = Id_map.remove id t.responses;
          deliveries = Id_map.remove id t.deliveries;
        }

      (* Deliver one event to one request's channels and report the result to the server loop.
         The terminal event closes the body channel, attempts the pre-head terminal send, closes
         the events channel, and resolves the private completion promise. *)
      let flush_delivery chan id stream event =
        let open Abb.Future.Infix_monad in
        let result =
          match event with
          | Delivery.Body string ->
              Abb.Chan.send stream.Stream.body string >>| fun sent -> Delivery.Body_sent sent
          | Delivery.Headers response -> (
              Abb.Chan.send stream.Stream.events (Stream_event.Headers response)
              >>| fun sent ->
              match sent with
              | Ok () ->
                  Abb.Chan.close stream.Stream.events;
                  Delivery.Headers_sent (Ok ())
              | Error `Chan_closed -> Delivery.Headers_sent (Error `Chan_closed))
          | Delivery.Terminal completion ->
              Abb.Chan.close stream.Stream.body;
              Abb.Chan.send stream.Stream.events (Stream_event.Terminal completion)
              >>= fun _send ->
              Abb.Chan.close stream.Stream.events;
              Abb.Future.Promise.set stream.Stream.completion completion
              >>| fun () -> Delivery.Terminal_sent
        in
        result >>= fun result -> Fc.ignore (Abb.Chan.send chan (Msg.Delivered (id, result)))

      (* Mark the request cancelled and mark it in the cancelled set, so late body and header
         events are dropped while its terminal event is still delivered. *)
      let cancel_stream t id =
        Mutex.protect t.mutex (fun () -> Queue.add (In_event.Cancel id) t.in_event);
        trigger_eventfd t.trigger_eventfd;
        Abb.Future.return { t with cancelled = Id_map.add id () t.cancelled }

      (* Start the next pending event for [id] unless a worker is already running. A cancelled
         request drops its body and header items but still gets its terminal event. *)
      let rec start_next_delivery chan t id =
        let open Abb.Future.Infix_monad in
        match Id_map.get id t.deliveries with
        | None -> Abb.Future.return t
        | Some d when d.Delivery.running -> Abb.Future.return t
        | Some d -> (
            match Pending.pop d.Delivery.pending with
            | None -> Abb.Future.return t
            | Some (event, pending) -> (
                let drop =
                  match event with
                  | Delivery.Body _ | Delivery.Headers _ -> Id_map.mem id t.cancelled
                  | Delivery.Terminal _ -> false
                in
                if drop then
                  let t =
                    { t with deliveries = Id_map.add id { d with Delivery.pending } t.deliveries }
                  in
                  start_next_delivery chan t id
                else
                  match Id_map.get id t.streams with
                  | None -> Abb.Future.return { t with deliveries = Id_map.remove id t.deliveries }
                  | Some stream ->
                      let t =
                        {
                          t with
                          deliveries =
                            Id_map.add id { Delivery.pending; running = true } t.deliveries;
                        }
                      in
                      Abb.Future.fork (flush_delivery chan id stream event) >>| fun _ -> t))

      (* Append one event to a request's FIFO and start its worker when none is active. *)
      let enqueue_delivery chan t id event =
        let deliveries =
          match Id_map.get id t.deliveries with
          | None ->
              Id_map.add
                id
                { Delivery.pending = Pending.push event Pending.empty; running = false }
                t.deliveries
          | Some d ->
              Id_map.add
                id
                { d with Delivery.pending = Pending.push event d.Delivery.pending }
                t.deliveries
        in
        start_next_delivery chan { t with deliveries } id

      (* Apply the result of one delivery: a closed channel cancels the request, a terminal
         delivery prunes it, and either success or cancel starts the next FIFO item. *)
      let handle_delivered chan t id result =
        let open Abb.Future.Infix_monad in
        match Id_map.get id t.deliveries with
        | None -> Abb.Future.return t
        | Some d -> (
            let t =
              { t with deliveries = Id_map.add id { d with Delivery.running = false } t.deliveries }
            in
            match result with
            | Delivery.Terminal_sent -> Abb.Future.return (prune_request t id)
            | Delivery.Body_sent (Error `Chan_closed) | Delivery.Headers_sent (Error `Chan_closed)
              -> cancel_stream t id >>= fun t -> start_next_delivery chan t id
            | Delivery.Body_sent (Ok ()) | Delivery.Headers_sent (Ok ()) ->
                start_next_delivery chan t id)

      let rec process_events chan t =
        let event = Mutex.protect t.mutex (fun () -> Queue.take_opt t.out_event) in
        let open Abb.Future.Infix_monad in
        match event with
        | Some (Out_event.Body (id, string)) -> (
            match Id_map.get id t.streams with
            | Some _ when not (Id_map.mem id t.cancelled) ->
                enqueue_delivery chan t id (Delivery.Body string) >>= fun t -> process_events chan t
            | Some _ | None -> process_events chan t)
        | Some (Out_event.Headers (id, response)) -> (
            match Id_map.get id t.streams with
            | Some _ when not (Id_map.mem id t.cancelled) ->
                enqueue_delivery chan t id (Delivery.Headers response)
                >>= fun t -> process_events chan t
            | Some _ | None -> process_events chan t)
        | Some (Out_event.Done (id, completion)) ->
            enqueue_delivery chan t id (Delivery.Terminal completion)
            >>= fun t -> process_events chan t
        | Some (Out_event.Failed (id, err)) ->
            enqueue_delivery
              chan
              t
              id
              (Delivery.Terminal
                 { Response.Completion.result = `Terminated err; trailers = Headers.empty })
            >>= fun t -> process_events chan t
        | Some (Out_event.Loop_failed err) ->
            (* The curl loop domain died. Record the first error and broadcast it as the terminal
               failure of every request still registered, through the delivery FIFO. *)
            let first, t =
              match t.loop_error with
              | Some _ -> (false, t)
              | None -> (true, { t with loop_error = Some err })
            in
            if not first then process_events chan t
            else
              let ids = Id_map.to_list t.streams |> CCList.map fst in
              CCList.fold_left
                (fun acc id ->
                  acc
                  >>= fun t ->
                  enqueue_delivery
                    chan
                    t
                    id
                    (Delivery.Terminal
                       { Response.Completion.result = `Terminated err; trailers = Headers.empty }))
                (Abb.Future.return t)
                ids
              >>= fun t -> process_events chan t
        | None -> Abb.Future.return t

      (* Register the request, queue it for the curl loop, then send the acceptance ack. On ack
         failure the caller never received the acceptance, so the request must not run: queue the
         cancel after the already-queued request, release the private channels, and drop the
         registration. *)
      let handle_request chan t req =
        let open Abb.Future.Infix_monad in
        let request = Service_local.Request.payload req in
        let id = request.Request.id in
        let stream = request.Request.stream in
        Logs.debug (fun m -> m "MSG : REQUEST : id=%s : uri=%a" id Uri.pp request.Request.uri);
        let t =
          {
            t with
            streams = Id_map.add id stream t.streams;
            responses = Id_map.add id req t.responses;
          }
        in
        let queue_failure_on_ack_failure () =
          (* The caller never received the acceptance, so the request must not run: queue the
             cancel after the already-queued request (when the loop is alive), release the
             private channels, and drop the registration. *)
          (match t.loop_error with
          | Some _ -> ()
          | None ->
              Mutex.protect t.mutex (fun () -> Queue.add (In_event.Cancel id) t.in_event);
              trigger_eventfd t.trigger_eventfd);
          Abb.Chan.close stream.Stream.body;
          Abb.Chan.close stream.Stream.events
        in
        (match t.loop_error with
        | Some err ->
            (* The loop is dead: do not queue the request. The accepted stream immediately fails
               through the existing terminal path. *)
            Mutex.protect t.mutex (fun () -> Queue.add (Out_event.Failed (id, err)) t.out_event)
        | None ->
            Mutex.protect t.mutex (fun () -> Queue.add (In_event.Request request) t.in_event);
            trigger_eventfd t.trigger_eventfd);
        (* The only reply a streaming request sends on the envelope: the acceptance
           acknowledgement. Stream events travel on the request-owned channels. *)
        send_reply req Reply.Accepted
        >>= function
        | Ok () ->
            if CCOption.is_some t.loop_error then process_events chan t else Abb.Future.return t
        | Error `Chan_closed ->
            queue_failure_on_ack_failure ();
            Abb.Future.return (prune_request t id)

      (* Mark the request cancelled and answer the envelope with [Cancelled]. A streaming request
         keeps its stream entry so the terminal event from the curl domain still reaches the
         completion future; late body and header events are dropped through the cancelled set. *)
      let handle_cancel t id =
        let open Abb.Future.Infix_monad in
        Logs.debug (fun m -> m "MSG : CANCEL : id=%s" id);
        match t.loop_error with
        | Some _ ->
            (* The loop is dead: a cancel must not write to it or replace the recorded error. *)
            Abb.Future.return t
        | None ->
            Mutex.protect t.mutex (fun () -> Queue.add (In_event.Cancel id) t.in_event);
            trigger_eventfd t.trigger_eventfd;
            CCOption.map_or
              ~default:Fc.unit
              (fun req -> Fc.ignore (send_reply req Reply.Cancelled))
              (Id_map.get id t.responses)
            >>= fun () ->
            let cancelled =
              CCOption.map_or
                ~default:t.cancelled
                (fun _ -> Id_map.add id () t.cancelled)
                (Id_map.get id t.streams)
            in
            Abb.Future.return { t with responses = Id_map.remove id t.responses; cancelled }

      let handle_msg chan t = function
        | Msg.Request req -> handle_request chan t req
        | Msg.Cancel id -> handle_cancel t id
        | Msg.Iterate -> process_events chan t
        | Msg.Delivered (id, result) -> handle_delivered chan t id result

      let rec loop t chan =
        let open Abb.Future.Infix_monad in
        Abb.Chan.recv chan
        >>= function
        | Ok msg -> handle_msg chan t msg >>= fun t -> loop t chan
        | Error `Chan_closed ->
            (* Service shutdown: do not write to a dead curl loop. *)
            (match t.loop_error with
            | Some _ -> ()
            | None ->
                Mutex.protect t.mutex (fun () -> Queue.add In_event.Shutdown t.in_event);
                trigger_eventfd t.trigger_eventfd);
            Abb.Future.return ()

      let rec iterate_loop eventfd buf chan =
        let open Abb.Future.Infix_monad in
        Logs.debug (fun m -> m "ITERATE_LOOP");
        Abb.File.read eventfd ~buf ~pos:0 ~len:(Bytes.length buf)
        >>= fun _ ->
        Abb.Chan.send chan Msg.Iterate
        >>= function
        | Ok () -> iterate_loop eventfd buf chan
        | Error `Chan_closed -> Abb.Future.return ()

      let start chan =
        let open Abb.Future.Infix_monad in
        let wait_eventfd, trigger_eventfd, mutex, in_event, out_event = Loop.start () in
        Abb.Future.fork
          (let buf = Bytes.create 4 in
           let eventfd = Abb.File.of_native wait_eventfd in
           iterate_loop eventfd buf chan)
        >>= fun iterate_fut ->
        let t =
          {
            wait_eventfd;
            trigger_eventfd;
            mutex;
            in_event;
            out_event;
            iterate_fut;
            streams = Id_map.empty;
            cancelled = Id_map.empty;
            responses = Id_map.empty;
            loop_error = None;
            deliveries = Id_map.empty;
          }
        in
        loop t chan
    end

    type t = {
      w : Server.Msg.t Service_local.t;
      mutable id_gen : Id.Gen.t;
    }

    let create () =
      let open Abb.Future.Infix_monad in
      Service_local.create Server.start
      >>= fun w ->
      Logs.debug (fun m -> m "STARTED");
      Abb.Future.return { w; id_gen = Id.Gen.make () }

    let destroy t =
      Abb.Chan.close t.w;
      Abb.Future.return ()

    let send_to_chan chan msg =
      let open Abb.Future.Infix_monad in
      Abb.Chan.send chan msg
      >>| function
      | Ok () -> Ok ()
      | Error `Chan_closed -> Error `Closed_err

    let cancel t id = send_to_chan t.w (Server.Msg.Cancel id)

    (* Run [fut] and cancel the request when it ends in an abort or an exception. A determined
       result never cancels. The wrapper promise owns the abort hook, because the combinators
       that run a callback on failure do not fire it for an abort. The dependency makes an abort
       of the wrapper spread to [fut]; the forked mirror copies [fut]'s outcome onto the wrapper. *)
    let cancel_on_failure t id fut =
      let open Abb.Future.Infix_monad in
      let p = Abb.Future.Promise.create ~abort:(fun () -> Fc.ignore (cancel t id)) () in
      let wrapped = Abb.Future.Promise.future p in
      Abb.Future.add_dep ~dep:fut wrapped;
      Abb.Future.fork
        (Abb.Future.await_bind
           (function
             | `Det v -> Abb.Future.Promise.set p v
             | `Exn (exn, bt) -> Abb.Future.Promise.set_exn p (exn, bt)
             | `Aborted -> Abb.Future.abort wrapped)
           fut)
      >>= fun _ -> wrapped

    (* Open a streaming request. The envelope reply is only the acceptance acknowledgement; the
       response itself arrives on the request-owned stream channels. *)
    let request_stream t options headers meth_ uri =
      let id, id_gen = Id.Gen.next t.id_gen in
      t.id_gen <- id_gen;
      let stream =
        {
          Stream.events = Abb.Chan.create ~capacity:2 ();
          Stream.body = Abb.Chan.create ~capacity:1 ();
          completion =
            (* Aborting the completion future cancels the request: the promise owns the abort
               hook, because a wrapper future's abort hook does not fire for a direct abort of
               the leaf the consumer holds. A normal resolution never runs the hook. *)
            Abb.Future.Promise.create ~abort:(fun () -> Fc.ignore (cancel t id)) ();
        }
      in
      let curl_req = { Request.options; headers; stream; meth_; uri; id } in
      let open Abb.Future.Infix_monad in
      let accepted = Service_local.call t.w (fun req -> Server.Msg.Request req) curl_req in
      cancel_on_failure t id accepted
      >>= function
      | Ok Reply.Accepted -> Fc.return_ok (id, stream)
      | Ok Reply.Cancelled | Error `Chan_closed ->
          (* No usable acceptance: cancel the request and release the private channels. The
             cancel is a no-op when the server never registered the request. *)
          Fc.ignore (cancel t id)
          >>= fun () ->
          Abb.Chan.close stream.Stream.events;
          Abb.Chan.close stream.Stream.body;
          Fc.return_err `Closed_err
  end

  let default_connector = Connector.create ()

  (* Rebuild a closed [request_err] as an open row so the primed verbs keep the [> request_err ]
     return type the buffered verbs have. *)
  let widen_err err : [> request_err ] =
    match err with
    | `Closed_err -> `Closed_err
    | `Cancelled_err -> `Cancelled_err
    | `Curl_err e -> `Curl_err e
    | `Body_limit_err -> `Body_limit_err

  (* Open a streaming request and await its initial headers. Returns the connector and request id
     alongside the streaming triple so the buffered call can cancel the request in its finally. *)
  let call'_with_id ?connector ?(options = Options.default) ?(headers = Headers.empty) meth_ uri =
    let open Abb.Future.Infix_monad in
    let connector =
      CCOption.map_or
        ~default:default_connector
        (fun connector -> Abb.Future.return connector)
        connector
    in
    connector
    >>= fun connector ->
    Connector.request_stream connector options headers meth_ uri
    >>= function
    | Error (#request_err as err) -> Fc.return_err err
    | Ok (id, stream) -> (
        Connector.cancel_on_failure connector id (Abb.Chan.recv stream.Stream.events)
        >>= function
        | Error `Chan_closed ->
            (* The events channel closed without a terminal: a rollback or a shutdown. Release
               the request and the private channels. *)
            Fc.ignore (Connector.cancel connector id)
            >>= fun () ->
            Abb.Chan.close stream.Stream.events;
            Abb.Chan.close stream.Stream.body;
            Fc.return_err `Closed_err
        | Ok (Stream_event.Headers response) ->
            let completion = Abb.Future.Promise.future stream.Stream.completion in
            Fc.return_ok (connector, id, response, completion, stream.Stream.body)
        | Ok (Stream_event.Terminal completion) -> (
            (* Cancelled or failed before any header block completed. *)
            Fc.ignore (Connector.cancel connector id)
            >>= fun () ->
            Abb.Chan.close stream.Stream.events;
            Abb.Chan.close stream.Stream.body;
            match completion.Response.Completion.result with
            | `Terminated err -> Fc.return_err (widen_err err)
            | `Completed -> Fc.return_err `Closed_err))

  let call' ?connector ?options ?headers meth_ uri =
    let open Fc.Infix_result_monad in
    call'_with_id ?connector ?options ?headers meth_ uri
    >>| fun (_, _, response, completion, body) -> (response, completion, body)

  let get' ?connector ?options ?headers uri = call' ?connector ?options ?headers `GET uri

  let put' ?connector ?options ?headers ?body uri =
    call' ?connector ?options ?headers (`PUT body) uri

  let post' ?connector ?options ?headers ?body uri =
    call' ?connector ?options ?headers (`POST body) uri

  let delete' ?connector ?options ?headers uri =
    call' ?connector ?options ?headers (`DELETE None) uri

  (* The largest body the buffered verbs accumulate by default. *)
  let default_max_body_size = 64 * 1024 * 1024

  (* Accumulate the body channel of a streamed response into one string. The channel close is the
     end of the body. A chunk that would push the buffer past [max_body_size] ends the drain with
     [Body_limit_err]: the buffer is dropped, the channel closes, and no later chunk is read. *)
  let drain_body ?(max_body_size = default_max_body_size) body =
    let open Abb.Future.Infix_monad in
    let buf = Buffer.create 16 in
    let rec loop () =
      Abb.Chan.recv body
      >>= function
      | Ok chunk ->
          if Buffer.length buf + String.length chunk > max_body_size then (
            Buffer.clear buf;
            Abb.Chan.close body;
            Fc.return_err `Body_limit_err)
          else (
            Buffer.add_string buf chunk;
            loop ())
      | Error `Chan_closed -> Fc.return_ok (Buffer.contents buf)
    in
    loop ()

  (* The buffered verbs drain the body channel of a streaming request and keep HTTP error statuses
     as [Ok]. The request id stays live for the [finally] cancel: an abort of the caller, including
     one before the first body chunk, cancels the curl handle at once. On success the cancel is a
     no-op because the terminal per-request state is removed before the terminal event resolves.
     The completion is awaited after the drain whatever it returned, so a body-cap overflow is
     reported as [Body_limit_err] even when the close-driven cancellation wins the verdict. *)
  let call
      ?connector
      ?(options = Options.default)
      ?(headers = Headers.empty)
      ?(max_body_size = default_max_body_size)
      meth_
      uri =
    let open Abb.Future.Infix_monad in
    Fc.protect_finally
      ~setup:(fun () -> call'_with_id ?connector ~options ~headers meth_ uri)
      (fun res ->
        let open Abb.Future.Infix_monad in
        Abb.Future.return res
        >>= function
        | Error err -> Fc.return_err err
        | Ok (_, _, response, completion, body) ->
            drain_body ~max_body_size body
            >>= fun drained -> completion >>| fun completion -> Ok (response, completion, drained))
      ~finally:(fun res ->
        Fc.ignore
          (let open Fc.Infix_result_monad in
           Abb.Future.return res
           >>= fun (connector, id, _, _, _) ->
           (* We don't know if we are really destroying a connector or not, so
              however we got to this [finally], then cancel the request.  If we
              are in the [finally] because the request ended successfully, then
              this is a noop. *)
           Connector.cancel connector id))
    >>= function
    | Error (#request_err as err) -> Fc.return_err err
    | Ok (_, _, Error (#request_err as err)) -> Fc.return_err err
    | Ok (response, { Response.Completion.result = `Completed; _ }, Ok body) ->
        Fc.return_ok (response, body)
    | Ok (_, { Response.Completion.result = `Terminated err; _ }, Ok _) ->
        Fc.return_err (widen_err err)
    | Ok (_, { Response.Completion.result = `Completed; _ }, Error _) ->
        Fc.return_err `Body_limit_err
    | Ok (_, { Response.Completion.result = `Terminated _; _ }, Error _) ->
        Fc.return_err `Body_limit_err

  let get ?connector ?options ?headers ?max_body_size uri =
    call ?connector ?options ?headers ?max_body_size `GET uri

  let put ?connector ?options ?headers ?max_body_size ?body uri =
    call ?connector ?options ?headers ?max_body_size (`PUT body) uri

  let post ?connector ?options ?headers ?max_body_size ?body uri =
    call ?connector ?options ?headers ?max_body_size (`POST body) uri

  let delete ?connector ?options ?headers ?max_body_size uri =
    call ?connector ?options ?headers ?max_body_size (`DELETE None) uri
end

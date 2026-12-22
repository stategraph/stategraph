module Abb = Abb_scheduler_luv
module Oth_abb = Oth_abb.Make (Abb)
module Http = Abb_curl.Make (Abb)
module Server = Abb_curl_test_server
module Fc = Abb_fc.Make (Abb.Future)
module Assert = Oth_abb.Assert
module Response = Server.Response

let with_timeout fut = Fc.timeout ~timeout:(Abb.Sys.sleep 5.0) fut

let await ?(what = "future") fut =
  let open Abb.Future.Infix_monad in
  with_timeout fut
  >>| function
  | `Ok v -> v
  | `Timeout -> Assert.false_ (Printf.sprintf "timed out waiting for %s" what)

let recv_body body =
  let open Abb.Future.Infix_monad in
  await ~what:"body chunk" (Abb.Chan.recv body)
  >>| function
  | Ok chunk -> Some chunk
  | Error `Chan_closed -> None

(* The buffered drain with the test timeout and a plain-string shape for the happy-path tests. *)
let drain_body ?max_body_size body =
  let open Abb.Future.Infix_monad in
  await ~what:"body drain" (Http.drain_body ?max_body_size body)
  >>| function
  | Ok body_str -> body_str
  | Error err ->
      Assert.false_ (Printf.sprintf "the body drain failed: %s" (Abb_curl.Request_err.show err))

let expect_buffered res = Assert.ok_show ~show:Abb_curl.Request_err.show res
let expect_stream res = Assert.ok_show ~show:Abb_curl.Request_err.show res

let assert_status expected response =
  Assert.Eq.int ~expected ~actual:(Http.Status.to_int (Http.Response.status response))

let header response name = Http.Headers.get name (Http.Response.headers response)

(* The shared curl-error assertion: an expected curl error carries a non-empty message, and an
   unexpected variant prints its full value. *)
let assert_curl_err err =
  match err with
  | `Curl_err message -> Assert.String.non_empty ~fail_msg:"the curl error message is empty" message
  | other ->
      Assert.false_
        (Printf.sprintf "expected a curl error, got %s" (Abb_curl.Request_err.show other))

let assert_curl_error res =
  match res with
  | Error err -> assert_curl_err err
  | Ok _ -> Assert.false_ "expected a curl error"

let assert_completed completion =
  match completion.Http.Response.Completion.result with
  | `Completed -> ()
  | `Terminated err ->
      Assert.false_
        (Printf.sprintf "expected Completed, got Terminated %s" (Abb_curl.Request_err.show err))

let assert_terminated_curl_err completion =
  match completion.Http.Response.Completion.result with
  | `Completed -> Assert.false_ "expected a curl termination, got Completed"
  | `Terminated err -> assert_curl_err err

let assert_no_trailers completion =
  Assert.List.empty (Http.Headers.to_list completion.Http.Response.Completion.trailers)

(* The server blocks at [gate] before it writes any body byte, so receiving the response triple
   while the gate is closed proves that the initial headers arrive before the body. *)
(* One dedicated connector per loop-failure test, so the shared default connector always stays
   healthy. *)
let with_connector f =
  let open Abb.Future.Infix_monad in
  await ~what:"connector" (Http.Connector.create ())
  >>= fun connector ->
  Fc.with_finally (fun () -> f connector) ~finally:(fun () -> Http.Connector.destroy connector)

let gated_headers_before_body =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming headers arrive before the body"
    ~desc:
      "The initial status and headers arrive while the server is blocked before the first body \
       chunk. Chunks arrive in order, the body channel closes, and completion resolves with the \
       trailer."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let gate = Server.gate () in
      Server.create (fun _ ->
          {
            Response.status = [ "200 OK" ];
            headers = [ ("x-test", "yes") ];
            body =
              Server.Chunked
                {
                  steps = [ Server.Wait gate; Server.Data "hello"; Server.Data "world" ];
                  trailers = [ ("x-trailer", "done") ];
                };
          })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/gated")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 200 response;
          Assert.Eq.string_option ~expected:(Some "yes") ~actual:(header response "x-test");
          Assert.Eq.string_option ~expected:None ~actual:(header response "x-trailer");
          Server.release gate
          >>= fun () ->
          recv_body body
          >>= fun c1 ->
          Assert.Eq.string_option ~expected:(Some "hello") ~actual:c1;
          recv_body body
          >>= fun c2 ->
          Assert.Eq.string_option ~expected:(Some "world") ~actual:c2;
          recv_body body
          >>= fun c3 ->
          Assert.Eq.string_option ~expected:None ~actual:c3;
          await ~what:"completion" completion
          >>| fun completion ->
          assert_completed completion;
          Assert.Eq.string_option
            ~expected:(Some "done")
            ~actual:(Http.Headers.get "x-trailer" completion.Http.Response.Completion.trailers))
        ~finally:(fun () -> Server.shutdown server))

let verbs_forward_method_and_body =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming verbs forward method and body"
    ~desc:"Each primed verb reaches the server with its method and body."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let requests = ref [] in
      Server.create (fun req ->
          requests := req :: !requests;
          {
            Response.status = [ "200 OK" ];
            headers = [ ("x-reply", req.Server.Request.meth_) ];
            body = Server.Fixed "ok";
          })
      >>= fun server ->
      let run_verb name expected_meth fut =
        fut
        >>= fun res ->
        let response, completion, body = expect_stream res in
        assert_status 200 response;
        Assert.Eq.string_option ~expected:(Some expected_meth) ~actual:(header response "x-reply");
        drain_body body
        >>= fun body_str ->
        Assert.Eq.string ~expected:"ok" ~actual:body_str;
        await ~what:(name ^ " completion") completion
        >>| fun completion ->
        assert_completed completion;
        assert_no_trailers completion
      in
      Fc.with_finally
        (fun () ->
          run_verb "call'" "PUT" (Http.call' (`PUT (Some "call-body")) (Server.uri server "/call"))
          >>= fun () ->
          run_verb "get'" "GET" (Http.get' (Server.uri server "/get"))
          >>= fun () ->
          run_verb "put'" "PUT" (Http.put' ~body:"put-body" (Server.uri server "/put"))
          >>= fun () ->
          run_verb "post'" "POST" (Http.post' ~body:"post-body" (Server.uri server "/post"))
          >>= fun () ->
          run_verb "delete'" "DELETE" (Http.delete' (Server.uri server "/delete"))
          >>| fun () ->
          let seen = CCList.rev !requests in
          Assert.List.length ~expected:5 seen;
          let expected =
            [
              ("PUT", "/call", "call-body");
              ("GET", "/get", "");
              ("PUT", "/put", "put-body");
              ("POST", "/post", "post-body");
              ("DELETE", "/delete", "");
            ]
          in
          CCList.iter2
            (fun (meth_, path, body) req ->
              Assert.Eq.string ~expected:meth_ ~actual:req.Server.Request.meth_;
              Assert.Eq.string ~expected:path ~actual:req.Server.Request.path;
              Assert.Eq.string ~expected:body ~actual:req.Server.Request.body)
            expected
            seen)
        ~finally:(fun () -> Server.shutdown server))

let no_body_response =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming no-body response"
    ~desc:
      "A response with no body returns its real status and headers, closes the body channel, and \
       completes with empty trailers."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ ->
          {
            Response.status = [ "204 No Content" ];
            headers = [ ("x-final", "yes") ];
            body = Server.Empty;
          })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/nobody")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 204 response;
          Assert.Eq.string_option ~expected:(Some "yes") ~actual:(header response "x-final");
          recv_body body
          >>= fun chunk ->
          Assert.Eq.string_option ~expected:None ~actual:chunk;
          await ~what:"completion" completion
          >>| fun completion ->
          assert_completed completion;
          assert_no_trailers completion)
        ~finally:(fun () -> Server.shutdown server))

let truncated_body_terminates =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming truncated body terminates"
    ~desc:
      "A body shorter than its content-length closes the body channel and resolves completion with \
       a curl error."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ ->
          { Response.status = [ "200 OK" ]; headers = []; body = Server.Truncated (10, "abcd") })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/truncated")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 200 response;
          drain_body body
          >>= fun body_str ->
          Assert.Eq.string ~expected:"abcd" ~actual:body_str;
          await ~what:"completion" completion
          >>| fun completion ->
          assert_terminated_curl_err completion;
          assert_no_trailers completion)
        ~finally:(fun () -> Server.shutdown server))

let failure_before_headers =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming failure before headers"
    ~desc:"A connection that fails before any header block returns the outer error result."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ -> { Response.status = [ "200 OK" ]; headers = []; body = Server.Abort })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/aborted")
          >>| fun res ->
          match res with
          | Ok _ -> Assert.false_ "expected an outer error for an aborted connection"
          | Error (`Curl_err _) -> ()
          | Error `Closed_err -> Assert.false_ "expected a curl error, got Closed"
          | Error `Cancelled_err -> Assert.false_ "expected a curl error, got Cancelled"
          | Error `Body_limit_err -> Assert.false_ "expected a curl error, got Body_limit_err")
        ~finally:(fun () -> Server.shutdown server))

let informational_block_not_leaked =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming informational block does not leak"
    ~desc:"An informational header block does not leak into the final initial response."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ ->
          {
            Response.status = [ "100 Continue"; "200 OK" ];
            headers = [ ("x-final", "yes") ];
            body = Server.Fixed "body";
          })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/informational")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 200 response;
          Assert.Eq.string_option ~expected:(Some "yes") ~actual:(header response "x-final");
          drain_body body
          >>= fun body_str ->
          Assert.Eq.string ~expected:"body" ~actual:body_str;
          await ~what:"completion" completion >>| fun completion -> assert_completed completion)
        ~finally:(fun () -> Server.shutdown server))

let followed_redirect_not_leaked =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming followed redirect does not leak"
    ~desc:"A followed redirect header block does not leak into the final initial response."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let requested = ref [] in
      Server.create (fun req ->
          let path = req.Server.Request.path in
          requested := path :: !requested;
          match path with
          | "/start" ->
              {
                Response.status = [ "302 Found" ];
                headers = [ ("location", "/final"); ("x-start", "only") ];
                body = Server.Empty;
              }
          | "/final" ->
              {
                Response.status = [ "200 OK" ];
                headers = [ ("x-final", "yes") ];
                body = Server.Fixed "final-body";
              }
          | _ -> Assert.false_ ("unexpected path " ^ path))
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/start")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 200 response;
          Assert.Eq.string_option ~expected:(Some "yes") ~actual:(header response "x-final");
          Assert.Eq.string_option ~expected:None ~actual:(header response "x-start");
          Assert.Eq.string_option ~expected:None ~actual:(header response "location");
          drain_body body
          >>= fun body_str ->
          Assert.Eq.string ~expected:"final-body" ~actual:body_str;
          await ~what:"completion" completion
          >>| fun completion ->
          assert_completed completion;
          Assert.String_list.eq ~expected:[ "/start"; "/final" ] ~actual:(CCList.rev !requested))
        ~finally:(fun () -> Server.shutdown server))

let followed_redirect_with_interim_body_not_leaked =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming followed redirect with interim body does not leak"
    ~desc:
      "A followed redirect's interim head and body do not leak into the final initial response: \
       the client sees only the final head, the final body, and one completion."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let requested = ref [] in
      Server.create (fun req ->
          let path = req.Server.Request.path in
          requested := path :: !requested;
          match path with
          | "/start" ->
              {
                Response.status = [ "302 Found" ];
                headers = [ ("location", "/final"); ("x-start", "only") ];
                body = Server.Fixed "redirect-body";
              }
          | "/final" ->
              {
                Response.status = [ "200 OK" ];
                headers = [ ("x-final", "yes") ];
                body = Server.Fixed "final-body";
              }
          | _ -> Assert.false_ ("unexpected path " ^ path))
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/start")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 200 response;
          Assert.Eq.string_option ~expected:(Some "yes") ~actual:(header response "x-final");
          Assert.Eq.string_option ~expected:None ~actual:(header response "x-start");
          Assert.Eq.string_option ~expected:None ~actual:(header response "location");
          drain_body body
          >>= fun body_str ->
          Assert.Eq.string ~expected:"final-body" ~actual:body_str;
          await ~what:"completion" completion
          >>| fun completion ->
          assert_completed completion;
          Assert.String_list.eq ~expected:[ "/start"; "/final" ] ~actual:(CCList.rev !requested))
        ~finally:(fun () -> Server.shutdown server))

let consumer_close_cancels =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming consumer close cancels"
    ~desc:
      "Closing the body channel after an early chunk stops the transfer and resolves completion \
       with Cancelled."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let gate = Server.gate () in
      let hold = Server.gate () in
      Server.create (fun _ ->
          {
            Response.status = [ "200 OK" ];
            headers = [];
            body =
              Server.Chunked
                {
                  steps =
                    [
                      Server.Data "first";
                      Server.Wait gate;
                      Server.Data "second";
                      Server.Wait hold;
                      Server.Data "third";
                    ];
                  trailers = [];
                };
          })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/cancel")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 200 response;
          recv_body body
          >>= fun c1 ->
          Assert.Eq.string_option ~expected:(Some "first") ~actual:c1;
          Abb.Chan.close body;
          Server.release gate
          >>= fun () ->
          await ~what:"completion" completion
          >>= fun completion ->
          (match completion.Http.Response.Completion.result with
          | `Terminated `Cancelled_err -> ()
          | `Terminated (`Curl_err _) -> Assert.false_ "expected Cancelled, got a curl error"
          | `Terminated `Closed_err -> Assert.false_ "expected Cancelled, got Closed"
          | `Terminated `Body_limit_err -> Assert.false_ "expected Cancelled, got Body_limit_err"
          | `Completed -> Assert.false_ "expected Cancelled, got Completed");
          Server.release hold)
        ~finally:(fun () -> Server.shutdown server))

(* The server writes two body chunks before the test reads either: a slow consumer must not
   stall another request's delivery on the same connector. *)
let slow_consumer_does_not_stall_other_requests =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming slow consumer does not stall other requests"
    ~desc:
      "With request A's body unread and its channel full, request B on the same connector still \
       gets its head, body, and completion within the timeout. A's chunks then arrive in order, \
       the body channel closes, and A completes."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let gate = Server.gate () in
      let hold = Server.gate () in
      Server.create (fun req ->
          match req.Server.Request.path with
          | "/a" ->
              {
                Response.status = [ "200 OK" ];
                headers = [];
                body =
                  Server.Chunked
                    {
                      steps =
                        [
                          Server.Data "a1";
                          Server.Data "a2";
                          Server.Wait gate;
                          Server.Data "a3";
                          Server.Wait hold;
                        ];
                      trailers = [];
                    };
              }
          | _ -> { Response.status = [ "200 OK" ]; headers = []; body = Server.Fixed "b-body" })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          with_connector (fun connector ->
              Http.call' ~connector `GET (Server.uri server "/a")
              >>= fun res ->
              let response, completion_a, body_a = expect_stream res in
              assert_status 200 response;
              (* Let the two body chunks reach the connector before B starts, so A's channel is
                 full and its worker is parked when B arrives. *)
              Abb.Sys.sleep 0.1
              >>= fun () ->
              Http.get ~connector (Server.uri server "/b")
              >>= fun res ->
              let response_b, body_b = expect_buffered res in
              assert_status 200 response_b;
              Assert.Eq.string ~expected:"b-body" ~actual:body_b;
              (* Now read A's chunks in transfer order. *)
              recv_body body_a
              >>= fun c1 ->
              Assert.Eq.string_option ~expected:(Some "a1") ~actual:c1;
              Server.release gate
              >>= fun () ->
              recv_body body_a
              >>= fun c2 ->
              Assert.Eq.string_option ~expected:(Some "a2") ~actual:c2;
              recv_body body_a
              >>= fun c3 ->
              Assert.Eq.string_option ~expected:(Some "a3") ~actual:c3;
              Server.release hold
              >>= fun () ->
              recv_body body_a
              >>= fun c4 ->
              Assert.Eq.string_option ~expected:None ~actual:c4;
              await ~what:"A completion" completion_a
              >>| fun completion_a -> assert_completed completion_a))
        ~finally:(fun () ->
          Server.release gate >>= fun () -> Server.release hold >>= fun () -> Server.shutdown server))

let abort_during_acceptance_rolls_back =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming abort during acceptance rolls back"
    ~desc:
      "Aborting the call while it waits for the initial headers cancels the request: the server \
       observes the peer close, and a following request on the same connector completes."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let closed = Abb.Future.Promise.create () in
      let served = ref 0 in
      Server.create (fun req ->
          match req.Server.Request.path with
          | "/after" -> { Response.status = [ "200 OK" ]; headers = []; body = Server.Fixed "ok" }
          | _ ->
              incr served;
              { Response.status = [ "200 OK" ]; headers = []; body = Server.Hold_open closed })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Abb.Future.fork (Http.call' `GET (Server.uri server "/hold"))
          >>= fun call_fut ->
          (* Wait until the server has read the request, so the transfer is in flight and the
             connection is established; aborting earlier can cancel curl before it ever
             connected, and then no close is observable. *)
          let rec wait_served () =
            if !served > 0 then Abb.Future.return () else Abb.Sys.sleep 0.001 >>= wait_served
          in
          wait_served ()
          >>= fun () ->
          Abb.Future.abort call_fut
          >>= fun () ->
          (* If the initial headers had already been delivered, the abort of the call was a
             no-op and the completion is still pending; aborting it cancels through the same
             request. Both paths release the connection. *)
          (match Abb.Future.state call_fut with
            | `Det (Ok (_, completion, _)) -> Abb.Future.abort completion
            | _ -> Abb.Future.return ())
          >>= fun () ->
          await
            ~what:"server to observe the aborted client close"
            (Abb.Future.Promise.future closed)
          >>= fun () ->
          Http.get (Server.uri server "/after")
          >>| fun res ->
          let response, body_str = expect_buffered res in
          assert_status 200 response;
          Assert.Eq.string ~expected:"ok" ~actual:body_str)
        ~finally:(fun () -> Server.shutdown server))

let abort_completion_cancels =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming abort of the completion cancels"
    ~desc:
      "Aborting the completion future while the body channel stays open cancels the request: the \
       server observes the peer close with no later upstream event."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let closed = Abb.Future.Promise.create () in
      Server.create (fun _ ->
          { Response.status = [ "200 OK" ]; headers = []; body = Server.Hold_open closed })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/hold")
          >>= fun res ->
          let response, completion, _body = expect_stream res in
          assert_status 200 response;
          Abb.Sys.sleep 0.1
          >>= fun () ->
          Abb.Future.abort completion
          >>= fun () ->
          await ~what:"server to observe the client close" (Abb.Future.Promise.future closed)
          >>| fun () -> ())
        ~finally:(fun () -> Server.shutdown server))

let truncation_verdict_survives_late_cancel =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming truncation verdict survives a late cancel"
    ~desc:
      "A curl termination that was already reported keeps its curl error when a cancel arrives \
       after the completion resolved."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun req ->
          match req.Server.Request.path with
          | "/after" -> { Response.status = [ "200 OK" ]; headers = []; body = Server.Fixed "ok" }
          | _ ->
              { Response.status = [ "200 OK" ]; headers = []; body = Server.Truncated (10, "abcd") })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/truncated")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 200 response;
          drain_body body
          >>= fun body_str ->
          Assert.Eq.string ~expected:"abcd" ~actual:body_str;
          await ~what:"completion" completion
          >>= fun resolved ->
          assert_terminated_curl_err resolved;
          (* A cancel after the real terminal result resolved is a no-op. *)
          Abb.Future.abort completion
          >>= fun () ->
          Http.get (Server.uri server "/after")
          >>| fun res ->
          let response, body_str = expect_buffered res in
          assert_status 200 response;
          Assert.Eq.string ~expected:"ok" ~actual:body_str)
        ~finally:(fun () -> Server.shutdown server))

let request_after_terminal_event_completes =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming request after a terminal event completes"
    ~desc:
      "A request whose terminal event was delivered prunes its state: a following request on the \
       same connector completes normally."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun req ->
          {
            Response.status = [ "200 OK" ];
            headers = [];
            body = Server.Fixed ("body" ^ req.Server.Request.path);
          })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/first")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 200 response;
          drain_body body
          >>= fun body_str ->
          Assert.Eq.string ~expected:"body/first" ~actual:body_str;
          await ~what:"first completion" completion
          >>= fun completion ->
          assert_completed completion;
          Http.get (Server.uri server "/second")
          >>| fun res ->
          let response, body_str = expect_buffered res in
          assert_status 200 response;
          Assert.Eq.string ~expected:"body/second" ~actual:body_str)
        ~finally:(fun () -> Server.shutdown server))

let not_modified_is_final =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming not-modified response is final"
    ~desc:"A 304 response has no location header, so it is the final initial response."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ ->
          {
            Response.status = [ "304 Not Modified" ];
            headers = [ ("x-final", "yes") ];
            body = Server.Empty;
          })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/not-modified")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 304 response;
          Assert.Eq.string_option ~expected:(Some "yes") ~actual:(header response "x-final");
          recv_body body
          >>= fun chunk ->
          Assert.Eq.string_option ~expected:None ~actual:chunk;
          await ~what:"completion" completion
          >>| fun completion ->
          assert_completed completion;
          assert_no_trailers completion)
        ~finally:(fun () -> Server.shutdown server))

let buffered_body_cap_boundary =
  Oth_abb.test
    ~tags:[ "abb_curl_buffered" ]
    ~name:"Buffered body cap boundary"
    ~desc:
      "A body of exactly the cap is returned whole; one byte over the cap returns Body_limit_err \
       with no partial body."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun req ->
          let body = if CCString.equal req.Server.Request.path "/five" then "12345" else "1234" in
          { Response.status = [ "200 OK" ]; headers = []; body = Server.Fixed body })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.get ~max_body_size:4 (Server.uri server "/four")
          >>= fun res ->
          let response, body_str = expect_buffered res in
          assert_status 200 response;
          Assert.Eq.string ~expected:"1234" ~actual:body_str;
          Http.get ~max_body_size:4 (Server.uri server "/five")
          >>| fun res ->
          match Assert.error res with
          | `Body_limit_err -> ()
          | err ->
              Assert.false_
                (Printf.sprintf "expected Body_limit_err, got %s" (Abb_curl.Request_err.show err)))
        ~finally:(fun () -> Server.shutdown server))

let buffered_overflow_returns_body_limit =
  Oth_abb.test
    ~tags:[ "abb_curl_buffered" ]
    ~name:"Buffered overflow returns Body_limit_err"
    ~desc:
      "A streamed body over the buffered cap returns Body_limit_err after the transfer ends, even \
       when the close-driven cancellation wins the completion verdict."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let gate = Server.gate () in
      Server.create (fun _ ->
          {
            Response.status = [ "200 OK" ];
            headers = [];
            body =
              Server.Chunked { steps = [ Server.Data "overflow"; Server.Wait gate ]; trailers = [] };
          })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          (* The buffered call parks on the completion future after the cap error, so the gate
             that ends the transfer must open concurrently. *)
          Abb.Future.fork (Http.get ~max_body_size:4 (Server.uri server "/overflow"))
          >>= fun call_fut ->
          Abb.Sys.sleep 0.2
          >>= fun () ->
          Server.release gate
          >>= fun () ->
          await ~what:"buffered cap error" call_fut
          >>| fun res ->
          match Assert.error res with
          | `Body_limit_err -> ()
          | err ->
              Assert.false_
                (Printf.sprintf "expected Body_limit_err, got %s" (Abb_curl.Request_err.show err)))
        ~finally:(fun () -> Server.shutdown server))

let direct_drain_overflow_gated =
  Oth_abb.test
    ~tags:[ "abb_curl_buffered" ]
    ~name:"Direct drain overflow with a later gated chunk"
    ~desc:
      "Http.drain_body returns Body_limit_err on the first over-cap chunk; after the gate opens, \
       the completion resolves through the close-driven cancellation as Terminated Cancelled."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let gate = Server.gate () in
      let hold = Server.gate () in
      Server.create (fun _ ->
          {
            Response.status = [ "200 OK" ];
            headers = [];
            body =
              Server.Chunked
                {
                  steps =
                    [
                      Server.Data "overflow"; Server.Wait gate; Server.Data "more"; Server.Wait hold;
                    ];
                  trailers = [];
                };
          })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/overflow")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 200 response;
          await ~what:"drain" (Http.drain_body ~max_body_size:4 body)
          >>= fun drained ->
          (match drained with
          | Error `Body_limit_err -> ()
          | Error err ->
              Assert.false_
                (Printf.sprintf "expected Body_limit_err, got %s" (Abb_curl.Request_err.show err))
          | Ok s -> Assert.false_ (Printf.sprintf "expected a cap error, got %S" s));
          Server.release gate
          >>= fun () ->
          await ~what:"completion" completion
          >>= fun completion ->
          let verdict =
            match completion.Http.Response.Completion.result with
            | `Terminated `Cancelled_err -> Ok ()
            | `Completed -> Error "Completed"
            | `Terminated err -> Error (Abb_curl.Request_err.show err)
          in
          Server.release hold
          >>| fun () ->
          match verdict with
          | Ok () -> ()
          | Error got -> Assert.false_ (Printf.sprintf "expected Terminated Cancelled, got %s" got))
        ~finally:(fun () -> Server.shutdown server))

let buffered_verbs_forward_method_and_body =
  Oth_abb.test
    ~tags:[ "abb_curl_buffered" ]
    ~name:"Buffered verbs forward method and body"
    ~desc:"Each buffered verb reaches the server with its method and body."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let requests = ref [] in
      Server.create (fun req ->
          requests := req :: !requests;
          {
            Response.status = [ "200 OK" ];
            headers = [ ("x-reply", req.Server.Request.meth_) ];
            body = Server.Fixed "ok";
          })
      >>= fun server ->
      let run_verb expected_meth fut =
        fut
        >>| fun res ->
        let response, body_str = expect_buffered res in
        assert_status 200 response;
        Assert.Eq.string_option ~expected:(Some expected_meth) ~actual:(header response "x-reply");
        Assert.Eq.string ~expected:"ok" ~actual:body_str
      in
      Fc.with_finally
        (fun () ->
          run_verb "PUT" (Http.call (`PUT (Some "call-body")) (Server.uri server "/call"))
          >>= fun () ->
          run_verb "GET" (Http.get (Server.uri server "/get"))
          >>= fun () ->
          run_verb "PUT" (Http.put ~body:"put-body" (Server.uri server "/put"))
          >>= fun () ->
          run_verb "POST" (Http.post ~body:"post-body" (Server.uri server "/post"))
          >>= fun () ->
          run_verb "DELETE" (Http.delete (Server.uri server "/delete"))
          >>| fun () ->
          let seen = CCList.rev !requests in
          Assert.List.length ~expected:5 seen;
          let expected =
            [
              ("PUT", "/call", "call-body");
              ("GET", "/get", "");
              ("PUT", "/put", "put-body");
              ("POST", "/post", "post-body");
              ("DELETE", "/delete", "");
            ]
          in
          CCList.iter2
            (fun (meth_, path, body) req ->
              Assert.Eq.string ~expected:meth_ ~actual:req.Server.Request.meth_;
              Assert.Eq.string ~expected:path ~actual:req.Server.Request.path;
              Assert.Eq.string ~expected:body ~actual:req.Server.Request.body)
            expected
            seen)
        ~finally:(fun () -> Server.shutdown server))

let buffered_chunks_concatenate =
  Oth_abb.test
    ~tags:[ "abb_curl_buffered" ]
    ~name:"Buffered chunks concatenate in order"
    ~desc:
      "The buffered call returns the body chunks concatenated in order and excludes the trailer \n\
      \       from the initial headers."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ ->
          {
            Response.status = [ "200 OK" ];
            headers = [];
            body =
              Server.Chunked
                {
                  steps = [ Server.Data "hello"; Server.Data " "; Server.Data "world" ];
                  trailers = [ ("x-trailer", "done") ];
                };
          })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.get (Server.uri server "/chunks")
          >>| fun res ->
          let response, body_str = expect_buffered res in
          assert_status 200 response;
          Assert.Eq.string ~expected:"hello world" ~actual:body_str;
          Assert.Eq.string_option ~expected:None ~actual:(header response "x-trailer"))
        ~finally:(fun () -> Server.shutdown server))

let buffered_404_is_ok =
  Oth_abb.test
    ~tags:[ "abb_curl_buffered" ]
    ~name:"Buffered HTTP error status is Ok"
    ~desc:"A complete response with an error status returns Ok with the status and body."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ ->
          { Response.status = [ "404 Not Found" ]; headers = []; body = Server.Fixed "missing" })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.get (Server.uri server "/missing")
          >>| fun res ->
          let response, body_str = expect_buffered res in
          assert_status 404 response;
          Assert.Eq.string ~expected:"missing" ~actual:body_str)
        ~finally:(fun () -> Server.shutdown server))

let buffered_truncation_returns_error =
  Oth_abb.test
    ~tags:[ "abb_curl_buffered" ]
    ~name:"Buffered truncated body returns an error"
    ~desc:"A truncated body returns a curl error and no partial body."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ ->
          { Response.status = [ "200 OK" ]; headers = []; body = Server.Truncated (10, "abcd") })
      >>= fun server ->
      Fc.with_finally
        (fun () -> Http.get (Server.uri server "/truncated") >>| fun res -> assert_curl_error res)
        ~finally:(fun () -> Server.shutdown server))

let buffered_early_failure =
  Oth_abb.test
    ~tags:[ "abb_curl_buffered" ]
    ~name:"Buffered early failure returns an error"
    ~desc:"A connection that fails before the headers returns a curl error without a hang."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ -> { Response.status = [ "200 OK" ]; headers = []; body = Server.Abort })
      >>= fun server ->
      Fc.with_finally
        (fun () -> Http.get (Server.uri server "/aborted") >>| fun res -> assert_curl_error res)
        ~finally:(fun () -> Server.shutdown server))

(* A chunked transfer that loses the connection before the final blank line is a curl termination:
   the body and its close arrive, the parsed trailer is kept, and the error message is not empty. *)
let terminated_trailer_is_parsed =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming" ]
    ~name:"Streaming terminated transfer keeps its parsed trailer"
    ~desc:
      "An upstream that writes the zero chunk and trailer lines but cuts the connection before the \
       final blank line delivers the body, closes the body channel, and resolves the completion to \
       a curl termination that carries the parsed trailer."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ ->
          {
            Response.status = [ "200 OK" ];
            headers = [];
            body =
              Server.Trailer_cut
                { steps = [ Server.Data "TRAILERBODY" ]; trailers = [ ("x-trailer", "done") ] };
          })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Http.call' `GET (Server.uri server "/trailers")
          >>= fun res ->
          let response, completion, body = expect_stream res in
          assert_status 200 response;
          recv_body body
          >>= fun chunk ->
          Assert.Eq.string_option ~expected:(Some "TRAILERBODY") ~actual:chunk;
          recv_body body
          >>= fun closed ->
          Assert.Eq.string_option ~expected:None ~actual:closed;
          await ~what:"completion" completion
          >>| fun completion ->
          assert_terminated_curl_err completion;
          Assert.Eq.string_option
            ~expected:(Some "done")
            ~actual:(Http.Headers.get "x-trailer" completion.Http.Response.Completion.trailers))
        ~finally:(fun () -> Server.shutdown server))

let buffered_timeout_cancels_on_finally =
  Oth_abb.test
    ~tags:[ "abb_curl_buffered" ]
    ~name:"Buffered timeout cancels the request"
    ~desc:
      "Aborting a buffered call that waits on a held-open body returns Timeout and closes the \n\
      \       connection at the server, proving the finally cancel ran."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let closed = Abb.Future.Promise.create () in
      Server.create (fun _ ->
          { Response.status = [ "200 OK" ]; headers = []; body = Server.Hold_open closed })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          Fc.timeout ~timeout:(Abb.Sys.sleep 0.2) (Http.get (Server.uri server "/hold"))
          >>= fun res ->
          (match res with
          | `Timeout -> ()
          | `Ok _ -> Assert.false_ "expected the buffered call to time out");
          await ~what:"server to observe the client close" (Abb.Future.Promise.future closed))
        ~finally:(fun () -> Server.shutdown server))

let loop_failure_options =
  Http.Options.with_opt
    (Http.Options.Curlopts [ Curl.CURLOPT_POSTFIELDSIZE (-2) ])
    Http.Options.default

(* A local raw TCP fixture whose accepted connections never answer: a request to it waits before
   its response head, so the loop failure must release that wait. *)
let held_head_fixture () =
  let open Abb.Future.Infix_monad in
  let sock = CCResult.get_ok (Abb.Socket.Tcp.create ~domain:Abb_intf.Socket.Domain.Inet4) in
  CCResult.get_ok
    (Abb.Socket.Tcp.bind
       sock
       Abb_intf.Socket.Sockaddr.(Inet { addr = Unix.inet_addr_loopback; port = 0 }));
  CCResult.get_ok (Abb.Socket.listen sock ~backlog:16);
  let port =
    let open Abb_intf.Socket.Sockaddr in
    match Abb.Socket.getsockname sock with
    | Inet { port; _ } -> port
    | Unix _ -> Assert.false_ "expected an inet socket"
  in
  let accepted = ref [] in
  let rec accept_loop () =
    Abb.Socket.accept sock
    >>= function
    | Ok conn ->
        accepted := conn :: !accepted;
        let buf = Bytes.create 1024 in
        let rec drain () =
          Abb.Socket.Tcp.recv conn ~buf ~pos:0 ~len:(Bytes.length buf)
          >>= function
          | Ok 0 -> Abb.Future.return ()
          | Ok _ -> drain ()
          | Error err ->
              Assert.false_
                (Printf.sprintf
                   "the held-head connection recv failed: %s"
                   (Abb_intf.Errors.show_recv err))
        in
        Abb.Future.fork (drain ()) >>= fun _ -> accept_loop ()
    | Error `E_file_closed -> Abb.Future.return ()
    | Error err ->
        Assert.false_
          (Printf.sprintf
             "the held-head listener accept failed: %s"
             (Abb_intf.Errors.show_accept err))
  in
  Abb.Future.fork (accept_loop ())
  >>| fun _ ->
  let uri = Uri.make ~scheme:"http" ~host:"127.0.0.1" ~port ~path:"/held" () in
  let close () =
    Fc.ignore (Abb.Socket.close sock)
    >>= fun () ->
    CCList.fold_left
      (fun acc conn -> acc >>= fun () -> Fc.ignore (Abb.Socket.close conn))
      (Abb.Future.return ())
      !accepted
  in
  (uri, close)

(* One invalid curl option raised inside the curl loop domain kills that connector's loop. The
   trigger request returns an outer curl error and every accepted in-flight stream terminates
   with the same error and closes its body channel. *)
let loop_failure_terminates_in_flight_streams =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming"; "abb_curl_loop_failure" ]
    ~name:"Loop failure terminates in-flight streams"
    ~desc:
      "An invalid curl option kills the curl loop domain. The trigger request returns an outer \
       curl error, both accepted streams terminate with a curl error, and both body channels close \
       within the timeout."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let gate = Server.gate () in
      Server.create (fun req ->
          match req.Server.Request.path with
          | "/held" ->
              {
                Response.status = [ "200 OK" ];
                headers = [];
                body =
                  Server.Chunked
                    { steps = [ Server.Data "first"; Server.Wait gate ]; trailers = [] };
              }
          | _ -> { Response.status = [ "200 OK" ]; headers = []; body = Server.Fixed "ok" })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          with_connector (fun connector ->
              let open_held () =
                Http.call' ~connector `GET (Server.uri server "/held")
                >>= fun res ->
                let response, completion, body = expect_stream res in
                assert_status 200 response;
                recv_body body
                >>| fun first ->
                Assert.Eq.string_option ~expected:(Some "first") ~actual:first;
                (completion, body)
              in
              open_held ()
              >>= fun (c1, body1) ->
              open_held ()
              >>= fun (c2, body2) ->
              await
                ~what:"trigger"
                (Http.call'
                   ~connector
                   ~options:loop_failure_options
                   `GET
                   (Server.uri server "/trigger"))
              >>= fun trigger ->
              assert_curl_error trigger;
              await ~what:"first completion" c1
              >>= fun c1 ->
              assert_terminated_curl_err c1;
              await ~what:"second completion" c2
              >>= fun c2 ->
              assert_terminated_curl_err c2;
              recv_body body1
              >>= fun chunk1 ->
              Assert.Eq.string_option ~expected:None ~actual:chunk1;
              recv_body body2
              >>| fun chunk2 -> Assert.Eq.string_option ~expected:None ~actual:chunk2))
        ~finally:(fun () -> Server.release gate >>= fun () -> Server.shutdown server))

(* A request that is accepted but whose response head never arrives must be released by the loop
   failure, not left waiting forever. *)
let loop_failure_releases_held_head_request =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming"; "abb_curl_loop_failure" ]
    ~name:"Loop failure releases a request held before its head"
    ~desc:
      "A request waiting for its response head from a silent peer returns an outer curl error \
       within the timeout when the curl loop domain dies."
    (fun () ->
      let open Abb.Future.Infix_monad in
      held_head_fixture ()
      >>= fun (held_uri, close_fixture) ->
      Fc.with_finally
        (fun () ->
          with_connector (fun connector ->
              Abb.Future.fork (Http.call' ~connector `GET held_uri)
              >>= fun pending ->
              Abb.Sys.sleep 0.1
              >>= fun () ->
              await
                ~what:"trigger"
                (Http.call' ~connector ~options:loop_failure_options `GET held_uri)
              >>= fun trigger ->
              assert_curl_error trigger;
              await ~what:"pending" pending >>| fun res -> assert_curl_error res))
        ~finally:close_fixture)

(* A request that reaches the connector after the loop died returns the recorded error at once,
   and its temporary registration is pruned. *)
let loop_failure_rejects_later_requests =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming"; "abb_curl_loop_failure" ]
    ~name:"Loop failure rejects later requests"
    ~desc:
      "After the loop dies, a later request on the same connector returns an outer curl error \
       within the timeout without reaching the dead domain."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ ->
          { Response.status = [ "200 OK" ]; headers = []; body = Server.Fixed "ok" })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          with_connector (fun connector ->
              await
                ~what:"trigger"
                (Http.call'
                   ~connector
                   ~options:loop_failure_options
                   `GET
                   (Server.uri server "/trigger"))
              >>= fun trigger ->
              assert_curl_error trigger;
              await ~what:"later request" (Http.call' ~connector `GET (Server.uri server "/later"))
              >>= fun later ->
              assert_curl_error later;
              await
                ~what:"second later request"
                (Http.call' ~connector `GET (Server.uri server "/later2"))
              >>| fun later2 -> assert_curl_error later2))
        ~finally:(fun () -> Server.shutdown server))

(* A cancel that races the loop failure must not replace the recorded curl error with Cancelled
   or Closed. *)
let loop_failure_cancel_race_keeps_curl_err =
  Oth_abb.test
    ~tags:[ "abb_curl_streaming"; "abb_curl_loop_failure" ]
    ~name:"Loop failure keeps the curl error against a racing cancel"
    ~desc:
      "Aborting an accepted stream's completion while the loop failure lands keeps the curl error \
       as the terminal verdict, never Cancelled or Closed."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let gate = Server.gate () in
      Server.create (fun req ->
          match req.Server.Request.path with
          | "/held" ->
              {
                Response.status = [ "200 OK" ];
                headers = [];
                body =
                  Server.Chunked
                    { steps = [ Server.Data "first"; Server.Wait gate ]; trailers = [] };
              }
          | _ -> { Response.status = [ "200 OK" ]; headers = []; body = Server.Fixed "ok" })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          with_connector (fun connector ->
              Http.call' ~connector `GET (Server.uri server "/held")
              >>= fun res ->
              let response, completion, body = expect_stream res in
              assert_status 200 response;
              (* Fire the trigger and the abort together so the cancel message and the loop
                 failure race in the server. *)
              Abb.Future.fork
                (Http.call'
                   ~connector
                   ~options:loop_failure_options
                   `GET
                   (Server.uri server "/trigger"))
              >>= fun trigger ->
              Abb.Future.abort completion
              >>= fun () ->
              await ~what:"trigger" trigger
              >>= fun trigger ->
              assert_curl_error trigger;
              (* The later request still returns the recorded loop error, not Cancelled or
                 Closed: the racing cancel did not replace the first terminal cause. *)
              await ~what:"later request" (Http.call' ~connector `GET (Server.uri server "/later"))
              >>| fun later ->
              assert_curl_error later;
              ignore body))
        ~finally:(fun () -> Server.release gate >>= fun () -> Server.shutdown server))

(* {1 Test-server lifecycle} *)

(* A bare TCP client for the lifecycle tests: the read deadline and the shutdown behaviour are
   server properties the abb_curl client cannot observe without its own timeouts. *)
let raw_connect server =
  let open Abb.Future.Infix_monad in
  let port = Assert.some (Uri.port (Server.uri server "/")) in
  let sockaddr = Abb_intf.Socket.Sockaddr.(Inet { addr = Unix.inet_addr_loopback; port }) in
  (match Abb.Socket.Tcp.create ~domain:Abb_intf.Socket.Domain.Inet4 with
    | Ok sock -> Abb.Future.return sock
    | Error err ->
        Assert.false_
          (Printf.sprintf "the raw socket create failed: %s" (Abb_intf.Errors.show_sock_create err)))
  >>= fun sock ->
  Abb.Socket.Tcp.connect sock sockaddr
  >>= function
  | Ok () -> Abb.Future.return sock
  | Error err ->
      Assert.false_
        (Printf.sprintf "the raw connect failed: %s" (Abb_intf.Errors.show_tcp_sock_connect err))

let raw_send sock s =
  let open Abb.Future.Infix_monad in
  let buf = Bytes.of_string s in
  Abb.Socket.Tcp.send sock ~bufs:Abb_intf.Write_buf.[ { buf; pos = 0; len = Bytes.length buf } ]
  >>= function
  | Ok _ -> Abb.Future.return ()
  | Error err ->
      Assert.false_ (Printf.sprintf "the raw send failed: %s" (Abb_intf.Errors.show_send err))

(* Read until [marker] arrives or the budget runs out. *)
let raw_read_until sock marker =
  let open Abb.Future.Infix_monad in
  let acc = Buffer.create 512 in
  let deadline = Unix.gettimeofday () +. 5.0 in
  let rec loop () =
    if CCString.find ~sub:marker (Buffer.contents acc) >= 0 then Abb.Future.return ()
    else if Unix.gettimeofday () > deadline then
      Assert.false_ (Printf.sprintf "%S never arrived" marker)
    else
      let tmp = Bytes.create 4096 in
      Abb.Socket.Tcp.recv sock ~buf:tmp ~pos:0 ~len:4096
      >>= function
      | Ok 0 | Error _ ->
          Assert.false_ (Printf.sprintf "the connection closed before %S arrived" marker)
      | Ok n ->
          Buffer.add_subbytes acc tmp 0 n;
          loop ()
  in
  loop ()

(* Read until EOF, with a budget long enough to cover the 10 s server read deadline; every other
   test keeps the 5 s wrapper and fails first. *)
let raw_read_eof sock =
  let open Abb.Future.Infix_monad in
  let deadline = Unix.gettimeofday () +. 15.0 in
  let tmp = Bytes.create 4096 in
  let rec loop () =
    if Unix.gettimeofday () > deadline then Assert.false_ "the server never released the connection"
    else
      Abb.Socket.Tcp.recv sock ~buf:tmp ~pos:0 ~len:4096
      >>= function
      | Ok 0 -> Abb.Future.return ()
      | Ok _ -> loop ()
      | Error err ->
          Assert.false_ (Printf.sprintf "the raw recv failed: %s" (Abb_intf.Errors.show_recv err))
  in
  loop ()

(* A client that sends a partial request head and then stays silent is released by the server
   within the read deadline: the server stops reading and closes the connection. *)
let read_deadline_releases_partial_head =
  Oth_abb.test
    ~tags:[ "abb_curl_test_server" ]
    ~name:"Test server read deadline releases a silent partial head"
    ~desc:
      "A client that sends a partial request head and stays silent is released by the server \
       within the read deadline."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun _ ->
          { Response.status = [ "200 OK" ]; headers = []; body = Server.Fixed "unused" })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          raw_connect server
          >>= fun sock ->
          raw_send sock "GET /never HTTP/1.1\r\nho"
          >>= fun () -> raw_read_eof sock >>= fun () -> Abb.Socket.close sock >>| fun _ -> ())
        ~finally:(fun () -> Server.shutdown server))

(* Shutdown closes every connection still being served, not only the listener. *)
let shutdown_closes_tracked_connections =
  Oth_abb.test
    ~tags:[ "abb_curl_test_server" ]
    ~name:"Test server shutdown closes tracked connections"
    ~desc:
      "A connection held open past its response head is closed from the client side when shutdown \
       runs."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let closed = Abb.Future.Promise.create () in
      Server.create (fun _ ->
          { Response.status = [ "200 OK" ]; headers = []; body = Server.Hold_open closed })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          raw_connect server
          >>= fun sock ->
          raw_send sock "GET /hold HTTP/1.1\r\nhost: test\r\n\r\n"
          >>= fun () ->
          raw_read_until sock "\r\n\r\n"
          >>= fun () ->
          Server.shutdown server
          >>= fun () ->
          let tmp = Bytes.create 256 in
          with_timeout (Abb.Socket.Tcp.recv sock ~buf:tmp ~pos:0 ~len:256)
          >>= fun r ->
          (match r with
          | `Ok (Ok 0) | `Ok (Error _) -> ()
          | `Ok (Ok _) -> Assert.false_ "the server sent bytes after shutdown"
          | `Timeout -> Assert.false_ "shutdown never closed the tracked connection");
          (* The server side observes the same close through the connection's own promise. *)
          await ~what:"the hold-open promise" (Abb.Future.Promise.future closed)
          >>= fun () -> Abb.Socket.close sock >>| fun _ -> ())
        ~finally:(fun () -> Server.shutdown server))

(* Two concurrent hold-open connections carry independent promises: closing the first client
   resolves only the first promise. *)
let hold_open_promises_are_independent =
  Oth_abb.test
    ~tags:[ "abb_curl_test_server" ]
    ~name:"Test server hold-open promises are independent"
    ~desc:
      "Closing one of two hold-open clients resolves only that connection's promise; the second \
       stays undetermined until its own client closes."
    (fun () ->
      let open Abb.Future.Infix_monad in
      let closed_a = Abb.Future.Promise.create () in
      let closed_b = Abb.Future.Promise.create () in
      Server.create (fun req ->
          let promise =
            if CCString.equal req.Server.Request.path "/a" then closed_a else closed_b
          in
          { Response.status = [ "200 OK" ]; headers = []; body = Server.Hold_open promise })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          raw_connect server
          >>= fun sock_a ->
          raw_connect server
          >>= fun sock_b ->
          raw_send sock_a "GET /a HTTP/1.1\r\nhost: test\r\n\r\n"
          >>= fun () ->
          raw_send sock_b "GET /b HTTP/1.1\r\nhost: test\r\n\r\n"
          >>= fun () ->
          raw_read_until sock_a "\r\n\r\n"
          >>= fun () ->
          raw_read_until sock_b "\r\n\r\n"
          >>= fun () ->
          Fc.ignore (Abb.Socket.close sock_a)
          >>= fun () ->
          await ~what:"the first hold-open promise" (Abb.Future.Promise.future closed_a)
          >>= fun () ->
          (match Abb.Future.state (Abb.Future.Promise.future closed_b) with
            | `Undet -> Abb.Future.return ()
            | `Det () | `Aborted | `Exn _ ->
                Assert.false_ "closing the first client resolved the second promise")
          >>= fun () ->
          Fc.ignore (Abb.Socket.close sock_b)
          >>= fun () ->
          await ~what:"the second hold-open promise" (Abb.Future.Promise.future closed_b)
          >>= fun () ->
          Fc.ignore (Abb.Socket.close sock_a)
          >>= fun () -> Fc.ignore (Abb.Socket.close sock_b) >>| fun () -> ())
        ~finally:(fun () -> Server.shutdown server))

(* The failure scope is one connector: a healthy connector still completes after another one
   failed. *)
let loop_failure_keeps_other_connectors_healthy =
  Oth_abb.test
    ~tags:[ "abb_curl_loop_failure" ]
    ~name:"Loop failure does not affect a healthy connector"
    ~desc:
      "After one connector's curl loop dies, a request on the default connector completes normally."
    (fun () ->
      let open Abb.Future.Infix_monad in
      Server.create (fun req ->
          {
            Response.status = [ "200 OK" ];
            headers = [];
            body = Server.Fixed ("ok" ^ req.Server.Request.path);
          })
      >>= fun server ->
      Fc.with_finally
        (fun () ->
          with_connector (fun connector ->
              await
                ~what:"trigger"
                (Http.call'
                   ~connector
                   ~options:loop_failure_options
                   `GET
                   (Server.uri server "/trigger"))
              >>= fun trigger ->
              assert_curl_error trigger;
              Http.get (Server.uri server "/healthy")
              >>| fun res ->
              let response, body_str = expect_buffered res in
              assert_status 200 response;
              Assert.Eq.string ~expected:"ok/healthy" ~actual:body_str))
        ~finally:(fun () -> Server.shutdown server))

let test =
  Oth_abb.parallel
    [
      gated_headers_before_body;
      verbs_forward_method_and_body;
      no_body_response;
      truncated_body_terminates;
      failure_before_headers;
      informational_block_not_leaked;
      followed_redirect_not_leaked;
      followed_redirect_with_interim_body_not_leaked;
      not_modified_is_final;
      consumer_close_cancels;
      slow_consumer_does_not_stall_other_requests;
      abort_during_acceptance_rolls_back;
      abort_completion_cancels;
      truncation_verdict_survives_late_cancel;
      request_after_terminal_event_completes;
      buffered_verbs_forward_method_and_body;
      buffered_body_cap_boundary;
      buffered_overflow_returns_body_limit;
      direct_drain_overflow_gated;
      buffered_chunks_concatenate;
      buffered_404_is_ok;
      buffered_truncation_returns_error;
      buffered_early_failure;
      buffered_timeout_cancels_on_finally;
      loop_failure_terminates_in_flight_streams;
      loop_failure_releases_held_head_request;
      loop_failure_rejects_later_requests;
      loop_failure_cancel_race_keeps_curl_err;
      loop_failure_keeps_other_connectors_healthy;
      read_deadline_releases_partial_head;
      shutdown_closes_tracked_connections;
      hold_open_promises_are_independent;
      terminated_trailer_is_parsed;
    ]

let () =
  Random.self_init ();
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Abb.Future.return (Ok ()))
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () -> test)

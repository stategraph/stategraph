module Abb = Abb_scheduler_luv
module Oth_abb = Oth_abb.Make (Abb)

let response = Canned_http_server.response

let with_server ?requests responses f =
  Canned_http_server.with_server
    ~on_request_head:(fun head -> CCOption.iter (fun log -> log := head :: !log) requests)
    responses
    f

let tag = [ "githubc2_wrapper" ]

(* A client that dispatches to nothing reachable: port 1 on the loopback interface refuses
   every connection, so a delegated call fails fast and no test touches the network. *)
let unreachable_base_url = Uri.of_string "http://127.0.0.1:1/"

let test_create_carries_the_token =
  Oth_abb.test ~tags:tag ~name:"create puts the token in the authorization header" (fun () ->
      let client = Githubc2_abb.create (`Token "abc") in
      Oth_abb.Assert.Eq.string
        ~expected:"token abc"
        ~actual:(Githubc2_abb.Tests.authorization client);
      let client = Githubc2_abb.create (`Bearer "def") in
      Oth_abb.Assert.Eq.string
        ~expected:"Bearer def"
        ~actual:(Githubc2_abb.Tests.authorization client);
      Abb.Future.return ())

(* A construction-only proof: the [?io] value reaches [Openapic_abb.create] unchanged. A cached IO
   is minted per installation, so a caller passes the IO that [make_io] bound to the installation
   it names. No call is made; the authorization check proves the client was built. *)
let test_create_accepts_a_supplied_io =
  Oth_abb.test ~tags:tag ~name:"create threads a supplied io into the wrapped client" (fun () ->
      let io =
        Githubc2_abb.make_io
          ~cache:
            (Githubc2_abb.Api_cache.create
               ~capacity_mb:1
               ~capacity_404_kb:1024
               ~ttl_404_seconds:60
               ())
          ~installation_id:1
          ()
      in
      let client = Githubc2_abb.create ~io (`Token "abc") in
      Oth_abb.Assert.Eq.string
        ~expected:"token abc"
        ~actual:(Githubc2_abb.Tests.authorization client);
      Abb.Future.return ())

(* The two error types are the same type, so a handler written for one accepts the other.
   The binding below does not compile if that stops being true. *)
let test_call_err_is_the_same_type =
  Oth_abb.test ~tags:tag ~name:"call_err is openapic_abb's call_err" (fun () ->
      let _ : Githubc2_abb.call_err -> Openapic_abb.call_err = Fun.id in
      let _ : Openapic_abb.call_err -> Githubc2_abb.call_err = Fun.id in
      Abb.Future.return ())

let request =
  Openapi.Request.make
    ~headers:[]
    ~url_params:[]
    ~query_params:[]
    ~url:"/"
    ~responses:[ ("200", fun _body -> Ok `OK) ]
    `Get

(* A request whose 404 is a declared response, so a stored 404 arrives as [Ok] and its status and
   headers can be asserted directly. The path is a contents probe, which is one of the endpoints
   whose 404 the cache stores. *)
let not_found_request =
  Openapi.Request.make
    ~headers:[]
    ~url_params:[]
    ~query_params:[]
    ~url:"/repos/1/repo/contents/a"
    ~responses:[ ("404", fun _body -> Ok `Not_found) ]
    `Get

let other_uri_not_found_request =
  Openapi.Request.make
    ~headers:[]
    ~url_params:[]
    ~query_params:[]
    ~url:"/repos/1/repo/contents/b"
    ~responses:[ ("404", fun _body -> Ok `Not_found) ]
    `Get

(* A pull request probe: a 404 from it is not an expected verdict, so the cache stores nothing. *)
let unprobed_not_found_request =
  Openapi.Request.make
    ~headers:[]
    ~url_params:[]
    ~query_params:[]
    ~url:"/repos/1/repo/pulls/3"
    ~responses:[ ("404", fun _body -> Ok `Not_found) ]
    `Get

let query_request ref_ =
  Openapi.Request.make
    ~headers:[]
    ~url_params:[]
    ~query_params:
      (let open Openapi.Request.Var in
       [ ("ref", Var (ref_, String)) ])
    ~url:"/repos/1/repo/contents/a"
    ~responses:[ ("200", fun _body -> Ok `OK) ]
    `Get

let post_not_found_request =
  Openapi.Request.make
    ~body:(`Int 1)
    ~headers:[]
    ~url_params:[]
    ~query_params:[]
    ~url:"/repos/1/repo/contents/a"
    ~responses:[ ("404", fun _body -> Ok `Not_found) ]
    `Post

let status ret = ret |> Oth_abb.Assert.ok |> Openapi.Response.status
let header name headers = CCList.Assoc.get ~eq:CCString.equal_caseless name headers

let cache_404 () =
  Githubc2_abb.Api_cache.create ~capacity_mb:1 ~capacity_404_kb:1024 ~ttl_404_seconds:60 ()

let test_call_dispatches_through_the_wrapped_client =
  Oth_abb.test ~tags:tag ~name:"a call to an unreachable host fails as an IO error" (fun () ->
      let open Abb.Future.Infix_monad in
      let client =
        Githubc2_abb.create ~base_url:unreachable_base_url ~call_timeout:2.0 (`Token "abc")
      in
      Githubc2_abb.call client request
      >>= fun r ->
      (* An [`Io_err] proves the wrapped client dispatched: a client that did nothing
         would leave the future pending. *)
      Oth_abb.Assert.true_
        (match r with
        | Error (`Io_err _) -> true
        | _ -> false);
      Abb.Future.return ())

let test_pacing_arguments_reach_the_instance =
  Oth_abb.test
    ~tags:tag
    ~name:"create threads the pacing arguments into the default instance"
    (fun () ->
      let open Abb.Future.Infix_monad in
      (* The unreachable host answers nothing, so the state stays cold and the call is
         refused by the transport rather than paced. The assertion is that a client
         built with a ceiling still dispatches, i.e. the arguments were accepted and the
         instance did not pause a cold start. *)
      let client =
        Githubc2_abb.create
          ~base_url:unreachable_base_url
          ~call_timeout:2.0
          ~max_wait:10.0
          ~log_wait_threshold:5.0
          ~on_pause:(fun _ -> Oth_abb.Assert.false_ "a cold start must not pause")
          (`Token "abc")
      in
      Githubc2_abb.call client request
      >>= fun r ->
      Oth_abb.Assert.true_
        (match r with
        | Error (`Io_err _) -> true
        | _ -> false);
      Abb.Future.return ())

(* The policy pins below name the instance through the wrapper's re-export, never the
   sibling module: a sibling of a wrapped library is unreachable from another library. *)
let max_wait = 10.0

let pause ?(now = 1000.0) ~max_wait headers =
  Githubc2_abb.Rate_limit.Tests.pause ~headers ~now ~max_wait

let assert_wait ~expected = function
  | `Wait w -> Oth_abb.Assert.true_ (CCFloat.abs (w -. expected) < 0.001)
  | `Fail _ -> Oth_abb.Assert.false_ "expected `Wait, got `Fail"
  | `No_wait -> Oth_abb.Assert.false_ "expected `Wait, got `No_wait"

let assert_fail = function
  | `Fail _ -> ()
  | `Wait _ -> Oth_abb.Assert.false_ "expected `Fail, got `Wait"
  | `No_wait -> Oth_abb.Assert.false_ "expected `Fail, got `No_wait"

let test_spread_waits_proportionally =
  Oth_abb.test
    ~tags:tag
    ~name:"a healthy response spreads the window over the calls left in it"
    (fun () ->
      (* 100 seconds of window left and 4999 calls of budget: the next call owns a
         fiftieth of a second. *)
      assert_wait
        ~expected:0.02
        (pause ~max_wait [ ("x-ratelimit-remaining", "4999"); ("x-ratelimit-reset", "1100") ]);
      Abb.Future.return ())

let test_exhausted_budget_waits_until_reset =
  Oth_abb.test ~tags:tag ~name:"an empty budget waits until the window resets" (fun () ->
      assert_wait
        ~expected:5.0
        (pause ~max_wait [ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", "1005") ]);
      Abb.Future.return ())

let test_reset_already_past_is_a_zero_wait =
  Oth_abb.test ~tags:tag ~name:"a reset already past is a zero wait, not a negative one" (fun () ->
      assert_wait
        ~expected:0.0
        (pause ~max_wait [ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", "900") ]);
      Abb.Future.return ())

let test_retry_after_takes_precedence =
  Oth_abb.test ~tags:tag ~name:"retry-after is preferred over the reset pair" (fun () ->
      assert_wait
        ~expected:5.0
        (pause
           ~max_wait
           [ ("retry-after", "5"); ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", "4600") ]);
      Abb.Future.return ())

let test_headers_are_case_insensitive =
  Oth_abb.test ~tags:tag ~name:"header lookup ignores case" (fun () ->
      assert_wait ~expected:5.0 (pause ~max_wait [ ("Retry-After", "5") ]);
      Abb.Future.return ())

let test_computed_wait_above_the_ceiling_fails =
  Oth_abb.test ~tags:tag ~name:"a wait beyond the ceiling is a fail, not a long sleep" (fun () ->
      assert_fail (pause ~max_wait [ ("retry-after", "3600") ]);
      Abb.Future.return ())

let test_cold_start_waits_nothing =
  Oth_abb.test ~tags:tag ~name:"an instance [make] mints paces nothing" (fun () ->
      let open Abb.Future.Infix_monad in
      let instance = Githubc2_abb.Rate_limit.make ~max_wait () in
      match instance with
      | Openapic_abb.Rate_limit_state.Rate_limit ((module R), t) ->
          R.decide t
          >>= fun d ->
          Oth_abb.Assert.true_
            (match d with
            | `Cont -> true
            | `Rate_limit_exceeded -> false);
          Abb.Future.return ())

let test_ceiling_refuses_with_rate_limit_exceeded =
  Oth_abb.test
    ~tags:tag
    ~name:"an instance answers `Rate_limit_exceeded for a pause above the ceiling"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let instance = Githubc2_abb.Rate_limit.make ~max_wait () in
      match instance with
      | Openapic_abb.Rate_limit_state.Rate_limit ((module R), t) ->
          R.update t ~status:429 ~headers:[ ("retry-after", "3600") ];
          R.decide t
          >>= fun d ->
          Oth_abb.Assert.true_
            (match d with
            | `Rate_limit_exceeded -> true
            | `Cont -> false);
          Abb.Future.return ())

let test_unreadable_retry_after_is_a_refusal =
  Oth_abb.test ~tags:tag ~name:"an unreadable retry-after is a fail, not a guess" (fun () ->
      assert_fail (pause ~max_wait [ ("retry-after", "soon") ]);
      Abb.Future.return ())

let test_unreadable_retry_after_substitutes_its_magnitude =
  Oth_abb.test
    ~tags:tag
    ~name:"an unreadable retry-after carries the thirty-second substitute"
    (fun () ->
      (match pause ~max_wait [ ("retry-after", "soon") ] with
      | `Fail wait -> Oth_abb.Assert.eq_ ~eq:CCFloat.equal ~expected:30.0 ~actual:wait
      | `Wait _ -> Oth_abb.Assert.false_ "expected `Fail, got `Wait"
      | `No_wait -> Oth_abb.Assert.false_ "expected `Fail, got `No_wait");
      Abb.Future.return ())

let test_fractional_retry_after_is_accepted =
  Oth_abb.test ~tags:tag ~name:"a fractional retry-after is accepted, not refused" (fun () ->
      assert_wait ~expected:1.5 (pause ~max_wait [ ("retry-after", "1.5") ]);
      Abb.Future.return ())

(* The cache is process-wide and the key is the installation, the method and the URL, so a second
   call for the same URL sends the stored etag as [if-none-match]. *)
let test_configured_io_sends_the_conditional_request =
  Oth_abb.test
    ~tags:tag
    ~name:"a configured io revalidates a stored response with if-none-match"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let requests = ref [] in
      with_server
        ~requests
        [ response [ ("etag", "e1") ]; response [ ("etag", "e2") ] ]
        (fun base_url ->
          let cache = cache_404 () in
          let io = Githubc2_abb.make_io ~cache ~installation_id:7 () in
          let client = Githubc2_abb.create ~io ~base_url ~call_timeout:2.0 (`Token "abc") in
          Githubc2_abb.call client request
          >>= fun first ->
          ignore (Oth_abb.Assert.ok first);
          Githubc2_abb.call client request
          >>= fun second ->
          ignore (Oth_abb.Assert.ok second);
          let sent = CCList.rev !requests in
          Oth_abb.Assert.List.length ~expected:2 sent;
          Oth_abb.Assert.String.doesnt_contain ~haystack:(CCList.nth sent 0) ~needle:"if-none-match";
          Oth_abb.Assert.String.contains ~haystack:(CCList.nth sent 1) ~needle:"if-none-match: e1";
          Abb.Future.return ()))

(* The composed stack answers a second identical [`Get] 404 from the 404 cache: one upstream
   request, and the replay carries the stored headers. *)
let test_configured_io_replays_a_stored_404 =
  Oth_abb.test
    ~tags:tag
    ~name:"a configured io replays a stored 404 without a second dispatch"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let requests = ref [] in
      with_server
        ~requests
        [ response ~status_line:"404 Not Found" [ ("x-stored", "v1") ] ]
        (fun base_url ->
          let io = Githubc2_abb.make_io ~cache:(cache_404 ()) ~installation_id:7 () in
          let client = Githubc2_abb.create ~io ~base_url ~call_timeout:2.0 (`Token "abc") in
          Githubc2_abb.call client not_found_request
          >>= fun first ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status first);
          Githubc2_abb.call client not_found_request
          >>= fun second ->
          let second = Oth_abb.Assert.ok second in
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(Openapi.Response.status second);
          Oth_abb.Assert.Eq.string_option
            ~expected:(Some "v1")
            ~actual:(header "x-stored" (Openapi.Response.headers second));
          Oth_abb.Assert.List.length ~expected:1 (CCList.rev !requests);
          Abb.Future.return ()))

(* One cache, two installations: a 404 stored for one installation must not answer the other's
   identical request. *)
let test_404_cache_does_not_span_installations =
  Oth_abb.test
    ~tags:tag
    ~name:"a stored 404 does not answer another installation's identical get"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let requests = ref [] in
      with_server
        ~requests
        [ response ~status_line:"404 Not Found" []; response ~status_line:"404 Not Found" [] ]
        (fun base_url ->
          let cache = cache_404 () in
          let client installation_id =
            Githubc2_abb.create
              ~io:(Githubc2_abb.make_io ~cache ~installation_id ())
              ~base_url
              ~call_timeout:2.0
              (`Token "abc")
          in
          Githubc2_abb.call (client 1) not_found_request
          >>= fun first ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status first);
          Githubc2_abb.call (client 2) not_found_request
          >>= fun second ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status second);
          Oth_abb.Assert.List.length ~expected:2 (CCList.rev !requests);
          Abb.Future.return ()))

(* A stored [`Get] 404 answers only a [`Get]: the same URI through [`Post] dispatches. *)
let test_post_does_not_replay_a_stored_get_404 =
  Oth_abb.test
    ~tags:tag
    ~name:"a post to a stored get's 404 uri dispatches instead of replaying"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let requests = ref [] in
      with_server
        ~requests
        [ response ~status_line:"404 Not Found" []; response ~status_line:"404 Not Found" [] ]
        (fun base_url ->
          let io = Githubc2_abb.make_io ~cache:(cache_404 ()) ~installation_id:7 () in
          let client = Githubc2_abb.create ~io ~base_url ~call_timeout:2.0 (`Token "abc") in
          Githubc2_abb.call client not_found_request
          >>= fun first ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status first);
          Githubc2_abb.call client post_not_found_request
          >>= fun second ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status second);
          Oth_abb.Assert.List.length ~expected:2 (CCList.rev !requests);
          Abb.Future.return ()))

(* A stored 404 answers only its own URI: the same installation's get of another URI dispatches. *)
let test_404_cache_does_not_span_uris =
  Oth_abb.test ~tags:tag ~name:"a stored 404 does not answer a get of another uri" (fun () ->
      let open Abb.Future.Infix_monad in
      let requests = ref [] in
      with_server
        ~requests
        [ response ~status_line:"404 Not Found" []; response ~status_line:"404 Not Found" [] ]
        (fun base_url ->
          let io = Githubc2_abb.make_io ~cache:(cache_404 ()) ~installation_id:7 () in
          let client = Githubc2_abb.create ~io ~base_url ~call_timeout:2.0 (`Token "abc") in
          Githubc2_abb.call client not_found_request
          >>= fun first ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status first);
          Githubc2_abb.call client other_uri_not_found_request
          >>= fun second ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status second);
          Oth_abb.Assert.List.length ~expected:2 (CCList.rev !requests);
          Abb.Future.return ()))

(* A client created without an [io] holds no cache: identical 404 gets both dispatch. *)
let test_uncached_client_dispatches_both_404s =
  Oth_abb.test
    ~tags:tag
    ~name:"a client without an io dispatches both identical 404 gets"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let requests = ref [] in
      with_server
        ~requests
        [ response ~status_line:"404 Not Found" []; response ~status_line:"404 Not Found" [] ]
        (fun base_url ->
          let client = Githubc2_abb.create ~base_url ~call_timeout:2.0 (`Token "abc") in
          Githubc2_abb.call client not_found_request
          >>= fun first ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status first);
          Githubc2_abb.call client not_found_request
          >>= fun second ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status second);
          Oth_abb.Assert.List.length ~expected:2 (CCList.rev !requests);
          Abb.Future.return ()))

(* The query string is part of the key: two queries of one path are two entries, and a repeat of
   one of them revalidates against its own stored validator. *)
let test_query_string_is_part_of_the_key =
  Oth_abb.test ~tags:tag ~name:"two queries of one path are two cache entries" (fun () ->
      let open Abb.Future.Infix_monad in
      let requests = ref [] in
      with_server
        ~requests
        [ response [ ("etag", "e1") ]; response [ ("etag", "e2") ]; response [ ("etag", "e3") ] ]
        (fun base_url ->
          let io = Githubc2_abb.make_io ~cache:(cache_404 ()) ~installation_id:7 () in
          let client = Githubc2_abb.create ~io ~base_url ~call_timeout:2.0 (`Token "abc") in
          Githubc2_abb.call client (query_request "alpha")
          >>= fun first ->
          Oth_abb.Assert.Eq.int ~expected:200 ~actual:(status first);
          Githubc2_abb.call client (query_request "beta")
          >>= fun second ->
          Oth_abb.Assert.Eq.int ~expected:200 ~actual:(status second);
          Githubc2_abb.call client (query_request "alpha")
          >>= fun third ->
          Oth_abb.Assert.Eq.int ~expected:200 ~actual:(status third);
          let sent = CCList.rev !requests in
          Oth_abb.Assert.List.length ~expected:3 sent;
          Oth_abb.Assert.String.doesnt_contain ~haystack:(CCList.nth sent 0) ~needle:"if-none-match";
          Oth_abb.Assert.String.doesnt_contain ~haystack:(CCList.nth sent 1) ~needle:"if-none-match";
          Oth_abb.Assert.String.contains ~haystack:(CCList.nth sent 2) ~needle:"if-none-match: e1";
          Abb.Future.return ()))

(* A 404 outside the probe endpoints is returned and not stored, so the retry loop of a pull
   request reaches GitHub again. *)
let test_unprobed_404_is_not_cached =
  Oth_abb.test ~tags:tag ~name:"a 404 from a pull request probe is not stored" (fun () ->
      let open Abb.Future.Infix_monad in
      let requests = ref [] in
      with_server
        ~requests
        [ response ~status_line:"404 Not Found" []; response ~status_line:"404 Not Found" [] ]
        (fun base_url ->
          let io = Githubc2_abb.make_io ~cache:(cache_404 ()) ~installation_id:7 () in
          let client = Githubc2_abb.create ~io ~base_url ~call_timeout:2.0 (`Token "abc") in
          Githubc2_abb.call client unprobed_not_found_request
          >>= fun first ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status first);
          Githubc2_abb.call client unprobed_not_found_request
          >>= fun second ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status second);
          Oth_abb.Assert.List.length ~expected:2 (CCList.rev !requests);
          Abb.Future.return ()))

let pp_event fmt (layer, kind) =
  Format.fprintf
    fmt
    "%s/%s"
    (match layer with
    | `Etag -> "etag"
    | `Io_404 -> "io_404")
    (match kind with
    | `Hit -> "hit"
    | `Miss -> "miss"
    | `Evict -> "evict")

(* The bundle reports one event per layer a get reaches: the 404 layer misses and passes the
   request to the etag layer, which misses too, and the replay of the stored 404 is a hit of the
   404 layer alone. *)
let test_api_cache_reports_events =
  Oth_abb.test
    ~tags:tag
    ~name:"the cache bundle reports a miss then a hit for a stored 404"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let requests = ref [] in
      let events = ref [] in
      with_server
        ~requests
        [ response ~status_line:"404 Not Found" [] ]
        (fun base_url ->
          let cache =
            Githubc2_abb.Api_cache.create
              ~on_event:(fun event -> events := event :: !events)
              ~capacity_mb:1
              ~capacity_404_kb:1024
              ~ttl_404_seconds:60
              ()
          in
          let io = Githubc2_abb.make_io ~cache ~installation_id:7 () in
          let client = Githubc2_abb.create ~io ~base_url ~call_timeout:2.0 (`Token "abc") in
          Githubc2_abb.call client not_found_request
          >>= fun first ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status first);
          Githubc2_abb.call client not_found_request
          >>= fun second ->
          Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status second);
          Oth_abb.Assert.List.length ~expected:1 (CCList.rev !requests);
          Oth_abb.Assert.Eq.list
            ~eq:( = )
            ~pp:pp_event
            ~expected:[ (`Io_404, `Miss); (`Etag, `Miss); (`Io_404, `Hit) ]
            ~actual:(CCList.rev !events);
          Abb.Future.return ()))

(* The events a client records, most recent first. *)
module Events = struct
  type t =
    | Pause of float
    | Sleep of float

  let make () = ref []

  let pauses events =
    CCList.filter_map
      (function
        | Pause w -> Some w
        | _ -> None)
      !events

  let sleeps events =
    CCList.filter_map
      (function
        | Sleep w -> Some w
        | _ -> None)
      !events
end

(* A sleep that records the pause and returns at once, so a test never waits on a
   wall clock. *)
let recording_sleep events w =
  events := Events.Sleep w :: !events;
  Abb.Future.return ()

(* A warm client built with no pacing argument at all: the ceiling under test is the
   10-second default [Githubc2_abb] pins, not a value this test supplies. *)
let hooked_client ?(log_wait_threshold = CCFloat.max_float) ~events ~sleep ~base_url () =
  Githubc2_abb.create
    ~log_wait_threshold
    ~on_pause:(fun w -> events := Events.Pause w :: !events)
    ~sleep
    ~base_url
    (`Token "abc")

let test_retry_after_above_the_default_ceiling_refuses =
  Oth_abb.test
    ~tags:tag
    ~name:"a retry-after above the default ceiling refuses the next call"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let events = Events.make () in
      with_server
        [ response [ ("retry-after", "11") ] ]
        (fun base_url ->
          let client = hooked_client ~events ~sleep:(recording_sleep events) ~base_url () in
          Githubc2_abb.call client request
          >>= fun _r1 ->
          Githubc2_abb.call client request
          >>= fun r2 ->
          (* The second call refuses before it dispatches: the 11-second wait is
             above the 10-second default ceiling, so no sleep runs, but the
             computed pause still reports to the observer. *)
          Oth_abb.Assert.true_
            (match r2 with
            | Error `Rate_limit_err -> true
            | _ -> false);
          Oth_abb.Assert.Eq.list
            ~eq:CCFloat.equal
            ~pp:(fun fmt w -> Format.fprintf fmt "%0.2f" w)
            ~expected:[]
            ~actual:(Events.sleeps events);
          Oth_abb.Assert.Eq.list
            ~eq:CCFloat.equal
            ~pp:(fun fmt w -> Format.fprintf fmt "%0.2f" w)
            ~expected:[ 11.0 ]
            ~actual:(Events.pauses events);
          Abb.Future.return ()))

let test_retry_after_below_the_default_ceiling_sleeps =
  Oth_abb.test
    ~tags:tag
    ~name:"a retry-after below the default ceiling paces the next call"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let events = Events.make () in
      with_server
        [ response [ ("retry-after", "9") ]; response [] ]
        (fun base_url ->
          let client = hooked_client ~events ~sleep:(recording_sleep events) ~base_url () in
          Githubc2_abb.call client request
          >>= fun _r1 ->
          Githubc2_abb.call client request
          >>= fun r2 ->
          Oth_abb.Assert.true_
            (match r2 with
            | Ok _ -> true
            | _ -> false);
          (* The first response's retry-after reached the pacing state: the second
             call slept its 9 seconds before it dispatched. *)
          Oth_abb.Assert.Eq.list
            ~eq:CCFloat.equal
            ~pp:(fun fmt w -> Format.fprintf fmt "%0.2f" w)
            ~expected:[ 9.0 ]
            ~actual:(Events.sleeps events);
          Abb.Future.return ()))

let test_log_threshold_gates_the_observer =
  Oth_abb.test
    ~tags:tag
    ~name:"the threshold gates the log only; every computed pause reports to the observer"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let events = Events.make () in
      with_server
        [ response [ ("retry-after", "1") ]; response [ ("retry-after", "7") ]; response [] ]
        (fun base_url ->
          let client =
            hooked_client
              ~log_wait_threshold:5.0
              ~events
              ~sleep:(recording_sleep events)
              ~base_url
              ()
          in
          Githubc2_abb.call client request
          >>= fun _r1 ->
          Githubc2_abb.call client request
          >>= fun _r2 ->
          Githubc2_abb.call client request
          >>= fun _r3 ->
          Oth_abb.Assert.Eq.list
            ~eq:CCFloat.equal
            ~pp:(fun fmt w -> Format.fprintf fmt "%0.2f" w)
            ~expected:[ 7.0; 1.0 ]
            ~actual:(Events.pauses events);
          Oth_abb.Assert.Eq.list
            ~eq:CCFloat.equal
            ~pp:(fun fmt w -> Format.fprintf fmt "%0.2f" w)
            ~expected:[ 7.0; 1.0 ]
            ~actual:(Events.sleeps events);
          Abb.Future.return ()))

let test_unreadable_retry_after_refuses_over_the_wire =
  Oth_abb.test
    ~tags:tag
    ~name:"an unreadable retry-after refuses the request over the wire and reports its substitute"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let events = Events.make () in
      let sleep _w = Oth_abb.Assert.false_ "the ceiling path must not sleep" in
      with_server
        [
          response [ ("retry-after", "soon") ];
          response ~status_line:"511 Network Authentication Required" [];
        ]
        (fun base_url ->
          let client = hooked_client ~events ~sleep ~base_url () in
          Githubc2_abb.call client request
          >>= fun _r1 ->
          Githubc2_abb.call client request
          >>= fun r2 ->
          (* [`Rate_limit_err], not the undeclared status the server would have
             answered with: the request never dispatched. *)
          Oth_abb.Assert.true_
            (match r2 with
            | Error `Rate_limit_err -> true
            | _ -> false);
          (* The refused wait is still the substitute the unreadable header bought. *)
          Oth_abb.Assert.Eq.list
            ~eq:CCFloat.equal
            ~pp:(fun fmt w -> Format.fprintf fmt "%0.2f" w)
            ~expected:[ 30.0 ]
            ~actual:(Events.pauses events);
          Abb.Future.return ()))

let () =
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Abb.Future.return (Ok ()))
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () ->
      Oth_abb.serial
        [
          test_create_carries_the_token;
          test_create_accepts_a_supplied_io;
          test_configured_io_sends_the_conditional_request;
          test_configured_io_replays_a_stored_404;
          test_404_cache_does_not_span_installations;
          test_post_does_not_replay_a_stored_get_404;
          test_404_cache_does_not_span_uris;
          test_uncached_client_dispatches_both_404s;
          test_query_string_is_part_of_the_key;
          test_unprobed_404_is_not_cached;
          test_api_cache_reports_events;
          test_call_err_is_the_same_type;
          test_call_dispatches_through_the_wrapped_client;
          test_pacing_arguments_reach_the_instance;
          test_spread_waits_proportionally;
          test_exhausted_budget_waits_until_reset;
          test_reset_already_past_is_a_zero_wait;
          test_retry_after_takes_precedence;
          test_headers_are_case_insensitive;
          test_computed_wait_above_the_ceiling_fails;
          test_cold_start_waits_nothing;
          test_ceiling_refuses_with_rate_limit_exceeded;
          test_unreadable_retry_after_is_a_refusal;
          test_unreadable_retry_after_substitutes_its_magnitude;
          test_fractional_retry_after_is_accepted;
          test_retry_after_above_the_default_ceiling_refuses;
          test_retry_after_below_the_default_ceiling_sleeps;
          test_log_threshold_gates_the_observer;
          test_unreadable_retry_after_refuses_over_the_wire;
        ])

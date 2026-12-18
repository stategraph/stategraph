module Abb = Abb_scheduler_luv
module Oth_abb = Oth_abb.Make (Abb)

let tag = [ "githubc2_wrapper" ]

(* A client that dispatches to nothing reachable: port 1 on the loopback interface refuses
   every connection, so a delegated call fails fast and no test touches the network. *)
let unreachable_base_url = Uri.of_string "http://127.0.0.1:1/"

let test_create_carries_the_token =
  Oth_abb.test ~tags:tag ~name:"create puts the token in the authorization header" (fun () ->
      let client = Githubc2_abb.create (`Token "abc") in
      Oth_abb.Assert.Eq.string
        ~expected:"token abc"
        ~actual:(Openapic_abb.Tests.authorization client);
      let client = Githubc2_abb.create (`Bearer "def") in
      Oth_abb.Assert.Eq.string
        ~expected:"Bearer def"
        ~actual:(Openapic_abb.Tests.authorization client);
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
      | Openapic_abb.Rate_limit ((module R), t) ->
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
      | Openapic_abb.Rate_limit ((module R), t) ->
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

(* The loopback harness below is copied from code/tests/openapic_abb/test.ml, not
   extracted: one deliberate copy keeps the two suites independent while a shared
   helper would tie them to one library. Keep the two copies the same shape. *)

(* A minimal HTTP/1.1 responder on the loopback interface. It hands out the canned
   responses in order, one per connection, and keeps serving until the test is
   done so that a test bug cannot hang the suite. *)
let response ?(status_line = "200 OK") headers =
  let body = "{}" in
  let headers =
    headers
    @ [ ("content-type", "application/json"); ("content-length", "2"); ("connection", "close") ]
  in
  let header_block =
    headers |> CCList.map (fun (k, v) -> Printf.sprintf "%s: %s\r\n" k v) |> CCString.concat ""
  in
  Printf.sprintf "HTTP/1.1 %s\r\n%s\r\n%s" status_line header_block body

let recv_request fd =
  let buf = Buffer.create 1024 in
  let chunk = Bytes.create 4096 in
  let complete () = CCString.mem ~sub:"\r\n\r\n" (Buffer.contents buf) in
  let rec loop () =
    match Unix.recv fd chunk 0 (Bytes.length chunk) [] with
    | n when n > 0 ->
        Buffer.add_subbytes buf chunk 0 n;
        if not (complete ()) then loop ()
    | _ -> ()
  in
  loop ()

let send_all fd s =
  let b = Bytes.of_string s in
  let rec loop off =
    if off >= Bytes.length b then ()
    else
      match Unix.send fd b off (Bytes.length b - off) [] with
      | n when n > 0 -> loop (off + n)
      | _ -> ()
  in
  loop 0

let with_server responses f =
  let sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt sock Unix.SO_REUSEADDR true;
  Unix.bind sock (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen sock 16;
  Unix.set_nonblock sock;
  let port =
    match Unix.getsockname sock with
    | Unix.ADDR_INET (_, port) -> port
    | Unix.ADDR_UNIX _ -> Oth_abb.Assert.false_ "expected an inet socket"
  in
  let count = ref 0 in
  let stopped = ref false in
  let thread =
    Thread.create
      (fun () ->
        while not !stopped do
          match Unix.accept sock with
          | fd, _ -> (
              try
                Unix.clear_nonblock fd;
                recv_request fd;
                let served = !count in
                incr count;
                send_all fd (CCList.nth_opt responses served |> CCOption.get_or ~default:"");
                (try Unix.shutdown fd Unix.SHUTDOWN_ALL with _ -> ());
                Unix.close fd
              with _ -> Unix.close fd)
          | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> Thread.delay 0.005
          | exception _ -> ()
        done)
      ()
  in
  let open Abb.Future.Infix_monad in
  (* The server outlives the whole future chain: the calls dispatch only once the
     scheduler runs it. *)
  f (Uri.of_string (Printf.sprintf "http://127.0.0.1:%d/" port))
  >>= fun result ->
  stopped := true;
  (try Unix.shutdown sock Unix.SHUTDOWN_ALL with _ -> ());
  Unix.close sock;
  Thread.join thread;
  Abb.Future.return result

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

module Abb = Abb_scheduler_select
module Oth_abb = Oth_abb.Make (Abb)
module Fut = Abb.Future
module Akce = Abb_keyed_concurrent_executor.Make (Abb) (CCString) (Abb.Sys)
module Fc = Abb_fc.Make (Fut)

(* These tests exercise the Chan-based keyed concurrent executor against the
   real [Abb_scheduler_select] scheduler. The executor runs its server on a
   separate task, so we cannot synchronously step the scheduler and inspect
   intermediate states the way the old [Abb_fut] tests did. Instead we sequence
   work with rendezvous promises and use [drain_and_destroy] to deterministically
   await completion before asserting. *)

(* Work that simply records that it ran by setting [p]. *)
let record p () = Fut.Promise.set p ()

let test_work_runs =
  Oth_abb.test ~name:"Work enqueued runs" (fun () ->
      let open Fut.Infix_monad in
      let ran = Fut.Promise.create () in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      Akce.enqueue executor ~keys:[ "a" ] (record ran)
      >>= fun res ->
      Oth.Assert.true_ (res = Ok ());
      Akce.drain_and_destroy executor
      >>= fun () ->
      (* drain_and_destroy returns only once all enqueued work has completed. *)
      Oth.Assert.true_ (Fut.state (Fut.Promise.future ran) = `Det ());
      Fut.return ())

let test_non_overlapping_keys =
  Oth_abb.test ~name:"Non overlapping keys both run" (fun () ->
      let open Fut.Infix_monad in
      let ran1 = Fut.Promise.create () in
      let ran2 = Fut.Promise.create () in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      Akce.enqueue executor ~keys:[ "a" ] (record ran1)
      >>= fun res1 ->
      Oth.Assert.true_ (res1 = Ok ());
      Akce.enqueue executor ~keys:[ "b" ] (record ran2)
      >>= fun res2 ->
      Oth.Assert.true_ (res2 = Ok ());
      Akce.drain_and_destroy executor
      >>= fun () ->
      Oth.Assert.true_ (Fut.state (Fut.Promise.future ran1) = `Det ());
      Oth.Assert.true_ (Fut.state (Fut.Promise.future ran2) = `Det ());
      Fut.return ())

let test_overlapping_keys_serialize =
  Oth_abb.test ~name:"Overlapping keys serialize" (fun () ->
      let open Fut.Infix_monad in
      (* Both items share key "a", so the second can only start after the first
         has fully finished. We record start/finish events into a buffer. Even
         though the first item yields (via sleep), the lock on "a" guarantees the
         second cannot interleave, so the recorded order is deterministic. *)
      let events = ref [] in
      let push e = events := e :: !events in
      let work label () =
        push (label ^ "-start");
        Abb.Sys.sleep 0.0
        >>= fun () ->
        push (label ^ "-end");
        Fut.return ()
      in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      Akce.enqueue executor ~keys:[ "a" ] (work "1")
      >>= fun _ ->
      Akce.enqueue executor ~keys:[ "a" ] (work "2")
      >>= fun _ ->
      Akce.drain_and_destroy executor
      >>= fun () ->
      Oth.Assert.true_ (CCList.rev !events = [ "1-start"; "1-end"; "2-start"; "2-end" ]);
      Fut.return ())

let test_drain_waits_for_completion =
  Oth_abb.test ~name:"drain_and_destroy waits for completion" (fun () ->
      let open Fut.Infix_monad in
      (* The work only completes once [gate] is set. We arrange for [gate] to be
         set from within the work itself after a yield, so that [drain_and_destroy]
         genuinely has to wait for in-flight work rather than returning early. *)
      let started = Fut.Promise.create () in
      let finished = Fut.Promise.create () in
      let work () =
        Fut.Promise.set started ()
        >>= fun () -> Abb.Sys.sleep 0.0 >>= fun () -> Fut.Promise.set finished ()
      in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      Akce.enqueue executor ~keys:[ "a" ] work
      >>= fun _ ->
      Akce.drain_and_destroy executor
      >>= fun () ->
      Oth.Assert.true_ (Fut.state (Fut.Promise.future started) = `Det ());
      Oth.Assert.true_ (Fut.state (Fut.Promise.future finished) = `Det ());
      Fut.return ())

let test_empty_key_list =
  Oth_abb.test ~name:"Empty key list works" (fun () ->
      let open Fut.Infix_monad in
      (* Empty key lists do not block on any other key, including other empty key
         lists, so both items can run and both must complete. *)
      let ran1 = Fut.Promise.create () in
      let ran2 = Fut.Promise.create () in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      Akce.enqueue executor ~keys:[] (record ran1)
      >>= fun res1 ->
      Oth.Assert.true_ (res1 = Ok ());
      Akce.enqueue executor ~keys:[] (record ran2)
      >>= fun res2 ->
      Oth.Assert.true_ (res2 = Ok ());
      Akce.drain_and_destroy executor
      >>= fun () ->
      Oth.Assert.true_ (Fut.state (Fut.Promise.future ran1) = `Det ());
      Oth.Assert.true_ (Fut.state (Fut.Promise.future ran2) = `Det ());
      Fut.return ())

let test_enqueue_after_drain_closed =
  Oth_abb.test ~name:"Enqueue after drain is closed" (fun () ->
      let open Fut.Infix_monad in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      Akce.drain_and_destroy executor
      >>= fun () ->
      Akce.enqueue executor ~keys:[ "a" ] (fun () -> Fut.return ())
      >>= fun res ->
      Oth.Assert.true_ (res = Error `Closed);
      Fut.return ())

(* The value the work function answers is the value the caller receives, so a
   job reports what it did through its own enqueue call. *)
let test_answers_the_work_value =
  Oth_abb.test ~name:"Enqueue answers the work's value" (fun () ->
      let open Fut.Infix_monad in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      Akce.enqueue executor ~keys:[ "a" ] (fun () -> Fut.return 42)
      >>= fun res ->
      Oth.Assert.Eq.int ~expected:42 ~actual:(Oth.Assert.ok res);
      Akce.drain_and_destroy executor)

(* The queue is heterogeneous: the answer is typed by the enqueue call that
   asked for it, so one executor runs jobs of different result types. *)
let test_heterogeneous_values =
  Oth_abb.test ~name:"Jobs of different types each get their own value" (fun () ->
      let open Fut.Infix_monad in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      Akce.enqueue executor ~keys:[ "a" ] (fun () -> Fut.return 1)
      >>= fun int_res ->
      Akce.enqueue executor ~keys:[ "b" ] (fun () -> Fut.return "one")
      >>= fun string_res ->
      Oth.Assert.Eq.int ~expected:1 ~actual:(Oth.Assert.ok int_res);
      Oth.Assert.Eq.string ~expected:"one" ~actual:(Oth.Assert.ok string_res);
      Akce.drain_and_destroy executor)

(* A work function that raises fails the caller's future, and the executor
   survives it: the task's keys are released and a later task runs. *)
let test_raising_work_fails_the_caller =
  Oth_abb.test ~name:"A raising work function fails the caller's future" (fun () ->
      let open Fut.Infix_monad in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      Fut.await (Akce.enqueue executor ~keys:[ "a" ] (fun () -> failwith "boom"))
      >>= fun state ->
      (match state with
      | `Exn (exn, _) -> (
          match exn with
          | Failure msg -> Oth.Assert.Eq.string ~expected:"boom" ~actual:msg
          | exn -> Oth.Assert.false_ (Printexc.to_string exn))
      | `Det _ -> Oth.Assert.false_ "the raising work function did not fail the caller's future"
      | `Aborted -> Oth.Assert.false_ "the caller's future was aborted rather than failed");
      Akce.enqueue executor ~keys:[ "a" ] (fun () -> Fut.return 7)
      >>= fun res ->
      Oth.Assert.Eq.int ~expected:7 ~actual:(Oth.Assert.ok res);
      Akce.drain_and_destroy executor)

(* The accept-time shape: the outer future is determined as soon as the enqueue starts, so a
   caller that does not join holds no queue slot open. The inner future holds the work's outcome,
   and {!test_answers_the_work_value} pins the value that outcome carries. *)
let test_enqueue_prime_accepts_before_the_work_finishes =
  Oth_abb.test ~name:"enqueue' determines the outer future before the work finishes" (fun () ->
      let open Fut.Infix_monad in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      let release = Fut.Promise.create () in
      let accepted = Akce.enqueue' executor ~keys:[ "a" ] (fun () -> Fut.Promise.future release) in
      Fut.await accepted
      >>= fun state ->
      (match state with
      | `Det inner ->
          Oth.Assert.true_
            ~fail_msg:"the work must not have finished before the promise is released"
            (Fut.state inner = `Undet)
      | `Aborted -> Oth.Assert.false_ "the accept future was aborted"
      | `Exn (exn, _) -> Oth.Assert.false_ (Printexc.to_string exn));
      (* The work the caller never joined still runs to completion under the drain. *)
      Fut.Promise.set release 7 >>= fun () -> Akce.drain_and_destroy executor)

(* Every hook of the logger fires once for one task, with that task's keys. The
   sleep before the drain lets the server process the task's completion in its
   own loop, so the gauge reports the count falling back to zero. *)
let test_logger_reports_the_work =
  Oth_abb.test ~name:"Every logger hook fires for one task" (fun () ->
      let open Fut.Infix_monad in
      let enqueued = ref [] in
      let exec_tasks = ref [] in
      let complete_tasks = ref [] in
      let work_dones = ref [] in
      let queue_times = ref [] in
      let running = ref [] in
      let logger =
        {
          Akce.Logger.exec_task = (fun keys -> exec_tasks := keys :: !exec_tasks);
          complete_task = (fun keys -> complete_tasks := keys :: !complete_tasks);
          work_done = (fun keys -> work_dones := keys :: !work_dones);
          running_tasks = (fun count -> running := count :: !running);
          enqueue = (fun keys -> enqueued := keys :: !enqueued);
          queue_time = (fun time -> queue_times := time :: !queue_times);
        }
      in
      Akce.create ~logger ~slots:10 ()
      >>= fun executor ->
      Akce.enqueue executor ~keys:[ "a"; "b" ] (fun () -> Fut.return ())
      >>= fun res ->
      Oth.Assert.ok res;
      Abb.Sys.sleep 0.01
      >>= fun () ->
      Akce.drain_and_destroy executor
      >>= fun () ->
      let expected_keys = [ "a"; "b" ] in
      let assert_keys hook reported =
        Oth.Assert.true_
          ~fail_msg:(hook ^ " did not report the task's keys once")
          (CCList.rev reported = [ expected_keys ])
      in
      assert_keys "enqueue" !enqueued;
      assert_keys "exec_task" !exec_tasks;
      assert_keys "complete_task" !complete_tasks;
      assert_keys "work_done" !work_dones;
      Oth.Assert.List.length ~expected:1 !queue_times;
      Oth.Assert.List.all
        ~pp:Format.pp_print_float
        (fun queue_time -> 0.0 <= queue_time)
        !queue_times;
      Oth.Assert.Eq.list
        ~eq:CCInt.equal
        ~pp:Format.pp_print_int
        ~expected:[ 1; 0 ]
        ~actual:(CCList.rev !running);
      Fut.return ())

(* A task the caller accepted before the drain flips [draining] still runs: its
   [Msg.Enqueue] may reach the server after the parked [Msg.Drain], and the drain
   waits for it instead of dropping it. *)
let test_drain_honors_a_late_enqueue =
  Oth_abb.test ~name:"A drain honors a late enqueue" (fun () ->
      let open Fut.Infix_monad in
      let started = Fut.Promise.create () in
      let release = Fut.Promise.create () in
      let ran = ref false in
      (* Gated work holds a slot until [release] is set, so the executor is busy
         when the late task is enqueued. *)
      let gated () = Fut.Promise.set started () >>= fun () -> Fut.Promise.future release in
      let late () =
        ran := true;
        Fut.return "late"
      in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      Fut.fork (Akce.enqueue executor ~keys:[ "a" ] gated)
      >>= fun in_flight ->
      Fut.Promise.future started
      >>= fun () ->
      (* The flag read precedes the drain call, so this task is accepted. *)
      Fut.fork (Akce.enqueue executor ~keys:[ "b" ] late)
      >>= fun late_answer ->
      Fut.fork (Akce.drain_and_destroy executor)
      >>= fun drain ->
      Abb.Sys.sleep 0.0
      >>= fun () ->
      Fut.Promise.set release ()
      >>= fun () ->
      Fc.timeout ~timeout:(Abb.Sys.sleep 5.0) drain
      >>= fun drain_result ->
      Oth.Assert.true_
        ~fail_msg:"drain_and_destroy did not answer with the late task in play"
        (drain_result = `Ok ());
      Fc.timeout ~timeout:(Abb.Sys.sleep 5.0) late_answer
      >>= fun late_result ->
      (match late_result with
      | `Ok answer -> Oth.Assert.Eq.string ~expected:"late" ~actual:(Oth.Assert.ok answer)
      | `Timeout -> Oth.Assert.false_ "the late enqueue never answered");
      Oth.Assert.true_ ~fail_msg:"the late work did not run" !ran;
      Fc.timeout ~timeout:(Abb.Sys.sleep 5.0) in_flight
      >>= fun in_flight_result ->
      Oth.Assert.true_
        ~fail_msg:"the in-flight work did not complete"
        (match in_flight_result with
        | `Ok (Ok ()) -> true
        | `Ok (Error `Closed) | `Timeout -> false);
      Fut.return ())

(* A [destroy] while a drain is parked settles the parked drain rather than
   crashing the server task: the parked recv sees the closed channel and answers
   every drain request it collected. *)
let test_destroy_releases_a_parked_drain =
  Oth_abb.test ~name:"Destroy releases a parked drain" (fun () ->
      let open Fut.Infix_monad in
      let started = Fut.Promise.create () in
      let release = Fut.Promise.create () in
      let gated () = Fut.Promise.set started () >>= fun () -> Fut.Promise.future release in
      Akce.create ~slots:10 ()
      >>= fun executor ->
      Fut.fork (Akce.enqueue executor ~keys:[ "a" ] gated)
      >>= fun in_flight ->
      Fut.Promise.future started
      >>= fun () ->
      Fut.fork (Akce.drain_and_destroy executor)
      >>= fun drain ->
      (* Let the drain park on its recv before the channel closes. *)
      Abb.Sys.sleep 0.0
      >>= fun () ->
      Akce.destroy executor;
      (* The completion of the in-flight work now races a closed channel. *)
      Fut.Promise.set release ()
      >>= fun () ->
      Fc.timeout ~timeout:(Abb.Sys.sleep 5.0) drain
      >>= fun drain_result ->
      Oth.Assert.true_ ~fail_msg:"destroy did not release the parked drain" (drain_result = `Ok ());
      Fc.timeout ~timeout:(Abb.Sys.sleep 5.0) in_flight
      >>= fun in_flight_result ->
      Oth.Assert.true_
        ~fail_msg:"the in-flight work did not settle after its release"
        (match in_flight_result with
        | `Ok (Ok ()) -> true
        | `Ok (Error `Closed) | `Timeout -> false);
      Fut.return ())

(* A task a pass cannot dispatch is retried ahead of the tasks that pass did not
   reach, so its place in the queue is kept. With two slots, [A] holds key "a",
   [B] overlaps it and is deferred, [C] runs past it, and [D] and [E] arrive
   while both slots are full. *)
let test_deferred_task_keeps_its_place =
  Oth_abb.test ~name:"A deferred task keeps its place in the queue" (fun () ->
      let open Fut.Infix_monad in
      let starts = ref [] in
      (* Every job records its start and then holds its slot until it is
         released, so the order the executor starts the jobs in is observable. *)
      let job label =
        let started = Fut.Promise.create () in
        let release = Fut.Promise.create () in
        let run () =
          starts := label :: !starts;
          Fut.Promise.set started () >>= fun () -> Fut.Promise.future release
        in
        (started, release, run)
      in
      let started_a, release_a, job_a = job "A" in
      let _, release_b, job_b = job "B" in
      let started_c, release_c, job_c = job "C" in
      let _, release_d, job_d = job "D" in
      let _, release_e, job_e = job "E" in
      Akce.create ~slots:2 ()
      >>= fun executor ->
      let submit keys run = Fut.fork (Akce.enqueue executor ~keys run) in
      let settle label pending =
        Fc.timeout ~timeout:(Abb.Sys.sleep 5.0) pending
        >>= fun result ->
        (match result with
        | `Ok (Ok ()) -> ()
        | `Ok (Error `Closed) -> Oth.Assert.false_ (label ^ " did not reach the executor")
        | `Timeout -> Oth.Assert.false_ (label ^ " never completed"));
        Fut.return ()
      in
      submit [ "a" ] job_a
      >>= fun pending_a ->
      Fut.Promise.future started_a
      >>= fun () ->
      submit [ "a"; "b" ] job_b
      >>= fun pending_b ->
      submit [ "c" ] job_c
      >>= fun pending_c ->
      Fut.Promise.future started_c
      >>= fun () ->
      (* Both slots are taken, so [D] and [E] queue behind the deferred [B]. *)
      submit [ "d" ] job_d
      >>= fun pending_d ->
      submit [ "e" ] job_e
      >>= fun pending_e ->
      Fut.Promise.set release_c ()
      >>= fun () ->
      settle "C" pending_c
      >>= fun () ->
      Abb.Sys.sleep 0.0
      >>= fun () ->
      Fut.Promise.set release_a ()
      >>= fun () ->
      settle "A" pending_a
      >>= fun () ->
      Abb.Sys.sleep 0.0
      >>= fun () ->
      Fut.Promise.set release_d ()
      >>= fun () ->
      settle "D" pending_d
      >>= fun () ->
      Abb.Sys.sleep 0.0
      >>= fun () ->
      Fut.Promise.set release_e ()
      >>= fun () ->
      settle "E" pending_e
      >>= fun () ->
      Fut.Promise.set release_b ()
      >>= fun () ->
      settle "B" pending_b
      >>= fun () ->
      Oth.Assert.Eq.list
        ~eq:CCString.equal
        ~pp:Format.pp_print_string
        ~expected:[ "A"; "C"; "D"; "B"; "E" ]
        ~actual:(CCList.rev !starts);
      Fut.return ())

let () =
  Random.self_init ();
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Abb.Future.return (Ok ()))
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () ->
      Oth_abb.(
        serial
          [
            test_work_runs;
            test_non_overlapping_keys;
            test_overlapping_keys_serialize;
            test_drain_waits_for_completion;
            test_empty_key_list;
            test_enqueue_after_drain_closed;
            test_answers_the_work_value;
            test_heterogeneous_values;
            test_raising_work_fails_the_caller;
            test_enqueue_prime_accepts_before_the_work_finishes;
            test_logger_reports_the_work;
            test_drain_honors_a_late_enqueue;
            test_destroy_releases_a_parked_drain;
            test_deferred_task_keeps_its_place;
          ]))

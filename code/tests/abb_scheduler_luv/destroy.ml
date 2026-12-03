(* Teardown of the children the luv scheduler has started.

   [destroy_el] signals every live child, escalates to [SIGKILL] for one that ignores [SIGTERM], and
   settles the exit-code promise of a child that never reported. Without that settle,
   [Process.exit_code] answers [None] for the life of the process and [Process.wait] never
   determines. These cases pin both halves, and that a child which already reported keeps its own
   code.

   Every case drives the scheduler by hand — [Scheduler.run], then [Scheduler.destroy] — because the
   half under test runs after [run] has returned. [Oth_abb.test], which [fd_safety.ml] and
   [spawn_mask.ml] use, creates and destroys its own scheduler and cannot. *)
module Abb = Abb_scheduler_luv

let tags = [ "destroy" ]

(* The budget the teardown gives a child, small so the case that must wait out the grace does not
   slow the suite. *)
let teardown_grace = 0.2

(* A child that ignores SIGTERM, so only the escalation ends it. [exec] keeps it one process: an
   ignored disposition survives [exec], and a forked [sleep] would outlive the [SIGKILL] as an
   orphan. It prints one line once the trap is installed, so the test never signals a child that has
   not got there yet. *)
let ignoring_child = "trap '' TERM; echo ready; exec sleep 300"

(* A child that exits with a code of its own once its stdin closes. The case closes it after
   [Scheduler.run] has returned, so no loop runs when the child exits and only the teardown can reap
   it. *)
let exiting_child = "read line; exit 7"

(* The state of a future [Scheduler.run] has finished, as an assertion. *)
let assert_determined = function
  | `Det () -> ()
  | `Aborted -> Oth.Assert.false_ "the future was aborted"
  | `Exn (exn, _) -> raise exn

let test_a_sigterm_ignoring_child_is_killed =
  Oth.test
    ~tags
    ~desc:"a child that ignores SIGTERM is killed at teardown, with a budget between the signals"
    ~name:"a child that ignores SIGTERM is killed at teardown and its exit code is settled"
    (fun _ ->
      let sched = Abb.Scheduler.create ~thread_pool_size:2 ~teardown_grace () in
      let child = ref None in
      let ready = ref None in
      let _, state =
        Abb.Scheduler.run sched (fun () ->
            let open Abb.Future.Infix_monad in
            let r, w = Unix.pipe ~cloexec:true () in
            let process =
              Abb_intf.Process.
                { exec_name = "sh"; args = [ "sh"; "-c"; ignoring_child ]; env = None; cwd = None }
            in
            Abb.Process.spawn ~stdin:Unix.stdin ~stdout:w ~stderr:w process
            >>| function
            | Error _ ->
                Unix.close r;
                Unix.close w
            | Ok handle ->
                Unix.close w;
                child := Some handle;
                ready := Some r)
      in
      assert_determined state;
      let handle = Oth.Assert.some ~fail_msg:"the child must start" !child in
      (* The child says when its trap is installed. A fixed sleep would race a loaded machine and let
         the first signal end it, which is the failure this case exists to catch. [select] bounds
         the wait: a child that never speaks must fail the case, not hang the suite. *)
      (match !ready with
      | None -> Oth.Assert.false_ "the child must start"
      | Some r ->
          let channel = Unix.in_channel_of_descr r in
          let line =
            Fun.protect
              ~finally:(fun () -> close_in_noerr channel)
              (fun () ->
                match Unix.select [ r ] [] [] 30.0 with
                | [ _ ], _, _ -> input_line channel
                | _ -> Oth.Assert.false_ "the child must print its readiness line")
          in
          Oth.Assert.Eq.string ~expected:"ready" ~actual:line);
      Abb.Scheduler.destroy sched;
      match Abb.Future.state (Abb.Process.wait handle) with
      | `Det (Abb_intf.Process.Exit_code.Signaled Abb_intf.Process.Signal.SIGKILL) -> ()
      | `Det code ->
          Oth.Assert.false_
            ("the teardown escalation must report Signaled SIGKILL, got "
            ^ Abb_intf.Process.Exit_code.show code)
      | `Undet -> Oth.Assert.false_ "the exit-code promise must be settled by the teardown"
      | `Aborted -> Oth.Assert.false_ "the exit-code promise was aborted"
      | `Exn _ -> Oth.Assert.false_ "the exit-code promise holds an exception")

(* The other half of the same invariant: a child that reported keeps its code. [Future.Promise.set]
   ignores a promise that is already determined, so the teardown settle cannot overwrite it. *)
let test_a_reported_exit_code_survives_the_teardown =
  Oth.test
    ~tags
    ~desc:"the teardown settle cannot overwrite an exit code the child already reported"
    ~name:"a child that reported its exit code keeps it through the teardown"
    (fun _ ->
      let sched = Abb.Scheduler.create ~thread_pool_size:2 ~teardown_grace () in
      let child = ref None in
      let reported = ref None in
      let _, state =
        Abb.Scheduler.run sched (fun () ->
            let open Abb.Future.Infix_monad in
            let r, w = Unix.pipe ~cloexec:true () in
            let process =
              Abb_intf.Process.
                { exec_name = "sh"; args = [ "sh"; "-c"; "exit 0" ]; env = None; cwd = None }
            in
            Abb.Process.spawn ~stdin:Unix.stdin ~stdout:w ~stderr:w process
            >>= function
            | Error _ ->
                Unix.close r;
                Unix.close w;
                Abb.Future.return ()
            | Ok handle ->
                Unix.close r;
                Unix.close w;
                child := Some handle;
                Abb.Process.wait handle >>| fun exit_code -> reported := Some exit_code)
      in
      assert_determined state;
      let handle = Oth.Assert.some ~fail_msg:"the child must start" !child in
      (match !reported with
      | Some code -> Oth_abb.Assert.Exit_code.zero ~fail_msg:"the child must exit 0" code
      | None -> Oth.Assert.false_ "the child must be waited for");
      Abb.Scheduler.destroy sched;
      match Abb.Future.state (Abb.Process.wait handle) with
      | `Det (Abb_intf.Process.Exit_code.Exited 0) -> ()
      | `Det _ -> Oth.Assert.false_ "a reported exit code must survive the teardown"
      | `Undet | `Aborted | `Exn _ -> Oth.Assert.false_ "the promise must stay determined")

let test_a_spent_budget_still_reaps_a_reported_child =
  Oth.test
    ~tags
    ~desc:
      "a teardown whose SIGTERM budget is already spent still reaps a child that reported its own \
       exit code"
    ~name:"a spent teardown budget settles the code the child reached, not SIGKILL"
    (fun _ ->
      let sched = Abb.Scheduler.create ~thread_pool_size:2 ~teardown_grace:0.0 () in
      let child = ref None in
      let _, state =
        Abb.Scheduler.run sched (fun () ->
            let open Abb.Future.Infix_monad in
            let stdin_r, stdin_w = Unix.pipe ~cloexec:true () in
            let out_r, out_w = Unix.pipe ~cloexec:true () in
            let process =
              Abb_intf.Process.
                { exec_name = "sh"; args = [ "sh"; "-c"; exiting_child ]; env = None; cwd = None }
            in
            Abb.Process.spawn ~stdin:stdin_r ~stdout:out_w ~stderr:out_w process
            >>| fun result ->
            Unix.close stdin_r;
            Unix.close out_w;
            match result with
            | Error _ ->
                Unix.close stdin_w;
                Unix.close out_r
            | Ok handle -> child := Some (handle, stdin_w, out_r))
      in
      assert_determined state;
      let handle, stdin_w, out_r = Oth.Assert.some ~fail_msg:"the child must start" !child in
      (* The child exits once its stdin closes. Its output ends when it has exited, and its exit code
         is then settled: the [SIGTERM] and the [SIGKILL] of the teardown cannot change it. [select]
         bounds the wait: a child that never exits must fail the case, not hang the suite. *)
      Unix.close stdin_w;
      Fun.protect
        ~finally:(fun () -> Unix.close out_r)
        (fun () ->
          let buf = Bytes.create 64 in
          let rec read_to_end () =
            match Unix.select [ out_r ] [] [] 30.0 with
            | [ _ ], _, _ -> if Unix.read out_r buf 0 (Bytes.length buf) > 0 then read_to_end ()
            | _ -> Oth.Assert.false_ "the child must exit"
          in
          read_to_end ());
      Abb.Scheduler.destroy sched;
      (* The child exited 7 before the teardown signalled it. A teardown whose spent budget never ran
         the loop would answer [SIGKILL] for it. *)
      match Abb.Future.state (Abb.Process.wait handle) with
      | `Det (Abb_intf.Process.Exit_code.Exited 7) -> ()
      | `Det code ->
          Oth.Assert.false_
            ("the teardown must report the code the child reached, Exited 7, got "
            ^ Abb_intf.Process.Exit_code.show code)
      | `Undet -> Oth.Assert.false_ "the exit-code promise must be settled by the teardown"
      | `Aborted -> Oth.Assert.false_ "the exit-code promise was aborted"
      | `Exn _ -> Oth.Assert.false_ "the exit-code promise holds an exception")

(* How many times [test_a_spent_budget_still_reaps_a_reported_child] runs, once unless
   [DESTROY_SPENT_BUDGET_RUNS] says otherwise. A large count checks that the case does not depend on
   timing: [DESTROY_SPENT_BUDGET_RUNS=1000] must pass on macOS as on Linux. *)
let spent_budget_runs =
  CCOption.value
    ~default:1
    (CCOption.bind (Sys.getenv_opt "DESTROY_SPENT_BUDGET_RUNS") int_of_string_opt)

let tests =
  Oth.serial
    [
      test_a_sigterm_ignoring_child_is_killed;
      test_a_reported_exit_code_survives_the_teardown;
      Oth.loop spent_budget_runs test_a_spent_budget_still_reaps_a_reported_child;
    ]

let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> tests)

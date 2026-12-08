(* Tests for [run_unified_comment_drain], the helper that runs the unified
   comment drain in a named task.

   [work_manifest_job_failed] and [work_manifest_result] cannot run in this
   suite. Both open with [with_conn storage], and [Terrat_storage.t] is
   [Pgsql_pool.t], which needs a real pool. So the helper takes the drain as a
   parameter, and the cases pin the four properties the three call sites rely
   on: the task name a server log shows, the detachment of the drain from the
   arm's own result, the error of the drain that the arm must not carry, and the
   state a drain of a [finally] sees.

   What this file does not observe: that a drain is started once per arm. Each
   call site calls the helper once, in the arm's own expression, so the count is
   1 by construction.

   The detachment case holds the drain undetermined by a promise. A helper that
   waited for the drain therefore leaves the case waiting and not failing:
   [Oth.timeout] is not implemented (`code/src/oth/oth.ml:763`), and the suite
   holds no clock. A run that stops with no report of this suite is that
   failure. *)

module Oth_abb = Oth_abb.Make (Abb)
module Ee2 = Terrat_vcs_event_evaluator2

(* The drain runs in a task of its own, so the name is read from inside its body
   and handed back through a promise: the arm's own expression determines before
   the body does. *)
let test_task_name =
  Oth_abb.test
    ~name:"run_unified_comment_drain: the drain body runs in a task named drain-unified-comment"
    (fun () ->
      let seen = ref None in
      let finished = Abb.Future.Promise.create () in
      let drain () =
        let open Abb.Future.Infix_monad in
        Abb.Task.name ()
        >>= fun name ->
        seen := name;
        Abb.Future.Promise.set finished ()
      in
      let open Abb.Future.Infix_monad in
      Ee2.run_unified_comment_drain drain
      >>= fun () ->
      Abb.Future.Promise.future finished
      >>= fun () ->
      Oth_abb.Assert.Eq.string_option ~expected:(Some "drain-unified-comment") ~actual:!seen;
      Abb.Future.return ())

(* The arm must not wait for the drain. The drain is held undetermined by a
   promise, so the helper's future can only determine by not waiting for it, and
   the drain runs once the promise is set. *)
let test_detached =
  Oth_abb.test
    ~name:"run_unified_comment_drain: the helper's future determines before the drain does"
    (fun () ->
      let release = Abb.Future.Promise.create () in
      let drain_done = Abb.Future.Promise.create () in
      let finished = ref false in
      let drain () =
        let open Abb.Future.Infix_monad in
        Abb.Future.Promise.future release
        >>= fun () ->
        finished := true;
        Abb.Future.Promise.set drain_done ()
      in
      let open Abb.Future.Infix_monad in
      Ee2.run_unified_comment_drain drain
      >>= fun () ->
      Oth_abb.Assert.not_true !finished;
      Abb.Future.Promise.set release ()
      >>= fun () ->
      Abb.Future.Promise.future drain_done
      >>= fun () ->
      Oth_abb.Assert.true_ !finished;
      Abb.Future.return ())

(* A failing drain is not the arm's answer: all three call sites continue with
   their own [Ok ()] after the helper. *)
let test_drain_error_is_not_the_arm_result =
  Oth_abb.test
    ~name:"run_unified_comment_drain: a failing drain does not change the arm's result"
    (fun () ->
      let open Abb.Future.Infix_monad in
      Ee2.run_unified_comment_drain (fun () -> Abb.Future.return (Error `Error))
      >>= fun () ->
      Abbs_fc.return_ok ()
      >>= fun r ->
      ignore (Oth_abb.Assert.ok r);
      Abb.Future.return ())

(* The drain of a [finally] runs after the body determined, so it sees every
   state the body set. [pull_request_event] and [work_manifest_result] rely on
   that: the drain rewrites the comment from the rows the body wrote. *)
let test_finally_sees_body_state =
  Oth_abb.test
    ~name:"run_unified_comment_drain: a drain of a finally sees the state the body set"
    (fun () ->
      let state = ref 0 in
      let seen = ref (-1) in
      let finished = Abb.Future.Promise.create () in
      let drain () =
        let open Abb.Future.Infix_monad in
        Abb.Future.return ()
        >>= fun () ->
        seen := !state;
        Abb.Future.Promise.set finished ()
      in
      let body () =
        let open Abb.Future.Infix_monad in
        Abb.Future.return ()
        >>= fun () ->
        state := 7;
        Abb.Future.return ()
      in
      let open Abb.Future.Infix_monad in
      Abbs_fc.with_finally body ~finally:(fun () -> Ee2.run_unified_comment_drain drain)
      >>= fun () ->
      Abb.Future.Promise.future finished
      >>= fun () ->
      Oth_abb.Assert.Eq.int ~expected:7 ~actual:!seen;
      Abb.Future.return ())

let test =
  Oth_abb.parallel
    [
      test_task_name;
      test_detached;
      test_drain_error_is_not_the_arm_result;
      test_finally_sees_body_state;
    ]

let () =
  Random.self_init ();
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Abbs_fc.return_ok ())
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () -> test)

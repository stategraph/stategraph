module Batch = Terrat_vcs_event_evaluator2_batch
module Comment_resolve = Terrat_vcs_event_evaluator2_comment_resolve
module Compute_node = Terrat_vcs_event_evaluator2_compute_node
module Work_set = Terrat_vcs_event_evaluator2_work_set
module Staleness = Terrat_vcs_event_evaluator2_staleness
module Repo_tree_gate = Terrat_vcs_event_evaluator2_repo_tree_gate
module Force_fail = Terrat_vcs_event_evaluator2_force_fail
module Publish_failure = Terrat_vcs_event_evaluator2_publish_failure
module Ee2_fc = Terrat_vcs_event_evaluator2_fc
module Fc = Abbs_fc
module Irm = Fc.Infix_result_monad
module Merge_steps = Terrat_vcs_event_evaluator2_merge_steps
module Status_checks = Terrat_vcs_event_evaluator2_status_checks
module Tjc = Terrat_job_context
module Exec = Abb_bounded_suspendable_executor.Make (Abb) (CCString)

module Queue_time_histogram = Prmths.Histogram (struct
  let spec = Prmths.Histogram_spec.of_list [ 0.01; 0.1; 0.25; 0.5; 1.0; 2.5; 5.0; 7.5; 10.0; 15.0 ]
end)

module Metrics = struct
  let namespace = "terrat"
  let subsystem = "vcs_event_evaluator2"

  let tasks_concurrent =
    let help = "Number of tasks running right now" in
    Prmths.Gauge.v ~help ~namespace ~subsystem "tasks_concurrent"

  let tasks_suspended =
    let help = "Number of tasks suspended right now" in
    Prmths.Gauge.v ~help ~namespace ~subsystem "tasks_suspended"

  let tasks_concurrent_max =
    let help = "Maximum number of concurrent tasks running" in
    Prmths.Gauge.v ~help ~namespace ~subsystem "tasks_concurrent_max"

  let queue_time =
    let help = "Time spent waiting in the task queue" in
    Queue_time_histogram.v ~help ~namespace ~subsystem "queue_time"
end

module Exec_logger = struct
  let tasks_concurrent_max = ref 0

  (* let logger = *)
  (*   { *)
  (*     Exec.Logger.exec_task = *)
  (*       (fun path -> Logs.info (fun m -> m "EXEC : [%s]" (CCString.concat ", " path))); *)
  (*     complete_task = *)
  (*       (fun path -> Logs.info (fun m -> m "COMPLETE : [%s]" (CCString.concat ", " path))); *)
  (*     work_done = *)
  (*       (fun path -> Logs.info (fun m -> m "WORK_DONE : [%s]" (CCString.concat ", " path))); *)
  (*     running_tasks = *)
  (*       (fun count -> *)
  (*         if !tasks_concurrent_max < count then ( *)
  (*           tasks_concurrent_max := count; *)
  (*           Prmths.Gauge.set Metrics.tasks_concurrent_max (CCFloat.of_int count)); *)
  (*         Prmths.Gauge.set Metrics.tasks_concurrent (CCFloat.of_int count); *)
  (*         Logs.info (fun m -> m "RUNNING : %d" count)); *)
  (*     suspended_tasks = *)
  (*       (fun count tasks -> *)
  (*         Prmths.Gauge.set Metrics.tasks_suspended (CCFloat.of_int count); *)
  (*         Logs.info (fun m -> m "SUSPENDED : %d" count); *)
  (*         Iter.iter *)
  (*           (fun task -> Logs.info (fun m -> m "SUSPENDED : %s" (CCString.concat ", " task))) *)
  (*           tasks); *)
  (*     suspend_task = *)
  (*       (fun name -> Logs.info (fun m -> m "SUSPEND : [%s]" (CCString.concat ", " name))); *)
  (*     unsuspend_task = *)
  (*       (fun name -> Logs.info (fun m -> m "UNSUSPEND : [%s]" (CCString.concat ", " name))); *)
  (*     enqueue = (fun path -> Logs.info (fun m -> m "ENQUEUE : [%s]" (CCString.concat ", " path))); *)
  (*   } *)

  let metrics =
    {
      Exec.Logger.exec_task = CCFun.const ();
      complete_task = CCFun.const ();
      work_done = (fun _ -> Prmths.Gauge.dec_one Metrics.tasks_concurrent);
      running_tasks =
        (fun count ->
          if !tasks_concurrent_max < count then (
            tasks_concurrent_max := count;
            Prmths.Gauge.set Metrics.tasks_concurrent_max (CCFloat.of_int count));
          Prmths.Gauge.set Metrics.tasks_concurrent (CCFloat.of_int count));
      suspended_tasks =
        (fun count _ -> Prmths.Gauge.set Metrics.tasks_suspended (CCFloat.of_int count));
      suspend_task = CCFun.const ();
      unsuspend_task = CCFun.const ();
      enqueue = CCFun.const ();
      queue_time = Queue_time_histogram.observe Metrics.queue_time;
    }
end

let create_exec ~slots () = Exec.create ~logger:Exec_logger.metrics ~slots ()

(* A settled work manifest frees a slot of its job, and nothing else starts the
   next work manifest of that job.  So the drain runs the dispatcher after the
   body.  It runs in its own task and is ignored, because the arm's own result
   must not wait for it and must not carry its error. *)
let wake_pending_compute ~drain body =
  Fc.with_finally body ~finally:(fun () ->
      Fc.ignore @@ Abb.Task.run ~name:"wake-pending-compute" (fun () -> drain ()))

(* The unified comment drain rewrites one comment from stored state, so it runs
   in a task of its own.  Its outcome is ignored, because the arm's own result
   must not wait for the drain and must not carry its error.  The name is given
   here once, so every drain shows under the same line in a server log. *)
let run_unified_comment_drain drain = Fc.ignore @@ Abb.Task.run ~name:"drain-unified-comment" drain

module Make (S : Terrat_vcs_provider2.S) = struct
  let src = Logs.Src.create ("vcs_event_evaluator2." ^ S.name)

  module Logs = (val Logs.src_log src : Logs.LOG)
  module Keys = Terrat_vcs_event_evaluator2_targets.Make (S)
  module Hmap = Keys.Hmap
  module Builder = Terrat_vcs_event_evaluator2_builder.Make (S)
  module Tasks = Terrat_vcs_event_evaluator2_tasks.Make (S) (Keys)
  module Tasks_base = Terrat_vcs_event_evaluator2_tasks_base.Make (S) (Keys)
  module Tasks_pr = Terrat_vcs_event_evaluator2_tasks_pr.Make (S) (Keys)
  module Tasks_branch = Terrat_vcs_event_evaluator2_tasks_branch.Make (S) (Keys)

  type err = Builder.err

  module Pull_request_event = Keys.Pull_request_event

  (* The default set of tasks *)
  let tasks = Tasks.default_tasks ()

  let with_conn storage ~f =
    (* If executing fails for any reason, then destroy the connection.  This is
       kind of a belts-and-suspends situation but there could still be work
       executing in the build system because one part threw an exception but
       another hasn't finished it's work and we return early because of the
       exception.  So for now, on failure, we just kill the connection. *)
    Pgsql_pool.with_conn storage ~f:(fun db ->
        Fc.on_failure (fun () -> f db) ~failure:(fun () -> Pgsql_io.destroy db))

  (* Because it's just simpler to work with, we have builds return a [result],
     that way we already have a monad that can short circuit when we do not want
     to continue.  But not all [Error] branches are actually errors. But if we
     return [Error] in a [tx], it gets rolledback.  So this function turns those
     [Error] branches tat are not actually errors into [Ok] branches. *)
  let tx_safe ~request_id build =
    let open Abb.Future.Infix_monad in
    build
    >>= function
    | Ok v -> Abbs_fc.return_ok (`Ok v)
    | Error (`Suspend_eval _ as err) ->
        Logs.info (fun m -> m "%s : %a" request_id Builder.pp_err err);
        Abbs_fc.return_ok err
    | Error (`Noop as err) ->
        (* A Noop isn't an error, it just means tehre is nothing to do *)
        Logs.info (fun m -> m "%s : %a" request_id Builder.pp_err err);
        Abbs_fc.return_ok `Noop
    | Error (`Rerun _ as err) ->
        (* A Rerun isn't an error either.  It has to become an [Ok] here or the
           [tx] rolls back the very write the evaluation asked to commit, and
           then the next pass finds nothing and asks again, forever. *)
        Logs.info (fun m -> m "%s : %a" request_id Builder.pp_err err);
        Abbs_fc.return_ok err
    | Error #err as err -> Abb.Future.return err

  let log_err ~request_id fut =
    Abb.Future.await_bind
      (function
        | `Det (Ok ret) -> Abbs_fc.return_ok ret
        | `Det (Error (`Suspend_eval _) as err) -> Abb.Future.return err
        (* Not an error: the evaluation committed something and asked for a
           fresh transaction.  Logging it through the error path below would
           report a working evaluation as a failure. *)
        | `Det (Error (`Rerun _) as err) -> Abb.Future.return err
        | `Det (Error (#Builder.err as err)) ->
            Logs.err (fun m -> m "%s : %a" request_id Builder.pp_err err);
            Abbs_fc.return_err err
        | `Exn (Buildsys.Error.Fetch_cycle_exn exn, bt_opt) ->
            Logs.err (fun m -> m "%s : %a" request_id Buildsys.Error.pp exn);
            CCOption.iter
              (fun bt ->
                Logs.err (fun m ->
                    m "%s : BACKTRACE: %s" request_id (Printexc.raw_backtrace_to_string bt)))
              bt_opt;
            Abbs_fc.return_err `Error
        | `Exn (exn, bt_opt) ->
            Logs.err (fun m -> m "%s : %s" request_id (Printexc.to_string exn));
            CCOption.iter
              (fun bt ->
                Logs.err (fun m ->
                    m "%s : BACKTRACE: %s" request_id (Printexc.raw_backtrace_to_string bt)))
              bt_opt;
            Abbs_fc.return_err `Error
        | `Aborted ->
            Logs.err (fun m -> m "%s : ABORTED" request_id);
            Abbs_fc.return_err `Error)
      fut

  let run_work_manifest_event ~request_id ~config ~exec ~db event =
    let run =
      let open Abb.Future.Infix_monad in
      let target = Keys.eval_work_manifest_event in
      let store = Hmap.empty |> Keys.Key.add Keys.work_manifest_event (Some event) in
      Builder.State.make ~log_id:request_id ~config ~store ~exec ~db ~tasks ()
      >>= fun s ->
      Logs.info (fun m -> m "%s : target=%s" (Builder.log_id s) (Hmap.Key.info target));
      Builder.eval s target
    in
    log_err ~request_id run

  (* The failure of a dispatch leaves the node holding work manifests its dead
     run will never serve.  Release them through the task, inside the open
     transaction, so the holds of the dispatcher cover the release and no poll
     can admit a sibling onto the node while it runs (RFD 2903). *)
  let run_release_compute_node_work ~request_id ~config ~exec ~db ~compute_node_id =
    let run =
      let open Abb.Future.Infix_monad in
      let target = Keys.release_compute_node_work in
      let store = Hmap.empty |> Keys.Key.add Keys.compute_node_id (Some compute_node_id) in
      Builder.State.make ~log_id:request_id ~config ~store ~exec ~db ~tasks ()
      >>= fun s ->
      Logs.info (fun m -> m "%s : target=%s" (Builder.log_id s) (Hmap.Key.info target));
      Builder.eval s target
    in
    log_err ~request_id run

  let rec run_next_pending_compute ?(exclude_jobs = []) ~request_id ~config ~storage ~exec () =
    let module Wm = Terrat_work_manifest3 in
    let open Irm in
    (* Dispatch the work manifest the caller reserved.  The re-ask through
       work_manifest_can_run is the rule authority: the select evaluated the
       rules on the snapshot of the reader, and another dispatcher can have
       committed work since.  The holds that the answer takes are already
       ours, the row of the work manifest from the select and the row of the
       job from the claim, so the re-ask only reads the rules under them.

       A busy answer cannot happen here: the reservation from the select is
       a hold of the row that lock_work_manifest asks for.  A declined
       answer stays queued, and the next iteration asks the query again,
       whose snapshot now counts the committed work. *)
    let dispatch_reserved ~db ~wm ~compute_node_id =
      S.Db.work_manifest_can_run
        ~request_id
        ~work_manifest_id:wm.Wm.id
        ~stategraph_parallel_applies:S.stategraph_parallel_applies
        db
      >>= function
      | `No ->
          Logs.info (fun m ->
              m "%s : RUN_WORK_MANIFEST : id=%a : declined" request_id Uuidm.pp wm.Wm.id);
          Abbs_fc.return_ok `Cont
      | `Busy ->
          Logs.info (fun m ->
              m "%s : RUN_WORK_MANIFEST : id=%a : busy" request_id Uuidm.pp wm.Wm.id);
          Abbs_fc.return_ok `Done
      | `Yes -> (
          Logs.info (fun m -> m "%s : RUN_WORK_MANIFEST : id=%a" request_id Uuidm.pp wm.Wm.id);
          (* A work manifest made before the server made a node with
             each one has no node, so make it here, with its row.
             The row matters: the database chooses the id of a node
             now, so a node without a row names no work manifest
             and the poll would have nothing to give the action. *)
          (match compute_node_id with
            | Some compute_node_id -> Abbs_fc.return_ok compute_node_id
            | None ->
                S.Job_context.Compute_node.create
                  ~request_id
                  ~capabilities:
                    {
                      Tjc.Compute_node.Capabilities.flags = [];
                      sha = wm.Wm.branch_ref;
                      environment = wm.Wm.environment;
                      runs_on = wm.Wm.runs_on;
                      (* This node is for one work manifest that
                         was made before the server made a node
                         with each one.  It has no phase, so no
                         work manifest joins it under [by_phase]. *)
                      used_work_manifests = 1;
                      merge_phase = None;
                    }
                  db
                >>= fun { Tjc.Compute_node.id = compute_node_id; _ } ->
                S.Job_context.Compute_node.add_work
                  ~request_id
                  ~compute_node_id
                  ~work_manifest:wm.Wm.id
                  db
                >>| fun () -> compute_node_id)
          >>= fun compute_node_id ->
          S.Api.create_client ~request_id config wm.Wm.account db
          >>= fun client ->
          let open Abb.Future.Infix_monad in
          Abbs_time_it.run
            (fun time ->
              Logs.info (fun m ->
                  m "%s : RUN_WORK_MANIFEST : id=%a : time=%f" request_id Uuidm.pp wm.Wm.id time))
            (fun () -> S.Work_manifest.run ~request_id ~compute_node_id config client wm)
          >>= function
          | Ok () ->
              let open Fc.Infix_result_monad in
              S.Work_manifest.update_state ~request_id db wm.Wm.id Wm.State.Running
              >>= fun () ->
              (* A node is written [queued], whether it was made
                 with its work manifest or by the fallback above,
                 and only the dispatcher moves it on.  Without this
                 write it stays [queued] for all of its life. *)
              S.Job_context.Compute_node.update_state
                ~request_id
                ~compute_node_id
                db
                Tjc.Compute_node.State.Starting
              >>| fun () -> `Cont
          | Error err ->
              let open Fc.Infix_result_monad in
              (* Abort the work manifest of the dead run first,
                 so the trigger takes its own compute node work
                 row out of the state [created] before the
                 release reads the rows the node still owes.
                 The release also terminates the node, which
                 replaces the bare [Terminated] write the arm
                 made before (RFD 2903). *)
              S.Work_manifest.update_state ~request_id db wm.Wm.id Wm.State.Aborted
              >>= fun () ->
              Fc.to_result (Tasks_base.release_stategraph_reservation ~request_id db wm.Wm.id)
              >>= fun () ->
              run_release_compute_node_work ~request_id ~config ~exec ~db ~compute_node_id
              >>= fun () ->
              let open Abb.Future.Infix_monad in
              run_work_manifest_event
                ~request_id
                ~config
                ~db
                ~exec
                (Keys.Work_manifest_event.Fail { work_manifest = wm; error = err })
              >>= fun _ -> Abbs_fc.return_ok `Cont)
    in

    Abbs_time_it.run
      (fun t -> Logs.info (fun m -> m "%s : RUN_WORK_MANIFEST : time=%f" request_id t))
      (fun () ->
        with_conn storage ~f:(fun db ->
            Pgsql_io.tx db ~f:(fun () ->
                S.Db.query_next_pending_work_manifest
                  ~new_age:true
                  ~exclude_jobs
                  ~request_id
                  ~stategraph_parallel_applies:S.stategraph_parallel_applies
                  db
                >>= function
                | Some (wm, compute_node_id, job_id) -> (
                    (* The select holds the row of the work manifest of the
                       candidate.  Hold the row of its compute node next.  The
                       dispatcher waits on the node row and on nothing else:
                       its hold of the work manifest row and its claim of the
                       job row both skip instead of wait, so no transaction
                       that waits for a work manifest row can close a cycle
                       with it.  A work manifest with no node takes the
                       fallback in dispatch_reserved, which makes one, and a
                       node made here conflicts with no reader of another
                       node.

                       The select chose the candidate while its node was
                       [queued], and the node can hold more than one work
                       manifest.  A dispatcher that started a sibling of the
                       candidate on the same node held this row until it
                       committed, and the read under the hold returns the state
                       it committed.  A node that is no longer [queued] has an
                       action run that serves the candidate on its poll, so a
                       second run must not start.  work_manifest_can_run asks
                       about one work manifest and does not read the state of
                       its node, thus the test is here. *)
                      (match compute_node_id with
                      | Some compute_node_id -> (
                          S.Job_context.Compute_node.query ~request_id ~compute_node_id db
                          >>| function
                          | Some { Tjc.Compute_node.state = Tjc.Compute_node.State.Queued; _ }
                          | None -> `Queued
                          | Some _ -> `Started)
                      | None -> Abbs_fc.return_ok `Queued)
                    >>= function
                    | `Started ->
                        Logs.info (fun m ->
                            m
                              "%s : RUN_WORK_MANIFEST : id=%a : node_started"
                              request_id
                              Uuidm.pp
                              wm.Wm.id);
                        Abbs_fc.return_ok `Cont
                    | `Queued -> (
                        (* Claim the row of the job of the candidate without
                       waiting.  The claim is the mutex of the
                       concurrent_runs limit: two dispatchers that count the
                       running work manifests of one job at the same time can
                       pass the same free slot, and the row lock makes the
                       second count include the work manifest that the first
                       one starts.  The claim never waits: the job row can be
                       held by a transaction that waits for a work manifest
                       row, and a wait here would close that cycle (RFD
                       2903).  A work manifest with no job row takes no
                       claim. *)
                          (match job_id with
                          | Some job_id ->
                              S.Db.claim_work_manifest_job ~request_id ~job_id db
                              >>| fun claimed -> if claimed then None else Some job_id
                          | None -> Abbs_fc.return_ok None)
                        >>= function
                        | Some job_id ->
                            (* The job row is held by another transaction: a
                           sibling dispatch in flight, or a job going terminal.
                           End this transaction, which releases the
                           reservation of the candidate, and come back with
                           the job excluded from the drain. *)
                            Abbs_fc.return_ok (`Skip_job job_id)
                        | None -> dispatch_reserved ~db ~wm ~compute_node_id))
                | None -> Abbs_fc.return_ok `Done)))
    >>= function
    | `Cont -> run_next_pending_compute ~exclude_jobs ~request_id ~config ~storage ~exec ()
    | `Skip_job job_id ->
        run_next_pending_compute
          ~exclude_jobs:(job_id :: exclude_jobs)
          ~request_id
          ~config
          ~storage
          ~exec
          ()
    | `Done -> Abbs_fc.return_ok ()

  let run_pull_request_event
      ~request_id
      ~config
      ~storage
      ~exec
      ~account
      ~repo
      ~pull_request_id
      ~user
      ~event
      ~store
      () =
    let store =
      store
      |> Keys.Key.add Keys.account account
      |> Keys.Key.add Keys.user (Some user)
      |> Keys.Key.add Keys.repo repo
      |> Keys.Key.add Keys.pull_request_id pull_request_id
      |> Keys.Key.add Keys.pull_request_event event
    in
    let store =
      match event with
      | Pull_request_event.Review_approved ->
          (* An approval answers only with the apply it starts. *)
          Keys.Key.add Keys.publish_comment (fun _ -> Abbs_fc.return_ok ()) store
      | Pull_request_event.(Open | Close | Sync | Ready_for_review | Comment _) -> store
    in
    Fc.with_finally
      (fun () ->
        let run =
          let open Irm in
          with_conn storage ~f:(fun db ->
              let open Irm in
              Pgsql_io.tx db ~f:(fun () ->
                  S.Db.store_account_repository ~request_id db account repo)
              >>= fun () ->
              let open Abb.Future.Infix_monad in
              Builder.State.make
                ~log_id:request_id
                ~config
                ~store
                ~db
                ~exec
                ~tasks:(Tasks_pr.tasks tasks)
                ()
              >>= fun s ->
              let open Irm in
              Builder.eval s Keys.update_context_branch_hashes
              >>= fun () ->
              Pgsql_io.tx db ~f:(fun () ->
                  let open Abb.Future.Infix_monad in
                  let store = store |> Tasks_base.forward_std_keys s in
                  Builder.State.make
                    ~log_id:request_id
                    ~config
                    ~store
                    ~db
                    ~exec
                    ~tasks:(Tasks_pr.tasks tasks)
                    ()
                  >>= fun s ->
                  let open Irm in
                  Builder.eval s Keys.get_context_for_pull_request
                  >>| fun context ->
                  let s =
                    s
                    |> Builder.State.orig_store
                    |> Keys.Key.add Keys.context context
                    |> Tasks_base.forward_std_keys s
                    |> CCFun.flip Builder.State.set_orig_store s
                  in
                  s)
              >>= fun s ->
              Pgsql_io.tx db ~f:(fun () ->
                  Logs.info (fun m ->
                      m
                        "%s : target=%s"
                        (Builder.log_id s)
                        (Hmap.Key.info Keys.eval_pull_request_event));
                  Builder.eval s Keys.eval_pull_request_event)
              >>| fun job -> (s, job))
          >>= fun (s, job) ->
          let open Abb.Future.Infix_monad in
          with_conn storage ~f:(fun db ->
              Pgsql_io.tx db ~f:(fun () ->
                  let open Abb.Future.Infix_monad in
                  let store = store |> Keys.Key.add Keys.job job |> Tasks_base.forward_std_keys s in
                  Builder.State.make
                    ~log_id:(Builder.mk_log_id ~request_id job.Tjc.Job.id)
                    ~config
                    ~store
                    ~db
                    ~exec
                    ~tasks:(Tasks_pr.tasks tasks)
                    ()
                  >>= fun s ->
                  let open Irm in
                  tx_safe ~request_id @@ Builder.eval s Keys.iter_job >>| fun r -> (s, r)))
          >>= function
          | Ok (s, (`Ok _ | `Noop)) -> (
              let open Irm in
              (* Call maybe_complete_job in a separate transaction *)
              with_conn storage ~f:(fun db ->
                  Pgsql_io.tx db ~f:(fun () ->
                      let open Abb.Future.Infix_monad in
                      let store =
                        store
                        |> Keys.Key.add Keys.job job
                           (* Make publishing comments a noop so we don't give double messages to the user *)
                        |> Keys.Key.add Keys.publish_comment (fun _ -> Abbs_fc.return_ok ())
                        |> Tasks_base.forward_std_keys s
                      in
                      Builder.State.make
                        ~log_id:(Builder.mk_log_id ~request_id job.Tjc.Job.id)
                        ~config
                        ~store
                        ~db
                        ~exec
                        ~tasks:(Tasks_pr.tasks tasks)
                        ()
                      >>= fun s' -> tx_safe ~request_id @@ Builder.eval s' Keys.maybe_complete_job))
              >>= function
              | `Ok () ->
                  with_conn storage ~f:(fun db ->
                      Pgsql_io.tx db ~f:(fun () ->
                          let store = store |> Keys.Key.add Keys.job job in
                          let open Abb.Future.Infix_monad in
                          let store = store |> Tasks_base.forward_std_keys s in
                          Builder.State.make
                            ~log_id:(Builder.mk_log_id ~request_id job.Tjc.Job.id)
                            ~config
                            ~store
                            ~db
                            ~exec
                            ~tasks:(Tasks_pr.tasks tasks)
                            ()
                          >>= fun s -> tx_safe ~request_id @@ Builder.eval s Keys.run_next_layer))
              | (`Suspend_eval _ | `Noop | `Rerun _) as r -> Abbs_fc.return_ok r)
          (* [`Rerun] is handled like [`Suspend_eval] everywhere except
             [work_manifest_result], which is the only entry point that drives
             the loop: the transaction has committed and the evaluation stops,
             to be re-driven by the next event.  Only a work manifest result can
             raise it today -- a pull request event evaluates the work manifest
             state machines through [create], not [result] -- so these arms are
             a guard against a future task adopting the signal, not a live
             path. *)
          | Ok (_, ((`Suspend_eval _ | `Rerun _) as r)) -> Abbs_fc.return_ok r
          | Error err ->
              let open Irm in
              Logs.info (fun m ->
                  m
                    "%s : JOB : FAILED : job_id= %a : %a"
                    request_id
                    Uuidm.pp
                    job.Tjc.Job.id
                    Builder.pp_err
                    err);
              with_conn storage ~f:(fun db ->
                  (* The state write and the abort of the live work manifests
                     of the job are two statements, and the abort holds the
                     rows of the work manifests behind the row of the job.
                     Run them in a transaction, so the pair is atomic and its
                     lock order is the order of the dispatcher and the poll
                     (RFD 2903). *)
                  Pgsql_io.tx db ~f:(fun () ->
                      S.Job_context.Job.update_state
                        ~request_id
                        db
                        ~job_id:job.Tjc.Job.id
                        Tjc.Job.State.Failed))
              >>| fun () -> `Noop
        in
        let run =
          let open Abb.Future.Infix_monad in
          (* [eval_pull_request_event] answers [`Noop] for an event that makes no job. *)
          run
          >>= function
          | Error `Noop -> Abbs_fc.return_ok `Noop
          | r -> Abb.Future.return r
        in
        log_err ~request_id run)
      ~finally:(fun () ->
        let open Abb.Future.Infix_monad in
        (* An evaluation that starts no work manifest can still change the states of the
           dirspaces, and no work manifest result refreshes the summary comment then. *)
        run_unified_comment_drain (fun () ->
            S.Comment.drain_unified_comment_for_pull_request
              ~request_id
              ~fetch_brand:(S.Repo_config.fetch_brand ~request_id)
              config
              storage
              repo
              pull_request_id)
        >>= fun () ->
        wake_pending_compute
          ~drain:(fun () -> run_next_pending_compute ~request_id ~config ~storage ~exec ())
          (fun () -> Abb.Future.return ()))

  let pull_request_event
      ~request_id
      ~config
      ~storage
      ~exec
      ~account
      ~repo
      ~pull_request_id
      ~user
      event =
    let store =
      Hmap.empty
      |> Keys.Key.add Keys.account account
      |> Keys.Key.add Keys.pull_request_id pull_request_id
      |> Keys.Key.add Keys.repo repo
      |> Keys.Key.add Keys.user (Some user)
      |> Keys.Key.add Keys.work_manifest_event None
    in
    let open Abb.Future.Infix_monad in
    run_pull_request_event
      ~request_id
      ~config
      ~storage
      ~exec
      ~account
      ~repo
      ~pull_request_id
      ~user
      ~event
      ~store
      ()
    >>= function
    | Ok _ -> Abbs_fc.return_ok ()
    | Error _ -> Abbs_fc.return_err `Error

  let work_manifest_job_failed ~request_id ~config ~storage ~exec ~account ~repo ~run_id () =
    let run =
      let open Irm in
      let target = Keys.eval_work_manifest_failure in
      let store =
        Hmap.empty
        |> Keys.Key.add Keys.account account
        |> Keys.Key.add Keys.repo repo
        |> Keys.Key.add Keys.run_id run_id
      in
      with_conn storage ~f:(fun db ->
          S.Work_manifest.query_by_run_id ~request_id db account run_id
          >>= fun work_manifest ->
          Pgsql_io.tx db ~f:(fun () ->
              let open Abb.Future.Infix_monad in
              Builder.State.make ~log_id:request_id ~config ~store ~db ~exec ~tasks ()
              >>= fun s ->
              Logs.info (fun m -> m "%s : target=%s" (Builder.log_id s) (Hmap.Key.info target));
              tx_safe ~request_id @@ Builder.eval s target
              >>= fun r ->
              (* Best effort so the unified comment reflects the failure. *)
              match work_manifest with
              | Some work_manifest ->
                  S.Comment.mark_unified_comment_dirty
                    ~request_id
                    db
                    work_manifest.Terrat_work_manifest3.id
                  >>| fun _ -> r
              | None -> Abb.Future.return r)
          >>| fun _ -> CCOption.map (fun wm -> wm.Terrat_work_manifest3.id) work_manifest)
    in
    let open Abb.Future.Infix_monad in
    (* The failure aborts the running work manifest of the job, which frees
       a slot.  Nothing else starts the next work manifest of the job, so
       fork the dispatcher here (RFD 2903). *)
    wake_pending_compute
      ~drain:(fun () -> run_next_pending_compute ~request_id ~config ~storage ~exec ())
      (fun () ->
        log_err ~request_id run
        >>= function
        | Ok work_manifest_id ->
            CCOption.map_or
              ~default:(Abb.Future.return ())
              (fun work_manifest_id ->
                run_unified_comment_drain (fun () ->
                    S.Comment.drain_unified_comment
                      ~request_id
                      ~fetch_brand:(S.Repo_config.fetch_brand ~request_id)
                      config
                      storage
                      work_manifest_id))
              work_manifest_id
            >>| fun () -> Ok ()
        | Error _ -> Abbs_fc.return_err `Error)

  let compute_node_poll ~request_id ~config ~storage ~exec ~compute_node_id offering =
    let open Abb.Future.Infix_monad in
    let run =
      let module Offering = Terrat_api_components.Work_manifest_initiate in
      let target = Keys.eval_compute_node_poll in
      let store =
        Hmap.empty
        |> Keys.Key.add Keys.compute_node_id (Some compute_node_id)
        |> Keys.Key.add Keys.compute_node_offering offering
      in
      with_conn storage ~f:(fun db ->
          let open Abb.Future.Infix_monad in
          Pgsql_io.tx db ~f:(fun () ->
              Builder.State.make ~log_id:request_id ~config ~store ~db ~exec ~tasks ()
              >>= fun s ->
              Logs.info (fun m ->
                  m
                    "%s : COMPUTE_NODE_POLL : compute_node_id = %a : run_id = %s"
                    (Builder.log_id s)
                    Uuidm.pp
                    compute_node_id
                    offering.Offering.run_id);
              tx_safe ~request_id @@ Builder.eval s target))
    in
    wake_pending_compute
      ~drain:(fun () -> run_next_pending_compute ~request_id ~config ~storage ~exec ())
      (fun () ->
        log_err ~request_id run
        >>= function
        | Ok (`Ok r) -> Abbs_fc.return_ok r
        | Ok (`Suspend_eval _) | Ok `Noop | Ok (`Rerun _) | Error _ -> Abbs_fc.return_err `Error)

  let run_missing_drift_schedules ?request_id ~config ~storage ~exec () =
    let open Abb.Future.Infix_monad in
    let request_id = CCOption.get_lazy CCFun.(Ouuid.v4 %> Uuidm.to_string) request_id in
    Logs.info (fun m -> m "RUN_MISSING_DRIFT_SCHEDULES : %s" request_id);
    let target = Keys.run_missing_drift_schedules in
    let store = Hmap.empty in
    let run =
      with_conn storage ~f:(fun db ->
          Fc.retry
            ~f:(fun () ->
              Pgsql_io.tx db ~f:(fun () ->
                  Builder.State.make
                    ~log_id:request_id
                    ~config
                    ~store
                    ~exec
                    ~db
                    ~tasks:(Tasks_branch.tasks tasks)
                    ()
                  >>= fun s ->
                  Logs.info (fun m -> m "%s : target=%s" (Builder.log_id s) (Hmap.Key.info target));
                  tx_safe ~request_id @@ Builder.eval s target))
            ~while_:
              (Fc.finite_tries 50 (function
                | Ok (`Ok n) -> n > 0
                | Ok (`Noop | `Suspend_eval _ | `Rerun _) | Error _ -> true))
            ~betwixt:(fun _ -> Fc.unit))
    in
    wake_pending_compute
      ~drain:(fun () -> run_next_pending_compute ~request_id ~config ~storage ~exec ())
      (fun () -> Fc.ignore @@ log_err ~request_id run)

  let cleanup_flow_states request_id db =
    Abbs_time_it.run
      (fun time -> Logs.info (fun m -> m "%s : CLEANUP_FLOW_STATE : time=%f" request_id time))
      (fun () -> S.Db.cleanup_flow_states ~request_id db)

  let cleanup_repo_configs request_id db =
    Abbs_time_it.run
      (fun time -> Logs.info (fun m -> m "%s : CLEANUP_REPO_CONFIGS : time=%f" request_id time))
      (fun () -> S.Db.cleanup_repo_configs ~request_id db)

  let run_plan_cleanup ~request_id ~storage () =
    let open Abb.Future.Infix_monad in
    Logs.info (fun m -> m "%s : PLAN_CLEANUP : START" request_id);
    Abbs_time_it.run
      (fun t -> Logs.info (fun m -> m "%s : PLAN_CLEANUP : END : time=%f" request_id t))
      (fun () -> with_conn storage ~f:(fun db -> S.Db.cleanup_plans ~request_id db))
    >>= function
    | Ok () -> Fc.return_ok ()
    | Error `Error -> Fc.return_err `Error
    | Error (#Pgsql_pool.err as err) ->
        Logs.err (fun m -> m "%s : PLAN_CLEANUP : %a" request_id Pgsql_pool.pp_err err);
        Fc.return_err `Error

  let run_flow_state_cleanup ~request_id ~storage () =
    let open Abb.Future.Infix_monad in
    Logs.info (fun m -> m "%s : FLOW_STATE_CLEANUP" request_id);
    with_conn storage ~f:(fun db -> cleanup_flow_states request_id db)
    >>= function
    | Ok () -> Fc.return_ok ()
    | Error `Error -> Fc.return_err `Error
    | Error (#Pgsql_pool.err as err) ->
        Logs.err (fun m -> m "%s : FLOW_STATE_CLEANUP : %a" request_id Pgsql_pool.pp_err err);
        Fc.return_err `Error

  let run_repo_config_cleanup ~request_id ~storage () =
    let open Abb.Future.Infix_monad in
    Logs.info (fun m -> m "%s : REPO_CONFIG_CLEANUP" request_id);
    with_conn storage ~f:(fun db -> cleanup_repo_configs request_id db)
    >>= function
    | Ok () -> Fc.return_ok ()
    | Error `Error -> Fc.return_err `Error
    | Error (#Pgsql_pool.err as err) ->
        Logs.err (fun m -> m "%s : REPO_CONFIG_CLEANUP : %a" request_id Pgsql_pool.pp_err err);
        Fc.return_err `Error

  (* The sweep frees a slot of a work manifest whose run went silent.  Nothing
     else starts the next work manifest of the job it belonged to, so fork the
     dispatcher here (RFD 2903).  The queue of a job at its limit otherwise waits
     for the next event of any kind, and the sweep is what killed the runs whose
     polls would have supplied that event. *)
  let run_stale_work_manifest_cleanup ~request_id ~config ~storage ~exec () =
    wake_pending_compute
      ~drain:(fun () -> run_next_pending_compute ~request_id ~config ~storage ~exec ())
      (fun () ->
        let open Abb.Future.Infix_monad in
        Logs.info (fun m -> m "%s : STALE_WORK_MANIFEST_CLEANUP : START" request_id);
        Abbs_time_it.run
          (fun t ->
            Logs.info (fun m -> m "%s : STALE_WORK_MANIFEST_CLEANUP : END : time=%f" request_id t))
          (fun () ->
            with_conn storage ~f:(fun db -> S.Db.cleanup_stale_work_manifests ~request_id db))
        >>= function
        | Ok () -> Fc.return_ok ()
        | Error `Error -> Fc.return_err `Error
        | Error (#Pgsql_pool.err as err) ->
            Logs.err (fun m ->
                m "%s : STALE_WORK_MANIFEST_CLEANUP : %a" request_id Pgsql_pool.pp_err err);
            Fc.return_err `Error)

  let work_manifest_result ~request_id ~config ~storage ~exec ~work_manifest_id result =
    let query_work_manifest db =
      Abbs_time_it.run
        (fun time ->
          Logs.info (fun m ->
              m
                "%s : QUERY_WORK_MANIIFEST : work_manifest = %a : time=%f"
                request_id
                Uuidm.pp
                work_manifest_id
                time))
        (fun () ->
          let open Irm in
          S.Work_manifest.query ~request_id db work_manifest_id
          >>? function
          | Some work_manifest -> Ok work_manifest
          | None -> Error `Error)
    in
    (* A result that no slot of the job takes leaves its work manifest queued or
       running, and the node of such a work manifest is given it again on its next
       poll.  Abort it: the job then makes the work again when it still needs it,
       and the node is told it is done. *)
    let abort_declined db =
      let open Irm in
      query_work_manifest db
      >>= fun work_manifest ->
      match work_manifest.Terrat_work_manifest3.state with
      | Terrat_work_manifest3.State.(Queued | Running) ->
          Logs.info (fun m ->
              m
                "%s : WM : RESULT_DECLINED : work_manifest_id= %a"
                request_id
                Uuidm.pp
                work_manifest_id);
          let open Irm in
          S.Work_manifest.update_state
            ~request_id
            db
            work_manifest_id
            Terrat_work_manifest3.State.Aborted
          >>= fun () ->
          Fc.to_result (Tasks_base.release_stategraph_reservation ~request_id db work_manifest_id)
      | Terrat_work_manifest3.State.(Completed | Aborted) -> Abbs_fc.return_ok ()
    in
    (* Read the node through [compute_node_work].  The id of a node names no work
       manifest at all now, because the database chooses it, so this table is the
       only way from a work manifest to the node that performed it. *)
    let query_compute_node db =
      Abbs_time_it.run
        (fun time ->
          Logs.info (fun m ->
              m
                "%s : QUERY_COMPUTE_NODE : work_manifest_id = %a : time=%f"
                request_id
                Uuidm.pp
                work_manifest_id
                time))
        (fun () ->
          let open Irm in
          S.Job_context.Compute_node.query_by_work_manifest ~request_id ~work_manifest_id db
          >>= function
          | Some compute_node -> Abbs_fc.return_ok compute_node
          | None -> (
              (* A run that started before this phase can still have a node with
                 no row, and the id of such a node is the id of its work
                 manifest.  A node made by this phase always has a row, so this
                 read is for a run that crossed the release only.  This is the
                 one read of a node that holds its row: the read above holds
                 nothing, and the pass takes its own hold at the write. *)
              S.Job_context.Compute_node.query ~request_id ~compute_node_id:work_manifest_id db
              >>? function
              | Some compute_node -> Ok compute_node
              | None -> Error `Error))
    in
    let query_job db =
      Abbs_time_it.run
        (fun time ->
          Logs.info (fun m ->
              m
                "%s : QUERY_JOB_BY_WORK_MANIFEST : work_manifest_id = %a : time=%f"
                request_id
                Uuidm.pp
                work_manifest_id
                time))
        (fun () -> S.Job_context.Job.query_by_work_manifest_id ~request_id ~work_manifest_id db ())
    in
    let add_work_manifest_keys work_manifest store =
      let module Wm = Terrat_work_manifest3 in
      let { Wm.id = _; account; target; _ } = work_manifest in
      match target with
      | Terrat_vcs_provider2.Target.Pr pr ->
          store
          |> Keys.Key.add Keys.account account
          |> Keys.Key.add Keys.pull_request_id (S.Api.Pull_request.id pr)
          |> Keys.Key.add Keys.repo (S.Api.Pull_request.repo pr)
      | Terrat_vcs_provider2.Target.Drift { repo; _ } ->
          store |> Keys.Key.add Keys.account account |> Keys.Key.add Keys.repo repo
    in
    (* The action asks for work again as soon as it has the answer to a result,
       and an ask with no work ends its node.  Work for the next layer is of no
       use to that node after the ask.  In the background it cannot come before
       the ask either: it reads the repo config and writes commit checks first,
       and the ask is one round trip away.

       So run it before the answer while a node is still able to take it, and put
       it in the background when none is, which is what every run did before
       this.  The states are the ones [Compute_node.can_run] admits: a node this
       very evaluation made is [Queued], and a node the dispatcher has started is
       [Starting].  Admitting only [Starting] would fork the evaluation in the
       background while the node could still take the work, and the fork races the
       poll into making a second node. *)
    let a_node_waits_for_work s =
      let module C = Tjc.Compute_node in
      match Hmap.find Keys.compute_node (Builder.State.orig_store s) with
      | Some (Ok (Some { C.state = C.State.(Queued | Starting); _ })) -> true
      | Some (Ok (Some { C.state = C.State.(Running | Terminated); _ }))
      | Some (Ok None)
      | Some (Error _)
      | None -> false
    in
    let run_next_layer_eval s t =
      let open Abb.Future.Infix_monad in
      if a_node_waits_for_work s then
        (* Wait for the next layer, but take its outcome away.  A background
           evaluation could not change the answer of this result, because nothing
           awaited it, and this one must not change the answer either.  A failure
           of the next layer is a failure of that layer alone. *)
        Abb.Future.await_bind
          (function
            | `Det _ -> Abb.Future.return ()
            | `Exn (exn, bt) ->
                Logs.err (fun m -> m "%s : RUN_NEXT_LAYER : %s" request_id (Printexc.to_string exn));
                CCOption.iter
                  (fun bt ->
                    Logs.err (fun m ->
                        m
                          "%s : RUN_NEXT_LAYER : BACKTRACE: %s"
                          request_id
                          (Printexc.raw_backtrace_to_string bt)))
                  bt;
                Abb.Future.return ()
            | `Aborted ->
                Logs.err (fun m -> m "%s : RUN_NEXT_LAYER : ABORTED" request_id);
                Abb.Future.return ())
          t
      else Abb.Future.fork t >>| CCFun.const ()
    in
    let run =
      Logs.info (fun m ->
          m "%s : WORK_MANIFEST_RESULT : work_manifest_id= %a" request_id Uuidm.pp work_manifest_id);
      let open Abb.Future.Infix_monad in
      with_conn storage ~f:(fun db ->
          (* An evaluation that commits something durable ends its
             transaction there and asks to be re-run, so the rows it wrote
             are not held for the rest of the job.  Each pass is a fresh
             transaction on this same connection, as
             [run_missing_drift_schedules] already does, and [reruns] carries
             what earlier passes committed.

             A payload is recorded only after its transaction committed, so
             seeing one twice means the pass committed nothing new and
             another would loop.  That is a broken task, not a user error,
             so it fails loudly. *)
          let rec eval_with_reruns reruns =
            Pgsql_io.tx db ~f:(fun () ->
                let open Irm in
                query_job db
                >>= function
                | Some job ->
                    query_work_manifest db
                    >>= fun work_manifest ->
                    query_compute_node db
                    >>= fun compute_node ->
                    let work_manifest_event =
                      Keys.Work_manifest_event.Result { work_manifest; result }
                    in
                    let store =
                      Hmap.empty
                      |> Keys.Key.add Keys.compute_node (Some compute_node)
                      |> Keys.Key.add Keys.work_manifest_event (Some work_manifest_event)
                      |> Keys.Key.add Keys.reruns reruns
                    in
                    let open Abb.Future.Infix_monad in
                    Builder.State.make ~log_id:request_id ~config ~store ~db ~exec ~tasks ()
                    >>= fun s ->
                    let open Irm in
                    let target = Keys.eval_work_manifest_event in
                    Logs.info (fun m ->
                        m "%s : target=%s" (Builder.log_id s) (Hmap.Key.info target));
                    tx_safe ~request_id @@ Builder.eval s target
                    >>= fun r ->
                    (* A pass that asks to be re-run has not handled the result
                       yet, thus only the last pass can decline it. *)
                    (match r with
                      | `Rerun _ -> Abbs_fc.return_ok ()
                      | `Ok _ | `Suspend_eval _ | `Noop -> abort_declined db)
                    >>| fun () -> (s, work_manifest, job, r)
                | None ->
                    Logs.info (fun m ->
                        m
                          "%s : JOB_MISSING_FOR_WORK_MANIFEST : work_manifest_id= %a"
                          request_id
                          Uuidm.pp
                          work_manifest_id);
                    Abbs_fc.return_err `Error)
            >>= function
            (* A guard, not a live path: every producer of [`Rerun] names
               what it committed, so the list is never empty.  It is checked
               because an empty one adds nothing to [reruns] and the pass
               after it would ask for the same nothing, without end. *)
            | Ok (_, _, _, `Rerun []) ->
                Logs.err (fun m -> m "%s : RERUN : NO_PAYLOAD" request_id);
                Abbs_fc.return_err `Error
            (* A task only asks to rerun a payload that is not in [reruns]
               yet, so one that is already there came back without the write
               it names having landed. *)
            | Ok (_, _, _, `Rerun ids)
              when CCList.exists (fun id -> Sln_list.String.mem id reruns) ids ->
                Logs.err (fun m ->
                    m "%s : RERUN : NO_PROGRESS : ids=%s" request_id (CCString.concat "," ids));
                Abbs_fc.return_err `Error
            | Ok (_, _, _, `Rerun ids) ->
                Logs.info (fun m -> m "%s : RERUN : ids=%s" request_id (CCString.concat "," ids));
                eval_with_reruns (ids @ reruns)
            (* Spelled out rather than a wildcard so the loop's result type
               has no [`Rerun] in it.  The rest of this function then stays
               exhaustive without an arm for a case the loop has already
               consumed. *)
            | Ok (s, work_manifest, job, ((`Ok _ | `Suspend_eval _ | `Noop) as r)) ->
                Abbs_fc.return_ok (s, work_manifest, job, r)
            | Error _ as err -> Abb.Future.return err
          in
          eval_with_reruns [])
      >>= function
      | Ok (s, work_manifest, job, `Ok _) ->
          let open Abb.Future.Infix_monad in
          run_next_layer_eval
            s
            (wake_pending_compute
               ~drain:(fun () -> run_next_pending_compute ~request_id ~config ~storage ~exec ())
               (fun () ->
                 with_conn storage ~f:(fun db ->
                     Pgsql_io.tx db ~f:(fun () ->
                         let { Tjc.Job.context = { Tjc.Context.scope; _ }; _ } = job in
                         let store =
                           s
                           |> Builder.State.orig_store
                           |> Keys.Key.add Keys.job job
                           |> Tasks_base.forward_std_keys s
                           |> add_work_manifest_keys work_manifest
                         in
                         let open Abb.Future.Infix_monad in
                         Builder.State.make
                           ~log_id:request_id
                           ~config
                           ~store
                           ~db
                           ~exec
                           ~tasks:
                             (match scope with
                             | Tjc.Context.Scope.Pull_request _ ->
                                 Tasks_pr.tasks @@ Builder.State.tasks s
                             | Tjc.Context.Scope.Branch _ ->
                                 Tasks_branch.tasks @@ Builder.State.tasks s)
                           ()
                         >>= fun s -> tx_safe ~request_id @@ Builder.eval s Keys.run_next_layer))))
          >>= fun _ -> Abbs_fc.return_ok (`Ok ())
      | Ok (s, work_manifest, job, `Suspend_eval _) ->
          let open Abb.Future.Infix_monad in
          run_next_layer_eval
            s
            (wake_pending_compute
               ~drain:(fun () -> run_next_pending_compute ~request_id ~config ~storage ~exec ())
               (fun () ->
                 with_conn storage ~f:(fun db ->
                     let { Tjc.Job.context = { Tjc.Context.scope; _ }; _ } = job in
                     let open Abb.Future.Infix_monad in
                     let store = s |> Builder.State.orig_store |> Tasks_base.forward_std_keys s in
                     Builder.State.make
                       ~log_id:request_id
                       ~config
                       ~store
                       ~db
                       ~exec
                       ~tasks:
                         (match scope with
                         | Tjc.Context.Scope.Pull_request _ ->
                             Tasks_pr.tasks @@ Builder.State.tasks s
                         | Tjc.Context.Scope.Branch _ -> Tasks_branch.tasks @@ Builder.State.tasks s)
                       ()
                     >>= fun s ->
                     Pgsql_io.tx db ~f:(fun () ->
                         log_err ~request_id
                         @@ tx_safe ~request_id
                         @@ Builder.eval s Keys.maybe_complete_job_from_work_manifest_event))
                 >>= function
                 | Ok (`Ok ()) ->
                     (* No [wake_pending_compute] here: the outer one of this arm
                        already fires on every outcome of the body, and its
                        coverage is a strict superset of a second one's.  Two
                        drains would park a second pooled connection on the job
                        row lock for the length of the first drain's request. *)
                     with_conn storage ~f:(fun db ->
                         let { Tjc.Job.context = { Tjc.Context.scope; _ }; _ } = job in
                         let store =
                           s
                           |> Builder.State.orig_store
                           |> Keys.Key.add Keys.job job
                           |> Tasks_base.forward_std_keys s
                           |> add_work_manifest_keys work_manifest
                           |> Builder.State.forward_store_value Keys.work_manifests_for_job s
                         in
                         let open Abb.Future.Infix_monad in
                         Builder.State.make
                           ~log_id:request_id
                           ~config
                           ~store
                           ~db
                           ~exec
                           ~tasks:
                             (match scope with
                             | Tjc.Context.Scope.Pull_request _ ->
                                 Tasks_pr.tasks @@ Builder.State.tasks s
                             | Tjc.Context.Scope.Branch _ ->
                                 Tasks_branch.tasks @@ Builder.State.tasks s)
                           ()
                         >>= fun s ->
                         Pgsql_io.tx db ~f:(fun () ->
                             log_err ~request_id
                             @@ tx_safe ~request_id
                             @@ Builder.eval s Keys.run_next_layer))
                 | (Ok (`Suspend_eval _ | `Noop | `Rerun _) | Error _) as r -> Abb.Future.return r))
          >>= fun _ -> Abbs_fc.return_ok (`Ok ())
      | Ok (_, _, _, `Noop) -> Abbs_fc.return_ok `Noop
      | Error #err as err ->
          let open Abb.Future.Infix_monad in
          with_conn storage ~f:(fun db ->
              let open Irm in
              query_work_manifest db
              >>= fun work_manifest ->
              S.Work_manifest.update_state
                ~request_id
                db
                work_manifest_id
                Terrat_work_manifest3.State.Aborted
              >>= fun () ->
              Fc.to_result
                (Tasks_base.release_stategraph_reservation ~request_id db work_manifest_id)
              >>= fun () ->
              let open Abb.Future.Infix_monad in
              (* Best effort so the unified comment reflects the abort. *)
              S.Comment.mark_unified_comment_dirty ~request_id db work_manifest_id
              >>= fun _ ->
              run_work_manifest_event
                ~request_id
                ~config
                ~db
                ~exec
                (Keys.Work_manifest_event.Fail { work_manifest; error = `Result_handling_err }))
          >>= fun _ -> Abb.Future.return err
    in
    let open Abb.Future.Infix_monad in
    Fc.with_finally
      (fun () ->
        log_err ~request_id run
        >>= function
        | Ok _ -> Abbs_fc.return_ok ()
        | Error _ -> Abbs_fc.return_err `Error)
      ~finally:(fun () ->
        run_unified_comment_drain (fun () ->
            S.Comment.drain_unified_comment
              ~request_id
              ~fetch_brand:(S.Repo_config.fetch_brand ~request_id)
              config
              storage
              work_manifest_id)
        >>= fun () ->
        Fc.ignore
        @@ Abb.Future.fork
        @@ run_missing_drift_schedules ~request_id ~config ~storage ~exec ())

  let push ~request_id ~config ~storage ~exec ~account ~repo ~branch ~user () =
    let run =
      let open Irm in
      with_conn storage ~f:(fun db ->
          Pgsql_io.tx db ~f:(fun () -> S.Db.store_account_repository ~request_id db account repo)
          >>= fun () ->
          Pgsql_io.tx db ~f:(fun () ->
              S.Job_context.create_or_get_for_branch ~request_id db account repo branch
              >>= fun context ->
              S.Job_context.Job.create ~request_id db Tjc.Job.Type_.Push context (Some user))
          >>= fun job ->
          let store =
            Hmap.empty
            |> Keys.Key.add Keys.account account
            |> Keys.Key.add Keys.repo repo
            |> Keys.Key.add Keys.user (Some user)
            |> Keys.Key.add Keys.job job
          in
          let open Abb.Future.Infix_monad in
          Builder.State.make
            ~log_id:request_id
            ~config
            ~store
            ~db
            ~exec
            ~tasks:(Tasks_branch.tasks tasks)
            ()
          >>= fun s ->
          (* For updating the branch hashes we set the branch name.  We make [s'] for this
             because [eval_push_event] doesn't need it and we don't want to put keys there that
             it might have its own plans for. *)
          let s' =
            s
            |> Builder.State.orig_store
            |> Keys.Key.add Keys.branch_name branch
            |> Keys.Key.add Keys.dest_branch_name branch
            |> CCFun.flip Builder.State.set_orig_store s
          in
          (* Hash seeding is best effort.  Bind at the future level, not with
             [Irm]: [log_err] logs the error and returns it, and [Irm.>>=]
             short-circuits on [Error], which would abort the push. *)
          let open Abb.Future.Infix_monad in
          log_err ~request_id @@ Builder.eval s' Keys.update_context_branch_hashes
          >>= fun _ ->
          let target = Keys.eval_push_event in
          Logs.info (fun m -> m "%s : target=%s" (Builder.log_id s) (Hmap.Key.info target));
          Pgsql_io.tx db ~f:(fun () -> tx_safe ~request_id @@ Builder.eval s target))
      >>= fun _ ->
      Fc.to_result
      @@ Fc.ignore
      @@ Abb.Future.fork
      @@ run_missing_drift_schedules ~config ~storage ~exec ()
    in
    wake_pending_compute
      ~drain:(fun () -> run_next_pending_compute ~request_id ~config ~storage ~exec ())
      (fun () ->
        let open Abb.Future.Infix_monad in
        log_err ~request_id run
        >>= function
        | Ok _ -> Abbs_fc.return_ok ()
        | Error _ -> Abbs_fc.return_err `Error)
end

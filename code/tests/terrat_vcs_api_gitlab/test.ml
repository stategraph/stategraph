(* The call timeout the tests bound against.  It matches the shipped default of
   [TERRAT_VCS_CALL_TIMEOUT] so that the cases read the way a deployment
   behaves. *)
let max_wait = 20.0

let pause ?(status = 429) ?(now = 1000.0) headers =
  Terrat_vcs_api_gitlab.Rate_limit.Tests.pause ~headers ~status ~now ~max_wait

let assert_wait ~expected = function
  | `Wait w -> Oth.Assert.true_ (CCFloat.abs (w -. expected) < 0.001)
  | `Fail _ -> Oth.Assert.false_ "expected `Wait, got `Fail"
  | `No_wait -> Oth.Assert.false_ "expected `Wait, got `No_wait"

let assert_fail = function
  | `Fail _ -> ()
  | `Wait _ -> Oth.Assert.false_ "expected `Fail, got `Wait"
  | `No_wait -> Oth.Assert.false_ "expected `Fail, got `No_wait"

let assert_no_wait = function
  | `No_wait -> ()
  | `Wait _ -> Oth.Assert.false_ "expected `No_wait, got `Wait"
  | `Fail _ -> Oth.Assert.false_ "expected `No_wait, got `Fail"

let test_success_is_not_a_rate_limit =
  Oth.test ~name:"a 200 is not a rate limit" (fun _ ->
      assert_no_wait (pause ~status:200 [ ("ratelimit-remaining", "0") ]);
      ())

(* GitLab answers a rate limit with 429, so detecting 403 alone leaves the
   handling dead for the status that actually occurs. *)
let test_429_is_detected =
  Oth.test ~name:"a 429 with retry-after is a rate limit" (fun _ ->
      assert_wait ~expected:5.0 (pause ~status:429 [ ("retry-after", "5") ]);
      ())

let test_403_is_detected =
  Oth.test ~name:"a 403 with retry-after is a rate limit" (fun _ ->
      assert_wait ~expected:5.0 (pause ~status:403 [ ("retry-after", "5") ]);
      ())

let test_other_status_is_not_a_rate_limit =
  Oth.test ~name:"a 500 with retry-after is not a rate limit" (fun _ ->
      assert_no_wait (pause ~status:500 [ ("retry-after", "5") ]);
      ())

let test_retry_after_beyond_timeout_fails_fast =
  Oth.test ~name:"retry-after beyond the call timeout fails fast" (fun _ ->
      assert_fail (pause [ ("retry-after", "3600") ]);
      ())

(* The 60s substitute for an unreadable header is above the 20s call timeout on
   purpose: a wait we cannot read is a wait we will not gamble on. *)
let test_unparseable_retry_after_fails_fast =
  Oth.test ~name:"unparseable retry-after fails fast" (fun _ ->
      assert_fail (pause [ ("retry-after", "soon") ]);
      ())

let test_reset_within_timeout_waits =
  Oth.test ~name:"a reset inside the call timeout waits" (fun _ ->
      assert_wait
        ~expected:5.0
        (pause ~now:1000.0 [ ("ratelimit-remaining", "0"); ("ratelimit-reset", "1005") ]);
      ())

(* Without the old one-minute floor a reset that has already passed would be a
   negative sleep, so the wait is clamped at zero. *)
let test_reset_already_past_is_a_zero_wait =
  Oth.test ~name:"a reset already past is a zero wait, not a negative one" (fun _ ->
      assert_wait
        ~expected:0.0
        (pause ~now:1000.0 [ ("ratelimit-remaining", "0"); ("ratelimit-reset", "900") ]);
      ())

let test_reset_beyond_timeout_fails_fast =
  Oth.test ~name:"a reset beyond the call timeout fails fast" (fun _ ->
      assert_fail (pause ~now:1000.0 [ ("ratelimit-remaining", "0"); ("ratelimit-reset", "4600") ]);
      ())

let test_remaining_above_zero_is_not_a_rate_limit =
  Oth.test ~name:"remaining above zero is not a rate limit" (fun _ ->
      assert_no_wait
        (pause ~now:1000.0 [ ("ratelimit-remaining", "17"); ("ratelimit-reset", "4600") ]);
      ())

let test_headers_are_case_insensitive =
  Oth.test ~name:"header lookup ignores case" (fun _ ->
      assert_wait ~expected:5.0 (pause [ ("Retry-After", "5") ]);
      ())

(** The retry rule of the dispatch. A [Missing_response] whose status is a 5xx is the forge failing
    while it answers, and the dispatch tries it again; a 4xx among them is a verdict on the work,
    and a rate limit, a timeout and a successful call are not faults at all. *)

module Api = Terrat_vcs_api_gitlab

let missing ?(status = 502) body =
  Error
    (`Missing_response
       (Openapi.Response.make
          ~headers:[]
          ~request_uri:(Uri.of_string "https://gitlab.com/api/v4/projects/1/pipeline")
          ~status
          body))

let assert_retryable expected actual =
  Oth.Assert.eq ~eq:Bool.equal ~pp:Format.pp_print_bool expected actual

let test_unbound_5xx_is_retryable =
  Oth.test ~name:"a 5xx the client has no binding for is retried" (fun _ ->
      assert_retryable true (Api.retryable_missing_response (missing "gateway"));
      ())

let test_unbound_4xx_is_a_verdict =
  Oth.test ~name:"a 4xx the client has no binding for is not retried" (fun _ ->
      assert_retryable false (Api.retryable_missing_response (missing ~status:422 "nope"));
      ())

let test_timeout_is_not_retryable =
  Oth.test ~name:"a timeout is not retried" (fun _ ->
      assert_retryable false (Api.retryable_missing_response (Error `Timeout));
      ())

let test_rate_limit_is_not_retryable =
  Oth.test ~name:"a rate limit is not retried" (fun _ ->
      assert_retryable false (Api.retryable_missing_response (Error `Rate_limit_err));
      ())

let test_success_is_not_retryable =
  Oth.test ~name:"a successful call is not retried" (fun _ ->
      assert_retryable false (Api.retryable_missing_response (Ok ()));
      ())

(** The instance pins. The packed module aliases [update] and [decide] from
    {!Rate_limit.Tests.Instance}, and the injected [sleep] records instead of waiting, so the pins
    stay synchronous and never touch the wall clock. *)

(* A future run to completion on a fresh scheduler, so the pins stay synchronous tests. *)
let await future =
  match Abb.Scheduler.run_with_state (fun () -> future) with
  | `Det v -> v
  | `Exn (exn, _) -> raise exn
  | `Aborted -> Oth.Assert.false_ "scheduler aborted"

let instance ?(max_wait = max_wait) () =
  let waits = ref [] in
  let slept = ref [] in
  let record w which = which := w :: !which in
  let t =
    Terrat_vcs_api_gitlab.Rate_limit.Tests.Instance.create
      ~max_wait
      ~on_wait:(fun w -> record w waits)
      ~sleep:(fun w ->
        record w slept;
        Abb.Future.return ())
  in
  (t, waits, slept)

let decision_eq a b =
  match (a, b) with
  | `Cont, `Cont | `Rate_limit_exceeded, `Rate_limit_exceeded -> true
  | _, _ -> false

let assert_decision ~expected actual =
  Oth.Assert.eq
    ~eq:decision_eq
    ~pp:(fun fmt -> function
      | `Cont -> Format.fprintf fmt "`Cont"
      | `Rate_limit_exceeded -> Format.fprintf fmt "`Rate_limit_exceeded")
    expected
    actual

let assert_recorded ~expected actual =
  Oth.Assert.Eq.list
    ~eq:CCFloat.equal
    ~pp:(fun fmt w -> Format.fprintf fmt "%0.2f" w)
    ~expected
    ~actual

let test_cold_instance_continues =
  Oth.test ~name:"a cold instance answers `Cont" (fun _ ->
      let t, waits, slept = instance () in
      assert_decision
        ~expected:`Cont
        (await @@ Terrat_vcs_api_gitlab.Rate_limit.Tests.Instance.decide t);
      assert_recorded ~expected:[] !waits;
      assert_recorded ~expected:[] !slept;
      ())

(* The recording gate lives in [update]: a 200 that happens to carry exhausted
   [ratelimit-*] headers must not pace anything. *)
let test_update_records_only_a_rate_limit_status =
  Oth.test ~name:"a 200 with exhausted ratelimit headers paces nothing" (fun _ ->
      let t, waits, slept = instance () in
      Terrat_vcs_api_gitlab.Rate_limit.Tests.Instance.update
        t
        ~status:200
        ~headers:[ ("ratelimit-remaining", "0"); ("ratelimit-reset", "1005") ];
      assert_decision
        ~expected:`Cont
        (await @@ Terrat_vcs_api_gitlab.Rate_limit.Tests.Instance.decide t);
      assert_recorded ~expected:[] !waits;
      assert_recorded ~expected:[] !slept;
      ())

let test_a_wait_sleeps_and_reports_once =
  Oth.test ~name:"a taken wait sleeps and reports once through on_wait" (fun _ ->
      let t, waits, slept = instance () in
      Terrat_vcs_api_gitlab.Rate_limit.Tests.Instance.update
        t
        ~status:429
        ~headers:[ ("retry-after", "5") ];
      assert_decision
        ~expected:`Cont
        (await @@ Terrat_vcs_api_gitlab.Rate_limit.Tests.Instance.decide t);
      assert_recorded ~expected:[ 5.0 ] !waits;
      assert_recorded ~expected:[ 5.0 ] !slept;
      ())

let test_a_fail_sleeps_and_reports_nothing =
  Oth.test ~name:"a refused wait sleeps nothing and reports nothing" (fun _ ->
      let t, waits, slept = instance () in
      Terrat_vcs_api_gitlab.Rate_limit.Tests.Instance.update
        t
        ~status:429
        ~headers:[ ("retry-after", "3600") ];
      assert_decision
        ~expected:`Rate_limit_exceeded
        (await @@ Terrat_vcs_api_gitlab.Rate_limit.Tests.Instance.decide t);
      assert_recorded ~expected:[] !waits;
      assert_recorded ~expected:[] !slept;
      ())

(* The pause belongs to the request about to go out, so a second decide on the
   same state must not repeat it. *)
let test_the_pause_is_taken_once =
  Oth.test ~name:"a second decide on the same state asks for no pause" (fun _ ->
      let t, waits, slept = instance () in
      let decide = Terrat_vcs_api_gitlab.Rate_limit.Tests.Instance.decide in
      Terrat_vcs_api_gitlab.Rate_limit.Tests.Instance.update
        t
        ~status:429
        ~headers:[ ("retry-after", "5") ];
      assert_decision ~expected:`Cont (await @@ decide t);
      assert_decision ~expected:`Cont (await @@ decide t);
      assert_recorded ~expected:[ 5.0 ] !waits;
      assert_recorded ~expected:[ 5.0 ] !slept;
      ())

let mergeable ?(has_conflicts = Some false) detailed_merge_status =
  Terrat_vcs_api_gitlab.mergeable_of_status ~detailed_merge_status ~has_conflicts

let assert_mergeable expected actual =
  Oth.Assert.eq ~eq:(CCOption.equal CCBool.equal) ~pp:(CCOption.pp CCBool.pp) expected actual

let test_not_approved_is_mergeable =
  Oth.test ~name:"a merge request that waits for approval is mergeable" (fun _ ->
      assert_mergeable (Some true) (mergeable (Some "not_approved"));
      ())

(* GitLab runs the conflict check after the approval check, so a conflict can hide behind
   [not_approved]. *)
let test_conflict_behind_not_approved_is_not_mergeable =
  Oth.test ~name:"a conflict behind not_approved is not mergeable" (fun _ ->
      assert_mergeable (Some false) (mergeable ~has_conflicts:(Some true) (Some "not_approved"));
      ())

let test_conflict_is_not_mergeable =
  Oth.test ~name:"a conflict is not mergeable" (fun _ ->
      assert_mergeable (Some false) (mergeable ~has_conflicts:(Some true) (Some "conflict"));
      ())

let test_policy_statuses_are_mergeable =
  Oth.test ~name:"a policy status without a conflict is mergeable" (fun _ ->
      CCList.iter
        (fun status -> assert_mergeable (Some true) (mergeable (Some status)))
        [
          "mergeable";
          "ci_must_pass";
          "ci_still_running";
          "discussions_not_resolved";
          "draft_status";
          "requested_changes";
          "need_rebase";
          "blocked_status";
        ];
      ())

let test_merge_in_progress_has_no_verdict =
  Oth.test ~name:"no verdict while GitLab computes the merge" (fun _ ->
      CCList.iter
        (fun status -> assert_mergeable None (mergeable (Some status)))
        [ "preparing"; "checking"; "unchecked" ];
      ())

let test_missing_fields_have_no_verdict =
  Oth.test ~name:"no verdict without detailed_merge_status or has_conflicts" (fun _ ->
      assert_mergeable None (mergeable None);
      assert_mergeable None (mergeable ~has_conflicts:None (Some "mergeable"));
      ())

let () =
  Oth.run
    ~file:__FILE__
    ~setup:(fun () -> Ok ())
    ~teardown:(fun _ -> ())
    (fun _ ->
      Oth.serial
        [
          test_success_is_not_a_rate_limit;
          test_429_is_detected;
          test_403_is_detected;
          test_other_status_is_not_a_rate_limit;
          test_retry_after_beyond_timeout_fails_fast;
          test_unparseable_retry_after_fails_fast;
          test_reset_within_timeout_waits;
          test_reset_already_past_is_a_zero_wait;
          test_reset_beyond_timeout_fails_fast;
          test_remaining_above_zero_is_not_a_rate_limit;
          test_headers_are_case_insensitive;
          test_cold_instance_continues;
          test_update_records_only_a_rate_limit_status;
          test_a_wait_sleeps_and_reports_once;
          test_a_fail_sleeps_and_reports_nothing;
          test_the_pause_is_taken_once;
          test_not_approved_is_mergeable;
          test_conflict_behind_not_approved_is_not_mergeable;
          test_conflict_is_not_mergeable;
          test_policy_statuses_are_mergeable;
          test_merge_in_progress_has_no_verdict;
          test_missing_fields_have_no_verdict;
          test_unbound_5xx_is_retryable;
          test_unbound_4xx_is_a_verdict;
          test_timeout_is_not_retryable;
          test_rate_limit_is_not_retryable;
          test_success_is_not_retryable;
        ])

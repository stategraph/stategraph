module Make
    (S : Terrat_vcs_provider2.S)
    (Keys : module type of Terrat_vcs_event_evaluator2_targets.Make (S)) : sig
  module Builder : module type of Terrat_vcs_event_evaluator2_builder.Make (S)

  val run :
    name:string ->
    (Builder.Bs.state -> Builder.Bs.Fetcher.t -> ('v, Builder.err) result Abb.Future.t) ->
    Builder.Bs.key_repr list ->
    Builder.Bs.state ->
    Builder.Bs.Fetcher.t ->
    ('v, Builder.err) result Abb.Future.t

  (** Publish a comment, naming a failure as [`Publish_failure] so that the handler above can tell
      the user that the comment, and not the evaluation, is what failed. The success value passes
      through unchanged, so the seam stays polymorphic in it: the classic prepare that routes
      through this seam answers a [Classic_comment.t], not [unit]. *)
  val publish_comment' :
    ('msg -> ('a, [ `Error ]) result Abb.Future.t) ->
    'msg ->
    ('a, [> `Publish_failure ]) result Abb.Future.t

  (** Create commit checks, skipping the call entirely when there is nothing to create so that the
      commit checks are not dirtied. *)
  val create_commit_checks' :
    (S.Api.Ref.t ->
    Terrat_commit_check.t list ->
    (unit, Terrat_vcs_api.call_err) result Abb.Future.t) ->
    S.Api.Ref.t ->
    Terrat_commit_check.t list ->
    ( unit,
      [> `Vcs_api_err of string
      | `Vcs_api_rate_limit_err of string
      | `Vcs_api_timeout_err of string
      ] )
    result
    Abb.Future.t

  (** The task that publishes commit checks. The PR flow and the branch flow register the same task:
      the body is identical for the two, and the ref that receives the checks is an argument of the
      returned function. *)
  val create_commit_checks :
    Builder.Bs.key_repr list ->
    Builder.Bs.state ->
    Builder.Bs.Fetcher.t ->
    ( S.Api.Ref.t ->
      Terrat_commit_check.t list ->
      (unit, Terrat_vcs_api.call_err) result Abb.Future.t,
      Builder.err )
    result
    Abb.Future.t

  (** The paths whose contents differ between the stored tree of [base_ref] and the stored tree of
      the given ref, with the time of the query in the log. *)
  val query_repo_tree_changes :
    base_ref:S.Api.Ref.t ->
    Builder.Bs.state ->
    S.Db.t ->
    S.Api.Account.t ->
    S.Api.Ref.t ->
    (string list, [> `Error ]) result Abb.Future.t

  (** [abort_work_manifest s db work_manifest_id run_id] records [run_id] as the run of the work
      manifest and aborts it. A run that took a work manifest and cannot operate on it gives it
      back, thus the job can make its work again. Every abort of a taken work manifest goes through
      here, so that they all write the same state. *)
  val abort_work_manifest :
    Builder.Bs.state -> S.Db.t -> Uuidm.t -> string -> (unit, [> `Error ]) result Abb.Future.t

  (** The log form of a dirspace, [dir] and [workspace] joined by a colon. This is the string every
      staleness and selection log line carries, so it is written once: a replay of a log depends on
      it. It is {b not} {!Terrat_dirspace.show}, which is the derived record printer. *)
  val dirspace_str : Terrat_dirspace.t -> string

  (** {!dirspace_str} over a list, joined by [","]. *)
  val dirspaces_str : Terrat_dirspace.t list -> string

  (** The dirspaces of [config] that the given paths change. It uses the change match of a pull
      request diff, thus the file patterns and the dependencies of a dirspace count. *)
  val dirspaces_of_paths :
    Terrat_change_match3.Config.t -> string list -> Terrat_data.Dirspace_set.t

  (** Whether a dirspace run by [workflow] applies in parallel with the same dirspace of other pull
      requests, rather than behind their locks: the edition allows it, and the dirspace runs the
      Stategraph engine, whatever its lock policy. That is the engine of [workflow] or, for a
      dirspace that no workflow matches, the engine of [repo_config]. Nothing is recorded: the
      answer is read off the configuration each time it is asked. *)
  val stategraph_parallel_apply :
    'a Terrat_base_repo_config_v1.t -> Terrat_base_repo_config_v1.Workflows.Entry.t option -> bool

  (** The dirspaces of [dirspaceflows] that apply in parallel, by {!stategraph_parallel_apply}. *)
  val stategraph_parallel_apply_dirspaces :
    'a Terrat_base_repo_config_v1.t ->
    Terrat_change.Dirspaceflow.Workflow.t option Terrat_change.Dirspaceflow.t list ->
    Terrat_change.Dirspace.t list

  (** The same for the changes of a work manifest, which name their workflow by its index in the
      workflows of [repo_config]. *)
  val stategraph_parallel_apply_dirspaces_of_work_manifest :
    'a Terrat_base_repo_config_v1.t ->
    int option Terrat_change.Dirspaceflow.t list ->
    Terrat_change.Dirspace.t list

  (** Reserve, for the apply work manifest, the Stategraph transactions of the pull request's plans
      of [dirspaces], through [S.Stategraph]: from now until the apply commits them or the work
      manifest ends, Stategraph refuses an overlapping commit of another transaction. A failure is
      logged and not an error: the commit decides on its own without the reservation. *)
  val reserve_stategraph_plans :
    request_id:string ->
    S.Db.t ->
    'diff S.Api.Pull_request.t ->
    Uuidm.t ->
    Terrat_change.Dirspace.t list ->
    unit Abb.Future.t

  (** The work manifest is over: give back the transactions it reserved and did not commit, the
      counterpart of [reserve_stategraph_plans], and let go of the hold of the commit it made when
      its pull request is merged, closed or unlocked already (the apply a merge starts, or the apply
      a merge or a close raced, commits held with no merge to come). The same silence. *)
  val release_stategraph_reservation : request_id:string -> S.Db.t -> Uuidm.t -> unit Abb.Future.t

  (** Let go of the holds of the pull request's applies, through [S.Stategraph]: the pull request
      merged, was closed or was unlocked, so a plan made after its applies no longer reverts them,
      or no longer counts. A failure is logged and not an error: a hold this misses waits for
      [terrateam unlock]. *)
  val release_stategraph_holds :
    request_id:string -> S.Db.t -> S.Api.Repo.t -> S.Api.Pull_request.Id.t -> unit Abb.Future.t

  (** Unlock one id: the dirspace locks it names ([S.Db.unlock]) and, for a pull request, the holds
      of its applies ({!release_stategraph_holds}), as the runs before an unlock no longer count. *)
  val unlock :
    request_id:string ->
    S.Db.t ->
    S.Api.Repo.t ->
    S.Unlock_id.t ->
    (unit, [> `Error ]) result Abb.Future.t

  (** The hash of a repository config, the part of the key of a built config that follows the config
      the build used. *)
  val repo_config_hash : Terrat_base_repo_config_v1.raw Terrat_base_repo_config_v1.t -> string

  (** The key under which the config builder stores the config it built for [ref_] from
      [repo_config]. A built config belongs to a commit and to the config that the build read. *)
  val build_config_cache_ref :
    S.Api.Ref.t -> Terrat_base_repo_config_v1.raw Terrat_base_repo_config_v1.t -> S.Api.Ref.t

  (** [ensure_repo_tree ~missing_tree ~tree_builder ref_] is the decision of
      {!Terrat_vcs_event_evaluator2_repo_tree_gate.decide} for the tree of [ref_], carried out: on
      [Fetch] the tree is read from the forge and stored, and the answer is then [Use]. The answer
      is never [Fetch]. With [~tree_builder:true] only a tree the tree builder script made counts as
      stored, and the call does not wait for one.

      [fetch_failure] says what a read or a store that failed gives: with [`Fail] the error, and
      with [`Give_up] a log line and the answer [Give_up]. An error of any other step is an error
      with both. The call tries the read one time. With [`Give_up] the store runs in a savepoint,
      thus a store that failed leaves the transaction of the evaluation usable. *)
  val ensure_repo_tree :
    Builder.Bs.state ->
    client:S.Api.Client.t ->
    repo:S.Api.Repo.t ->
    missing_tree:[ `Fetch | `Unknown ] ->
    fetch_failure:[ `Fail | `Give_up ] ->
    tree_builder:bool ->
    account:S.Api.Account.t ->
    S.Api.Ref.t ->
    (Terrat_vcs_event_evaluator2_repo_tree_gate.t, Builder.err) result Abb.Future.t

  (** [changed_between ~from_ref ~to_ref] is the set of dirspaces of [config] with a file that
      changed between the two commits, or [None] when the two commits cannot be compared.

      A commit can move while a run operates, and only a change to the files of a dirspace makes the
      run stale (RFD 2356). The comparison reads the stored trees of the two commits and nothing
      else: a built config is not one of its inputs, and neither commit is replaced by another one.
      The answer is the answer of that exact pair, because a difference of content between two trees
      is not monotone in the commits between them: a push and its revert give the same content
      again, thus a wider range can report fewer changes and a narrower range can miss one. An
      answer that is not exact would therefore be able to hide a change.

      [missing_tree] says what to do with a tree that is not stored. With [`Fetch], and the tree
      builder off, the tree is read from the forge and stored. With [`Unknown], or with the tree
      builder on, no tree is read.

      A tree that is not stored answers [None], and every caller turns [None] into a stale verdict.
      A later plan or apply builds the tree, and a comparison after that can prove the change fresh
      again. The call never waits for a tree build or a config build: a caller that must answer now
      gets [None] instead. *)
  val changed_between :
    Builder.Bs.state ->
    client:S.Api.Client.t ->
    repo:S.Api.Repo.t ->
    missing_tree:[ `Fetch | `Unknown ] ->
    config:Terrat_change_match3.Config.t ->
    repo_config_raw:Terrat_base_repo_config_v1.raw Terrat_base_repo_config_v1.t ->
    account:S.Api.Account.t ->
    from_ref:S.Api.Ref.t ->
    to_ref:S.Api.Ref.t ->
    (Terrat_data.Dirspace_set.t option, Builder.err) result Abb.Future.t

  (** The dirspaces of the pull request that the job of the state does not run, and the state of
      each (RFD 2356).

      A push to an open pull request keeps the dirspaces whose files did not change, and runs
      nothing for them. Nothing else writes their state on the new head, thus this module computes
      the states, and {!store} writes them. A plan comment of a push carries the output of the plans
      that still count, and the render reads those states, thus a caller that publishes a comment
      stores the states first.

      {!query} answers [None] when the states do not apply: the context is a branch, which has no
      pull request, or the pull request is closed. *)
  module Kept : sig
    type t

    (** [also_in_job] are the dirspaces of work manifests that the job makes now, and that the work
        manifests of the job do not hold yet: they are run, thus not kept. *)
    val query :
      ?also_in_job:Terrat_dirspace.t list ->
      Builder.Bs.state ->
      Builder.Bs.Fetcher.t ->
      (t option, Builder.err) result Abb.Future.t

    (** Write the states of the dirspaces at [sha], the head of the pull request. A state which is
        already there keeps it, thus two callers of one head agree. *)
    val store :
      Builder.Bs.state ->
      Builder.Bs.Fetcher.t ->
      t ->
      sha:S.Api.Ref.t ->
      (unit, Builder.err) result Abb.Future.t

    (** The dirspaces whose newest plan still stands, and those which are applied. A dirspace whose
        plan is in flight is in {!val:kept_planned} too: it shows as planned while its plan runs. *)
    val kept_planned : t -> Terrat_dirspace.t list

    val kept_applied : t -> Terrat_dirspace.t list

    (** The dirspaces whose newest plan, and whose newest apply, failed. *)
    val failed_plans : t -> Terrat_data.Dirspace_set.t

    val failed_applies : t -> Terrat_data.Dirspace_set.t

    (** What the newest successful plan of each dirspace found, for the dirspaces which have one. *)
    val plan_changes : t -> [ `Changes | `No_changes ] Terrat_data.Dirspace_map.t

    (** The dirspaces with a plan that is queued or running now. *)
    val plan_in_flight : t -> Terrat_data.Dirspace_set.t

    (** [work_manifest t step dirspace] is the newest run of [dirspace] that its check of [step]
        links to: its newest plan, or its newest apply, or for an applied dirspace with no apply
        run, the plan that found no changes. *)
    val work_manifest : t -> Terrat_work_manifest3.Step.t -> Terrat_dirspace.t -> Uuidm.t option
  end

  (** [pending_apply_check ~config ~account ~repo ~apply_requirements ~replace_failed ~commit_checks
       matches] is the waiting [terrateam apply] check, when the repository asks for one and
      [commit_checks] has no [terrateam apply] check yet. The check holds the pull request until it
      is applied. A run that matches no dirspace gets none: it has nothing to wait for, and its
      apply check is created completed when the run finishes.

      With [replace_failed], a failed [terrateam apply] check counts as none, thus it waits again:
      the caller makes an apply, whose result decides the check. A plan leaves a failed check as it
      is. *)
  val pending_apply_check :
    config:S.Api.Config.t ->
    account:S.Api.Account.t ->
    repo:S.Api.Repo.t ->
    apply_requirements:Terrat_base_repo_config_v1.Apply_requirements.t ->
    replace_failed:bool ->
    commit_checks:Terrat_commit_check.t list ->
    'a list ->
    Terrat_commit_check.t list

  (** [failed_apply_check ~config ~account ~repo ~apply_requirements] is the failed
      [terrateam apply] check of a pull request whose apply failed, when the repository asks for a
      waiting one: the check that holds the pull request until it is applied says that the apply
      failed. The next apply writes it as waiting again ({!pending_apply_check}). *)
  val failed_apply_check :
    config:S.Api.Config.t ->
    account:S.Api.Account.t ->
    repo:S.Api.Repo.t ->
    apply_requirements:Terrat_base_repo_config_v1.Apply_requirements.t ->
    Terrat_commit_check.t list

  (** Create the completed [terrateam apply] commit check at the head of the pull request.

      A pull request that reached a noop still has to be mergeable, thus an operator who needs that
      check green to merge gets it even though no work was done. The caller decides that no work is
      left; this reads no matches of its own, so a caller that must not start a setup job can use
      it.

      [description] is the wording of the check. It is required, thus each caller states why the run
      closed; {!apply_check_description} computes it. *)
  val create_completed_apply_check :
    description:string ->
    Builder.Bs.state ->
    Builder.Bs.Fetcher.t ->
    (unit, Builder.err) result Abb.Future.t

  (** The wording of a completed apply check, from why the run closed. [`Changes]: a plan found
      changes and an apply applied them. [`No_changes]: every plan came back clean, thus nothing was
      applied, and the check says so rather than "Completed". [`Not_run]: no plan of the run is
      known, for instance because a precheck stopped the run; that is not a run without changes,
      thus it reads "Completed". Every writer of an apply check takes its wording from here, so they
      all agree.

      A check belongs to one head commit, thus the wording describes that head only. When an earlier
      head of the pull request was applied and a later push leaves every plan without changes, the
      check on the new head reads "No Changes"; the check on the earlier head keeps "Completed". A
      pull request that only deletes a directory plans and applies nothing, thus it reads "No
      Changes" too. *)
  val apply_check_description : [< `Changes | `No_changes | `Not_run ] -> string

  (** [autoplans ~is_draft_pr dirspace] answers whether an autoplan plans [dirspace]: its
      [when_modified] enables [autoplan], and also [autoplan_draft_pr] when the pull request is a
      draft. *)
  val autoplans : is_draft_pr:bool -> Terrat_change_match3.Dirspace_config.t -> bool

  (** The most recent successful plan and the most recent successful apply of each given dirspace of
      the context, timed and logged. *)
  val query_dirspace_runs_for_context :
    Builder.State.t ->
    S.Stacks.db ->
    (S.Api.Pull_request.Id.t, S.Api.Ref.t) Terrat_job_context.Context.t ->
    Terrat_change.Dirspace.t list ->
    (Terrat_vcs_provider2.Dirspace_runs.t list, [> `Error ]) result Abb.Future.t

  (** The comment, if any, to publish for an evaluation error. [None] means publish nothing: either
      nothing went wrong or the user has already been told. *)
  val msg_of_err : Builder.err -> Keys.msg option

  (** [announce s ~publish err] publishes the comment that [err] needs, if any, and answers the
      error that the handler returns. That error is [`Silent_failure] once the user was told, so a
      handler above does not tell them again. A comment that fails does not replace [err]. *)
  val announce :
    Builder.State.t ->
    publish:(Keys.msg -> (unit, Builder.err) result Abb.Future.t) ->
    Builder.err ->
    Builder.err Abb.Future.t

  (** [forward_std_keys s store] adds to [store] the values of the standard keys that the build of
      [s] computed, so that the next eval does not compute them again. An eval starts from the store
      it was made with, thus a value it does not get is computed again.

      A key is standard when it holds the same value for the whole of one event:
      - It is a function of a commit sha or of an account, and not of a branch name. The ref of a
        branch can move while a job operates, thus [branch_ref], [dest_branch_ref] and all that
        comes from them are not standard.
      - The evaluation does not write it. [commit_checks] and [work_manifests_for_job] change when
        the evaluation writes, thus they are not standard.
      - The forge does not change it during the event. The mergeable state of a pull request can
        change, thus it has a key of its own.

      The pull request is standard: an event reads it once. A caller that must know the head of a
      branch at a later time reads the forge again. [client] is not standard, because it is a handle
      and not a value. *)
  val forward_std_keys : Builder.State.t -> Builder.Hmap.t -> Builder.Hmap.t
end

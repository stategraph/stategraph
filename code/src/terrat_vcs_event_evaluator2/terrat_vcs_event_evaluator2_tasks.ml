module Fc = Abbs_fc
module Irm = Abbs_fc.Infix_result_monad
module Ee2_fc = Terrat_vcs_event_evaluator2_fc
module Tjc = Terrat_job_context
module Msg = Terrat_vcs_provider2.Msg
module Work_set = Terrat_vcs_event_evaluator2_work_set
module Merge_steps = Terrat_vcs_event_evaluator2_merge_steps
module Status_checks = Terrat_vcs_event_evaluator2_status_checks

(* Destination-branch match helpers, shared by the pull-request scope task
   [check_valid_destination_branch] and the push-scope registration in
   [eval_push_event].  Both are pure, so they live outside [Make]. *)
module Ds = Terrat_base_repo_config_v1.Destination_branches.Destination_branch

(* Turn a glob into lua pattern for checking.  We escape all lua pattern
   special characters "().%+-?[^$", turn * into ".*", and wrap the whole thing
   in ^ and $ to make it a complete string match. *)
let pattern_of_glob s =
  let len = CCString.length s in
  let b = Buffer.create len in
  Buffer.add_char b '^';
  for i = 0 to len - 1 do
    match CCString.get s i with
    | '*' -> Buffer.add_string b ".*"
    | ('(' | ')' | '.' | '%' | '+' | '-' | '?' | '[' | '^' | '$') as c ->
        Buffer.add_char b '%';
        Buffer.add_char b c
    | c -> Buffer.add_char b c
  done;
  Buffer.add_char b '$';
  let pattern = Buffer.contents b in
  CCOption.get_exn_or ("pattern_glob " ^ s ^ " " ^ pattern) (Lua_pattern.of_string pattern)

let rec eval_destination_branch_match dest_branch source_branch = function
  | [] -> Error `No_matching_dest_branch
  | { Ds.branch; source_branches } :: valid_branches -> (
      let branch_glob = pattern_of_glob (CCString.lowercase_ascii branch) in
      match Lua_pattern.find dest_branch branch_glob with
      | Some _ ->
          (* Partition the source branches into the not patterns and the
             positive patterns. *)
          let not_branches, branches =
            CCList.partition (CCString.prefix ~pre:"!") source_branches
          in
          (* Remove the exclamation point from the beginning as it's not
             actually part of the pattern. *)
          let not_branch_globs =
            CCList.map
              CCFun.(CCString.drop 1 %> CCString.lowercase_ascii %> pattern_of_glob)
              not_branches
          in
          let branch_globs =
            let branches =
              (* If there are not-branch globs, but branch globs is empty, that
                 implicitly means match anything on the positive branch.  If
                 not-branches are empty then take what is in branches, which
                 could be nothing. *)
              match (not_branch_globs, branches) with
              | _ :: _, [] -> [ "*" ]
              | _, branches -> branches
            in
            CCList.map CCFun.(CCString.lowercase_ascii %> pattern_of_glob) branches
          in
          (* The not patterns are an "and", as in success for the not patterns is
             that all of them do not match.

             The positive matches, however, are if any of them match. *)
          if
            CCList.for_all
              CCFun.(Lua_pattern.find source_branch %> CCOption.is_none)
              not_branch_globs
            && CCList.exists CCFun.(Lua_pattern.find source_branch %> CCOption.is_some) branch_globs
          then Ok ()
          else Error `No_matching_source_branch
      | None ->
          (* If the dest branch doesn't match this branch, then try the next *)
          eval_destination_branch_match dest_branch source_branch valid_branches)

module Make
    (S : Terrat_vcs_provider2.S)
    (Keys : module type of Terrat_vcs_event_evaluator2_targets.Make (S)) =
struct
  let src = Logs.Src.create ("vcs_event_evaluator2_tasks." ^ S.name)

  module Logs = (val Logs.src_log src : Logs.LOG)
  module Repo_tree_wm = Terrat_vcs_event_evaluator2_wm_sm_repo_tree.Make (S) (Keys)
  module Build_config_wm = Terrat_vcs_event_evaluator2_wm_sm_build_config.Make (S) (Keys)
  module Indexer_wm = Terrat_vcs_event_evaluator2_wm_sm_indexer.Make (S) (Keys)
  module Tf_op_wm = Terrat_vcs_event_evaluator2_wm_sm_tf_op.Make (S) (Keys)
  module Hmap = Keys.Hmap
  module Builder = Terrat_vcs_event_evaluator2_builder.Make (S)
  module Bs = Builder.Bs
  module Tasks_base = Terrat_vcs_event_evaluator2_tasks_base.Make (S) (Keys)
  module Tasks_pr = Terrat_vcs_event_evaluator2_tasks_pr.Make (S) (Keys)
  module Tasks_branch = Terrat_vcs_event_evaluator2_tasks_branch.Make (S) (Keys)

  let time_it s l f =
    Abbs_time_it.run (fun time -> Logs.info (fun m -> l m (Builder.log_id s) time)) f

  let repo_config_cache_key account repo ~dest_branch_name ~branch_name ref_ repo_config =
    S.Api.Account.to_string account
    ^ "."
    ^ S.Api.Repo.to_string repo
    ^ "."
    ^ S.Api.Ref.to_string ref_
    ^ ":"
    ^ S.Api.Ref.to_string dest_branch_name
    ^ ":"
    ^ S.Api.Ref.to_string branch_name
    ^ ":"
    ^ Tasks_base.repo_config_hash repo_config

  let update_job_state_completed s job_id db =
    time_it
      s
      (fun m log_id time ->
        m "%s : JOB : UPDATE_STATE : COMPLETED : job_id = %a : time=%f" log_id Uuidm.pp job_id time)
      (fun () ->
        S.Job_context.Job.update_state
          ~request_id:(Builder.log_id s)
          db
          ~job_id
          Tjc.Job.State.Completed)

  let update_job_state_failed s job_id db =
    time_it
      s
      (fun m log_id time ->
        m "%s : JOB : UPDATE_STATE : FAILED : job_id = %a : time=%f" log_id Uuidm.pp job_id time)
      (fun () ->
        S.Job_context.Job.update_state
          ~request_id:(Builder.log_id s)
          db
          ~job_id
          Tjc.Job.State.Failed)

  (* [write_end_state s job db] settles [job] with the verdict its run was recorded with when its
     result was published.  The read runs inside the transaction that writes, so the verdict it
     reads is the one the result comment was published with: one decision, one read.  A run that
     recorded no verdict -- it carries no parameter, or its result was superseded and never
     published -- completed. *)
  let write_end_state s job db =
    let request_id = Builder.log_id s in
    let module Wm = Terrat_work_manifest3 in
    let open Irm in
    S.Job_context.Job.query_force_fail ~request_id db ~job_id:job.Tjc.Job.id
    >>= function
    | true -> update_job_state_failed s job.Tjc.Job.id db
    | false -> (
        (* Two evaluations of one job can reach this at once: one creates a work manifest, and the
           other finds nothing left to do for the dirspaces it reads.  That one must not complete
           the job, because a result of a work manifest of a completed job answers nothing, thus
           the work manifest that still runs would never publish its result, and
           [abort_live_work_manifests_for_job] would abort it where it stands.  A live work
           manifest is the steady state of a job whose result has not come back, thus this stops
           no completion: the last result completes the job. *)
        S.Job_context.Job.query_work_manifests ~request_id db ~job_id:job.Tjc.Job.id ()
        >>= fun work_manifests ->
        match
          CCList.find_opt
            (fun wm ->
              match wm.Wm.state with
              | Wm.State.(Queued | Running) -> true
              | Wm.State.(Completed | Aborted) -> false)
            work_manifests
        with
        | Some wm ->
            Logs.info (fun m ->
                m
                  "%s : JOB : KEEP_RUNNING : job=%a : running_work_manifest=%a"
                  request_id
                  Uuidm.pp
                  job.Tjc.Job.id
                  Uuidm.pp
                  wm.Wm.id);
            Abbs_fc.return_ok ()
        | None -> update_job_state_completed s job.Tjc.Job.id db)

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

  (* The evaluation of an event of a work manifest works on the commits of that work manifest.  A
     head that moved since the work manifest was made can need a tree or a config that only a build
     makes, and a start or a result would wait for that build and answer nothing (RFD 2356).

     A drift reads the refs of its branch live, thus every drift work manifest is pinned.  A pull
     request is pinned for a plan or an apply only.  A setup work manifest of a pull request can be
     a work manifest of the destination branch, whose refs are not the refs of the pull request.
     The [branch_ref] of a merged pull request is its head, which never moves, and its work
     manifests run at the destination, thus only its working refs are pinned.  The live head of the
     pull request stays available through [Keys.pull_request].

     A plan or an apply is pinned as [Keys.Refs.Pinned_run], which forbids the creation of work.  A
     drift setup work manifest stays [Live]: its result creates the plan of the drift, at the commit
     of the build.  The pin stays in the evaluation of the event; the next layer and the completion
     of the job read the branch again. *)
  let pin_work_manifest_refs work_manifest store =
    let module Wm = Terrat_work_manifest3 in
    let run_refs =
      match work_manifest.Wm.steps with
      | [ Wm.Step.Plan ] | [ Wm.Step.Apply ] | [ Wm.Step.Unsafe_apply ] -> `Run
      | [] | Wm.Step.(Apply | Build_config | Build_tree | Index | Plan | Unsafe_apply) :: _ ->
          `Setup
    in
    let base_ref = work_manifest.Wm.base_ref in
    let branch_ref = work_manifest.Wm.branch_ref in
    match (work_manifest.Wm.target, run_refs) with
    | Terrat_vcs_provider2.Target.Drift _, _ ->
        store
        |> Keys.Key.add Keys.branch_ref (S.Api.Ref.of_string branch_ref)
        |> Keys.Key.add Keys.dest_branch_ref (S.Api.Ref.of_string base_ref)
        |> Keys.Key.add
             Keys.refs
             (match run_refs with
             | `Run -> Keys.Refs.Pinned_run
             | `Setup -> Keys.Refs.Live)
    | Terrat_vcs_provider2.Target.Pr _, `Setup -> store
    | Terrat_vcs_provider2.Target.Pr pull_request, `Run -> (
        let store =
          store
          |> Keys.Key.add Keys.working_branch_ref (S.Api.Ref.of_string branch_ref)
          |> Keys.Key.add Keys.dest_branch_ref (S.Api.Ref.of_string base_ref)
          |> Keys.Key.add Keys.refs Keys.Refs.Pinned_run
        in
        match S.Api.Pull_request.state pull_request with
        | Terrat_pull_request.State.(Open | Closed) ->
            Keys.Key.add Keys.branch_ref (S.Api.Ref.of_string branch_ref) store
        | Terrat_pull_request.State.Merged _ -> store)

  (* The store of [s] without the pin of [pin_work_manifest_refs]: the refs read the branches live
     again. *)
  let unpin_refs store =
    store
    |> Hmap.rem Keys.branch_ref
    |> Hmap.rem Keys.dest_branch_ref
    |> Hmap.rem Keys.working_branch_ref
    |> Hmap.rem Keys.refs

  let dirspace_of
      {
        Terrat_change_match3.Dirspace_config.dirspace;
        file_pattern_matcher = _;
        lock_branch_target = _;
        stack_config = _;
        stack_name = _;
        stack_paths = _;
        tags = _;
        when_modified = _;
      } =
    dirspace

  (* Only the applied dirspaces of the run have outputs to compare, and a run with no [outputs:]
     term compares none, thus it does not query them. *)
  let fetch_applied_outputs dirspace_outputs ~applied all_matches =
    match Work_set.uses_outputs all_matches with
    | false -> Abbs_fc.return_ok (CCFun.const `No_comparison)
    | true ->
        dirspace_outputs
          ~dirspaces:
            (all_matches
            |> CCList.flatten
            |> CCList.map dirspace_of
            |> CCList.filter (CCFun.flip Terrat_data.Dirspace_set.mem applied))

  module H = struct
    let complete_job s job fut =
      let open Abb.Future.Infix_monad in
      fut
      >>= function
      | (Ok () | Error `Noop) as ret ->
          let open Irm in
          Builder.run_db s ~f:(fun db -> write_end_state s job db) >>? fun () -> ret
      (* [`Rerun] rides alongside [`Suspend_eval]: neither is a failure, and
         marking the job failed for one would be unrecoverable, because the next
         pass finds the job already in a terminal state and gives up. *)
      | (Error (`Suspend_eval _) | Error (`Rerun _)) as err -> Abb.Future.return err
      | Error (#Builder.err as err) -> (
          Builder.run_db s ~f:(fun db -> update_job_state_failed s job.Tjc.Job.id db)
          >>= function
          | Ok () -> Abbs_fc.return_err err
          | Error (#Builder.err as err2) ->
              Logs.err (fun m -> m "%s : %a" (Builder.log_id s) Builder.pp_err err2);
              Abbs_fc.return_err err)
  end

  module Cache = struct
    module Key = struct
      type t = string * string [@@deriving show]
    end

    let load ~cache_key db =
      let open Abb.Future.Infix_monad in
      let kv = { Terrat_kv_store.db; user_caps = [] } in
      Terrat_kv_store.get ~key:cache_key kv
      >>= function
      | Ok (Some record) -> (
          match Terrat_kv_store.Record.data record with
          | `String sha256_hex -> (
              let data_cache_key = (fst cache_key ^ ".data", sha256_hex) in
              Terrat_kv_store.get ~key:data_cache_key kv
              >>= function
              | Ok _ as r -> Abb.Future.return r
              | Error (#Terrat_kv_store.err as err) -> Abbs_fc.return_err err)
          | _ -> Abbs_fc.return_ok None)
      | Ok None -> Abbs_fc.return_ok None
      | Error (#Terrat_kv_store.err as err) -> Abbs_fc.return_err err

    let store ~cache_key v db =
      let open Abb.Future.Infix_monad in
      let kv = { Terrat_kv_store.db; user_caps = [] } in
      let json_str = Yojson.Safe.to_string (Yojson.Safe.sort v) in
      let sha256_hex = Sha256.(to_hex (string json_str)) in
      let data_cache_key = (fst cache_key ^ ".data", sha256_hex) in
      Terrat_kv_store.get ~key:data_cache_key kv
      >>= (function
      | Ok (Some _) -> Abbs_fc.return_ok ()
      | Ok None -> (
          Terrat_kv_store.set ~key:data_cache_key v kv
          >>= function
          | Ok _ -> Abbs_fc.return_ok ()
          | Error (#Terrat_kv_store.err as err) -> Abbs_fc.return_err err)
      | Error (#Terrat_kv_store.err as err) -> Abbs_fc.return_err err)
      >>= function
      | Ok () -> (
          Terrat_kv_store.set ~key:cache_key (`String sha256_hex) kv
          >>= function
          | Ok _ -> Abbs_fc.return_ok ()
          | Error (#Terrat_kv_store.err as err) -> Abbs_fc.return_err err)
      | Error _ as err -> Abb.Future.return err

    (* Persist the fully-derived config to the repo_configs history so it can be
       analyzed by org/repo/branch over time. Failures here must not fail the
       evaluation, so errors are logged and swallowed. *)
    let write_config_history ~account ~repo ~branch ~sha repo_config_json s =
      let open Abb.Future.Infix_monad in
      Builder.run_db s ~f:(fun db ->
          S.Db.store_repo_config_history
            ~request_id:(Builder.log_id s)
            db
            account
            repo
            ~branch
            ~sha
            repo_config_json)
      >>= function
      | Ok () | Error `Closed -> Abbs_fc.return_ok ()
      | Error (#Builder.err as err) ->
          Logs.err (fun m ->
              m "%s : RECORD_REPO_CONFIG_HISTORY : %a" (Builder.log_id s) Builder.pp_err err);
          Abbs_fc.return_ok ()

    (* [record_history] carries the (account, repo, branch) identity to snapshot
       the derived config under. It is [Some] only on the full-index derive
       paths, so an empty-index intermediate never overwrites the canonical
       config for a given (repo, branch, sha). *)
    let derive
        ~cache_key
        ~record_history
        ~dest_branch_name
        ~branch_name
        ~branch_ref
        ~index
        ~repo_tree
        ~repo_config_raw
        s =
      let open Irm in
      Abbs_time_it.run
        (fun t ->
          Logs.info (fun m ->
              m
                "%s : derived_repo_config : derive : ref = %s : time=%f"
                (Builder.log_id s)
                (S.Api.Ref.to_string branch_ref)
                t))
        (fun () ->
          Abb.Thread.run (fun () ->
              Terrat_base_repo_config_v1.derive
                ~ctx:
                  (Terrat_base_repo_config_v1.Ctx.make
                     ~dest_branch:(S.Api.Ref.to_string dest_branch_name)
                     ~branch:(S.Api.Ref.to_string branch_name)
                     ())
                ~index
                ~file_list:repo_tree
                repo_config_raw))
      >>= fun repo_config ->
      let repo_config_json =
        Terrat_repo_config.Version_1.to_yojson
        @@ Terrat_base_repo_config_v1.to_version_1 repo_config
      in
      Builder.run_db s ~f:(store ~cache_key repo_config_json)
      >>= fun _ ->
      (match record_history with
        | Some (account, repo, branch) ->
            write_config_history ~account ~repo ~branch ~sha:branch_ref repo_config_json s
        | None -> Abbs_fc.return_ok ())
      >>| fun () -> repo_config

    let derived_repo_config
        ~cache_key
        ~record_history
        ~dest_branch_name
        ~branch_name
        ~branch_ref
        ~index
        ~repo_tree
        ~repo_config_raw
        s
        { Bs.Fetcher.fetch = _ } =
      let open Irm in
      Builder.run_db s ~f:(load ~cache_key)
      >>= function
      | Some repo_config_json -> (
          let module V1 = Terrat_base_repo_config_v1 in
          match V1.of_version_1_json_derived (Terrat_kv_store.Record.data repo_config_json) with
          | Ok repo_config -> Abbs_fc.return_ok repo_config
          | Error (#V1.of_version_1_json_err as err) ->
              Logs.err (fun m ->
                  m
                    "%s : OF_VERSION_1_DERIVED : %a"
                    (Builder.log_id s)
                    V1.pp_of_version_1_json_err
                    err);
              derive
                ~cache_key
                ~record_history
                ~dest_branch_name
                ~branch_name
                ~branch_ref
                ~index
                ~repo_tree
                ~repo_config_raw
                s)
      | None ->
          derive
            ~cache_key
            ~record_history
            ~dest_branch_name
            ~branch_name
            ~branch_ref
            ~index
            ~repo_tree
            ~repo_config_raw
            s
  end

  module Tasks = struct
    let run = Tasks_base.run

    let account_status =
      run ~name:"account_status" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.account
          >>= fun account ->
          Builder.run_db s ~f:(fun db ->
              time_it
                s
                (fun m log_id time ->
                  m
                    "%s : QUERY_ACCOUNT_STATUS : account = %s : time=%f"
                    log_id
                    (S.Api.Account.to_string account)
                    time)
                (fun () -> S.Db.query_account_status ~request_id:(Builder.log_id s) db account)))

    let publish_comment' f msg = Tasks_base.publish_comment' f msg

    let create_commit_checks' f branch_ref checks =
      Tasks_base.create_commit_checks' f branch_ref checks

    let target =
      run ~name:"target" (fun _s { Bs.Fetcher.fetch } ->
          let module C = Terrat_job_context.Context in
          let open Irm in
          fetch Keys.context
          >>= function
          | { C.scope = C.Scope.Pull_request _; _ } ->
              fetch Keys.pull_request
              >>| fun pull_request ->
              Terrat_vcs_provider2.Target.Pr (Terrat_pull_request.set_diff () @@ pull_request)
          | { C.scope = C.Scope.Branch (branch, _); _ } ->
              fetch Keys.repo
              >>| fun repo ->
              Terrat_vcs_provider2.Target.Drift { repo; branch = S.Api.Ref.to_string branch })

    let initiator =
      run ~name:"initiator" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.job
          >>| function
          | { Tjc.Job.initiator = Some user; _ } ->
              Terrat_work_manifest3.Initiator.User (S.Api.User.to_string user)
          | { Tjc.Job.initiator = None; _ } -> Terrat_work_manifest3.Initiator.System)

    let user =
      run ~name:"user" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.job >>| fun { Tjc.Job.initiator; _ } -> initiator)

    let client =
      run ~name:"client" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.account
          >>= fun account ->
          Builder.run_db s ~f:(fun db ->
              S.Api.create_client ~request_id:(Builder.log_id s) (Builder.State.config s) account db))

    let commit_checks = run ~name:"commit_checks" (fun _s _ -> Abbs_fc.return_ok [])

    let context_id =
      run ~name:"context_id" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.job >>| fun job -> job.Tjc.Job.context.Tjc.Context.id)

    let context =
      run ~name:"context" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.context_id
          >>= fun context_id ->
          Builder.run_db s ~f:(fun db ->
              time_it
                s
                (fun m log_id time ->
                  m "%s : QUERY_CONTEXT : context_id = %a : time=%f" log_id Uuidm.pp context_id time)
                (fun () -> S.Job_context.query ~request_id:(Builder.log_id s) db context_id))
          >>= function
          | Some context -> Abbs_fc.return_ok context
          | None -> assert false)

    let work_manifest_event =
      run ~name:"work_manifest_event" (fun _s { Bs.Fetcher.fetch = _ } ->
          (* This is a default value in case no work manifest event is set in the store
             by the runner. *)
          Abbs_fc.return_ok None)

    let work_manifests_for_job =
      run ~name:"work_manifests_for_job" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.job
          >>= fun job ->
          Builder.run_db s ~f:(fun db ->
              time_it
                s
                (fun m log_id time ->
                  m
                    "%s : QUERY_WORK_MANIFESTS : job_id = %a : time=%f"
                    log_id
                    Uuidm.pp
                    job.Tjc.Job.id
                    time)
                (fun () ->
                  S.Job_context.Job.query_work_manifests
                    ~request_id:(Builder.log_id s)
                    db
                    ~job_id:job.Tjc.Job.id
                    ())))

    let default_branch_sha =
      run ~name:"default_branch_sha" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.client
          >>= fun client ->
          fetch Keys.repo
          >>= fun repo ->
          time_it
            s
            (fun m log_id time ->
              m
                "%s : FETCH_REMOTE_REPO : repo = %s : time=%f"
                log_id
                (S.Api.Repo.to_string repo)
                time)
            (fun () -> S.Api.fetch_remote_repo ~request_id:(Builder.log_id s) client repo)
          >>= fun remote_repo ->
          let default_branch = S.Api.Remote_repo.default_branch remote_repo in
          time_it
            s
            (fun m log_id time ->
              m
                "%s : FETCH_REMOTE_SHA : repo = %s : branch = %s : time=%f"
                log_id
                (S.Api.Repo.to_string repo)
                (S.Api.Ref.to_string default_branch)
                time)
            (fun () ->
              S.Api.fetch_branch_sha ~request_id:(Builder.log_id s) client repo default_branch)
          >>? function
          | Some branch_sha -> Ok branch_sha
          | None -> Error (`Branch_not_found_err (S.Api.Ref.to_string default_branch)))

    let matches =
      run ~name:"matches" (fun s { Bs.Fetcher.fetch } ->
          let compute_matches
              ~repo_config:_
              ~tag_query
              ~out_of_change_applies
              ~diff
              ~repo_tree
              ~index:_
              () =
            let module Dc = Terrat_change_match3.Dirspace_config in
            let module Dir_set = Sln_set.String in
            let module Wm = Terrat_work_manifest3 in
            let open Irm in
            fetch Keys.synthesized_config
            >>= fun config ->
            fetch Keys.job
            >>= fun job ->
            fetch Keys.intra_pr_selection
            >>= fun intra_pr_selection ->
            fetch Keys.dirspace_outputs
            >>= fun dirspace_outputs ->
            fetch Keys.store_pruned_dirspaces
            >>= fun store_pruned_dirspaces ->
            let out_of_change_dirspace_configs =
              CCList.flat_map
                CCFun.(Terrat_change_match3.of_dirspace config %> CCOption.to_list)
                out_of_change_applies
            in
            let all_matches =
              Terrat_change_match3.match_diff_list
                ~force_matches:out_of_change_dirspace_configs
                config
                diff
            in
            (* A tag query which names dirspaces says what the user wants run, thus that work runs
               even when the files of those dirspaces did not change.  Any other query, and the
               empty query of a plain [terrateam plan], forces nothing: the defaults of the
               algorithm stay.  {!Terrat_tag_query.selects_dirspaces_only} holds that rule, and the
               same call chooses the operation below, thus the two answers cannot disagree. *)
            let force =
              match job.Tjc.Job.type_ with
              | Tjc.Job.Type_.Plan { tag_query; kind = None; parameters = _ }
                when Terrat_tag_query.selects_dirspaces_only tag_query ->
                  all_matches
                  |> CCList.flatten
                  |> CCList.filter (Terrat_change_match3.match_tag_query ~tag_query)
                  |> CCList.map (fun { Dc.dirspace; _ } -> dirspace)
                  |> Terrat_data.Dirspace_set.of_list
              | Tjc.Job.Type_.Plan _
              | Tjc.Job.Type_.Apply _
              | Tjc.Job.Type_.Autoapply
              | Tjc.Job.Type_.Autoplan
              | Tjc.Job.Type_.Gate_approval _
              | Tjc.Job.Type_.Help
              | Tjc.Job.Type_.Index
              | Tjc.Job.Type_.Repo_config
              | Tjc.Job.Type_.Unlock _
              | Tjc.Job.Type_.Push -> Terrat_data.Dirspace_set.empty
            in
            let dirspaces =
              all_matches |> CCList.flatten |> CCList.map (fun dc -> dc.Dc.dirspace)
            in
            intra_pr_selection ~dirspaces ~force
            >>= fun (selection, in_progress) ->
            let { Terrat_intra_pr_hash.Selection.to_run; out_of_order = _; applied } = selection in
            (* RFD 2108: a plain [terrateam plan] which found nothing to run resets the pull
               request.  [to_run] is empty on an empty [force] only when every dirspace of the run
               counts as applied or has a plan that still stands, which is the condition of the
               reset.  The selection then runs as if no dirspace had ever run: it is every
               dirspace of the run and nothing counts as applied, and [Work_set.make] below puts
               the run back together from its first layer.  The comment names no dirspace, thus
               [force] is empty and this is not the force path. *)
            (* An empty [to_run] while a plan of the pull request is in flight is a wait, not
               a nothing-to-run: the running plan will publish the comment and its dirspaces
               keep the plans they hold.  A reset there re-plans the dirspaces whose plans
               stand and duplicates the in-flight one (#3741: a [terrateam plan] three seconds
               behind a push's autoplan re-planned a dirspace the autoplan had kept). *)
            (* The reset decides what a job runs, thus it holds only before the job has made a
               plan work manifest.  A job is evaluated again for each result of its work manifests,
               and once its own plans found no changes [to_run] is empty because those dirspaces
               count as applied.  A layer continuation is a [Plan] with the empty query too, and at
               its start [to_run] holds the layer that [Work_set.next_round_ready] made ready. *)
            Builder.run_db s ~f:(fun db ->
                S.Job_context.Job.query_work_manifests
                  ~request_id:(Builder.log_id s)
                  db
                  ~job_id:job.Tjc.Job.id
                  ())
            >>= fun job_work_manifests ->
            let planned =
              CCList.exists
                (fun { Wm.steps; _ } -> CCList.mem ~eq:Wm.Step.equal Wm.Step.Plan steps)
                job_work_manifests
            in
            let plain_plan =
              match job.Tjc.Job.type_ with
              | Tjc.Job.Type_.Plan { tag_query; kind = None; parameters = _ } ->
                  Terrat_tag_query.is_empty tag_query
              | Tjc.Job.Type_.Plan _
              | Tjc.Job.Type_.Apply _
              | Tjc.Job.Type_.Autoapply
              | Tjc.Job.Type_.Autoplan
              | Tjc.Job.Type_.Gate_approval _
              | Tjc.Job.Type_.Help
              | Tjc.Job.Type_.Index
              | Tjc.Job.Type_.Repo_config
              | Tjc.Job.Type_.Unlock _
              | Tjc.Job.Type_.Push -> false
            in
            let reset = Work_set.resets_run ~plain_plan ~planned ~to_run ~in_progress in
            let to_run_list, applied = if reset then (dirspaces, []) else (to_run, applied) in
            Logs.info (fun m ->
                m
                  "%s : RFD2108_RESET : reset=%B : planned=%B : to_run=%s : in_progress=%s : \
                   dirspaces=%s"
                  (Builder.log_id s)
                  reset
                  planned
                  (Tasks_base.dirspaces_str to_run)
                  (Tasks_base.dirspaces_str (CCList.map fst in_progress))
                  (Tasks_base.dirspaces_str dirspaces));
            (* The files of a dirspace decide whether it is still applied, and no longer the sha of
               the work manifest.  Thus a push which does not touch a dirspace keeps it applied and
               the evaluation stays at the layer it reached. *)
            let applied_dirspaces = Terrat_data.Dirspace_set.of_list applied in
            fetch_applied_outputs dirspace_outputs ~applied:applied_dirspaces all_matches
            >>= fun outputs ->
            let file_changed =
              Terrat_change_match3.roots ~force_matches:out_of_change_dirspace_configs config diff
              |> CCList.map dirspace_of
              |> Terrat_data.Dirspace_set.of_list
            in
            let to_run = Terrat_data.Dirspace_set.of_list to_run_list in
            (* A dirspace of the run that is not in [to_run] has a good plan or counts as applied,
               thus it ran in this pull request.  With the dirspaces that an explicit plan names, these
               are what the user brought back into the run. *)
            let revived =
              all_matches
              |> CCList.flatten
              |> CCList.map dirspace_of
              |> Terrat_data.Dirspace_set.of_list
              |> CCFun.flip Terrat_data.Dirspace_set.diff to_run
              |> Terrat_data.Dirspace_set.union force
            in
            let dirs =
              all_matches
              |> CCList.flatten
              |> CCList.map
                   (fun
                     {
                       Terrat_change_match3.Dirspace_config.dirspace = { Terrat_dirspace.dir; _ };
                       _;
                     }
                   -> dir)
              |> Dir_set.of_list
            in
            let existing_dirs =
              Dir_set.filter
                (function
                  | "." ->
                      (* The root directory is always there, because...it
                     has to be. *)
                      true
                  | d ->
                      let d = d ^ "/" in
                      CCList.exists (CCString.prefix ~pre:d) repo_tree)
                dirs
            in
            let op =
              let module T = Tjc.Job.Type_ in
              (* Every [Plan] kind is listed rather than caught by a
                 wildcard, so adding a [Kind.t] forces a decision here instead
                 of quietly becoming a layer plan. *)
              match job.Tjc.Job.type_ with
              | T.Apply _ | T.Autoapply -> Work_set.Op.Apply
              | T.Plan { kind = Some (T.Kind.Drift _); tag_query = _; parameters = _ } ->
                  Work_set.Op.Drift_plan
              | T.Plan { kind = None; tag_query = _; parameters = _ }
                when Terrat_tag_query.selects_dirspaces_only tag_query ->
                  (* Only a query which names dirspaces reaches a dirspace which is applied
                     already.  Any other query takes the layer which runs next, which is what a
                     plain [terrateam plan] does. *)
                  Work_set.Op.Explicit_plan
              | T.Plan { kind = None; tag_query = _; parameters = _ }
              | T.Autoplan
              | T.Gate_approval _
              | T.Help
              | T.Index
              | T.Repo_config
              | T.Unlock _
              | T.Push -> Work_set.Op.Layer_plan
            in
            let { Work_set.working_set_matches; all_unapplied_matches; working_layer; pruned } =
              Work_set.make
                ~outputs
                ~file_changed
                ~revived
                ~config
                ~op
                ~tag_query
                ~applied:applied_dirspaces
                ~dir_exists:(CCFun.flip Dir_set.mem existing_dirs)
                ~all_matches
            in
            (* The record of the prune outlives the evaluation: a merged pull request keeps a lock
               for each dirspace of its run that nobody applied, and a pruned dirspace is one.  The
               write runs on every evaluation, including the evaluations that prune nothing, because
               it also forgets what the evaluation before it recorded.  A configuration that loses
               its [outputs:] term would otherwise keep the prune of the run that had it. *)
            store_pruned_dirspaces (Terrat_data.Dirspace_set.to_list pruned)
            >>| fun () ->
            (* A dirspace whose files did not change since its last good plan needs no new plan.
               An apply is not filtered this way: it runs what was planned, and not what
               changed. *)
            let working_set_matches, already_planned_matches, plan_in_progress_matches =
              match job.Tjc.Job.type_ with
              | Tjc.Job.Type_.(Autoplan | Plan _) ->
                  (* A dirspace that a plan of this pull request is planning now needs no work
                     from this job: the new plan neither plans it again nor aborts the plan it
                     would be planning, which is what makes a repeated [terrateam plan] a noop
                     instead of a restart.  Only the work of this job moves: [to_run] itself stays
                     as the rules computed it, so the reset of RFD 2108 and [revived] still see a
                     dirspace as unrun while its plan runs.  A dirspace the tag query names is not
                     spared, which is what the comment which offers that command promises. *)
                  let planned_now =
                    Terrat_intra_pr_hash.without_in_progress
                      ~in_progress
                      ~force
                      { selection with Terrat_intra_pr_hash.Selection.to_run = to_run_list }
                  in
                  let runs, spared =
                    CCList.partition
                      (fun { Dc.dirspace; _ } ->
                        Terrat_data.Dirspace_set.mem dirspace to_run
                        && Terrat_data.Dirspace_set.mem dirspace planned_now)
                      working_set_matches
                  in
                  (* A spared dirspace is one of two things, and the two answer a plan command
                     differently.  [to_run] holds the dirspaces with no plan that still stands,
                     thus a spared dirspace in [to_run] is one whose plan is in flight, and a
                     spared dirspace outside it is one whose plan is complete.  Both are
                     [already_planned_matches]: the caller splits them apart by membership in
                     [plan_in_progress_matches], so a dirspace whose plan is in flight has to be
                     in both lists. *)
                  let in_flight =
                    CCList.filter
                      (fun { Dc.dirspace; _ } -> Terrat_data.Dirspace_set.mem dirspace to_run)
                      spared
                  in
                  (runs, spared, in_flight)
              | Tjc.Job.Type_.Apply _
              | Tjc.Job.Type_.Autoapply
              | Tjc.Job.Type_.Gate_approval _
              | Tjc.Job.Type_.Help
              | Tjc.Job.Type_.Index
              | Tjc.Job.Type_.Repo_config
              | Tjc.Job.Type_.Unlock _
              | Tjc.Job.Type_.Push -> (working_set_matches, [], [])
            in
            let all_tag_query_matches =
              CCList.map
                (CCList.filter (Terrat_change_match3.match_tag_query ~tag_query))
                all_matches
            in
            ( working_set_matches,
              all_matches,
              all_tag_query_matches,
              all_unapplied_matches,
              working_layer,
              already_planned_matches,
              plan_in_progress_matches )
          in
          let go () =
            let module Tjc = Terrat_job_context in
            let open Irm in
            Ee2_fc.all3
              (fetch Keys.repo_config)
              (fetch Keys.repo_tree_branch)
              (fetch Keys.repo_index_branch)
            >>= fun (_repo_config, repo_tree, _repo_index) ->
            fetch Keys.out_of_change_applies
            >>= fun out_of_change_applies ->
            fetch Keys.dest_branch_name
            >>= fun _dest_branch_name ->
            fetch Keys.branch_name
            >>= fun _branch_name ->
            fetch Keys.job
            >>= fun job ->
            let tag_query =
              let module T = Tjc.Job.Type_ in
              match job.Tjc.Job.type_ with
              | T.Apply { tag_query; kind = _; force = _; parameters = _ }
              | T.Plan { tag_query; kind = _; parameters = _ } -> tag_query
              | T.Autoapply
              | T.Autoplan
              | T.Gate_approval _
              | T.Help
              | T.Index
              | T.Repo_config
              | T.Unlock _
              | T.Push -> Terrat_tag_query.any
            in
            fetch Keys.repo_index_branch
            >>= fun index ->
            fetch Keys.derived_repo_config
            >>= fun (_, repo_config) ->
            fetch Keys.changes
            >>= fun diff ->
            Abbs_time_it.run
              (fun t ->
                Logs.info (fun m -> m "%s : COMPUTE_APPROVED : time=%f" (Builder.log_id s) t))
              (fun () ->
                compute_matches
                  ~repo_config
                  ~tag_query
                  ~out_of_change_applies
                  ~diff
                  ~repo_tree
                  ~index
                  ())
            >>= fun ( working_set_matches,
                      all_matches,
                      all_tag_query_matches,
                      all_unapplied_matches,
                      working_layer,
                      already_planned_matches,
                      plan_in_progress_matches )
                  ->
            let module T = Tjc.Job.Type_ in
            match job.Tjc.Job.type_ with
            | T.Autoplan ->
                fetch Keys.is_draft_pr
                >>= fun is_draft_pr ->
                let working_set_matches =
                  CCList.filter (Tasks_base.autoplans ~is_draft_pr) working_set_matches
                in
                (* Which dirspaces still need a plan is the question
                   [intra_pr_selection] answers, and the filter above this match
                   has already applied that answer.  A second test of the same
                   question, against the sha of the newest work manifest, can
                   only take dirspaces away: a plan which the layers made stale
                   is a plan at the sha of the pull request, thus that test calls
                   it valid and the rewind never happens. *)
                Abbs_fc.return_ok
                  {
                    Keys.Matches.working_set_matches;
                    all_matches;
                    all_tag_query_matches;
                    all_unapplied_matches;
                    working_layer;
                    already_planned_matches;
                    plan_in_progress_matches;
                  }
            | T.Autoapply ->
                let module Dc = Terrat_change_match3.Dirspace_config in
                let working_set_matches = CCList.filter Dc.autoapply working_set_matches in
                Abbs_fc.return_ok
                  {
                    Keys.Matches.working_set_matches;
                    all_matches;
                    all_tag_query_matches;
                    all_unapplied_matches;
                    working_layer;
                    already_planned_matches;
                    plan_in_progress_matches;
                  }
            | T.Apply _ | T.Plan _ ->
                Abbs_fc.return_ok
                  {
                    Keys.Matches.working_set_matches;
                    all_matches;
                    all_tag_query_matches;
                    all_unapplied_matches;
                    working_layer;
                    already_planned_matches;
                    plan_in_progress_matches;
                  }
            | T.Gate_approval _ | T.Help | T.Index | T.Repo_config | T.Unlock _ | T.Push ->
                assert false
          in
          let open Irm in
          let module M = Keys.Matches in
          go ()
          >>| fun ({
                     M.working_set_matches;
                     all_matches;
                     all_unapplied_matches;
                     all_tag_query_matches;
                     working_layer;
                     already_planned_matches;
                     plan_in_progress_matches;
                   } as matches)
                ->
          let sum_layers = CCListLabels.fold_left ~init:0 ~f:(fun acc v -> acc + CCList.length v) in
          Logs.info (fun m ->
              m
                "%s : MATCHES : working_set_matches=%d"
                (Builder.log_id s)
                (CCList.length working_set_matches));
          Logs.info (fun m ->
              m "%s : MATCHES : all_matches=%d" (Builder.log_id s) (sum_layers all_matches));
          Logs.info (fun m ->
              m
                "%s : MATCHES : all_unapplied_matches=%d"
                (Builder.log_id s)
                (sum_layers all_unapplied_matches));
          Logs.info (fun m ->
              m
                "%s : MATCHES : all_tag_query_matches=%d"
                (Builder.log_id s)
                (sum_layers all_tag_query_matches));
          Logs.info (fun m ->
              m "%s : MATCHES : working_layer=%d" (Builder.log_id s) (CCList.length working_layer));
          Logs.info (fun m ->
              m "%s : MATCHES : num_layers=%d" (Builder.log_id s) (CCList.length all_matches));
          Logs.info (fun m ->
              m
                "%s : MATCHES : already_planned_matches=%d"
                (Builder.log_id s)
                (CCList.length already_planned_matches));
          Logs.info (fun m ->
              m
                "%s : MATCHES : plan_in_progress_matches=%d"
                (Builder.log_id s)
                (CCList.length plan_in_progress_matches));
          matches)

    let working_set_matches =
      run ~name:"working_set_matches" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.matches >>| fun { Keys.Matches.working_set_matches; _ } -> working_set_matches)

    let all_matches =
      run ~name:"all_matches" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.matches >>| fun { Keys.Matches.all_matches; _ } -> all_matches)

    (* The static configuration, never the one that the config builder makes: a work manifest can
       be made by a build config or tree builder run, thus a value that those runs make must not
       decide when the server aborts work manifests (RFD 2826). *)
    let work_manifest_start_timeout =
      run ~name:"work_manifest_start_timeout" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.repo_config_raw'
          >>| fun (_, repo_config) ->
          let wm = Terrat_base_repo_config_v1.work_manifests repo_config in
          wm.Terrat_base_repo_config_v1.Work_manifests.start_timeout)

    (* One value for every writer of a per-dirspace check of the pull request, so that the writers
       of one run type agree on whether the checks are created.

       The count of matches decides only above the cap, thus a repository that turns the checks off
       for both run types does not pay for it.  A match that the server cannot compute, for example
       for a deleted branch, does not stop the writers either: the setting alone answers then, as it
       did before the cap, so a failed run still reports its failure. *)
    let status_checks_enabled =
      run ~name:"status_checks_enabled" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          let module Dc = Terrat_change_match3.Dirspace_config in
          let module N = Terrat_base_repo_config_v1.Notifications in
          fetch Keys.repo_config
          >>= fun repo_config ->
          let notifications = Terrat_base_repo_config_v1.notifications repo_config in
          let setting = N.dirspace_status_checks_enabled notifications in
          if not (setting ~run:`Plan || setting ~run:`Apply) then Abbs_fc.return_ok setting
          else
            Abb.Future.map
              (function
                | Ok all_matches ->
                    let dirspaces =
                      CCList.map (CCList.map (fun dc -> dc.Dc.dirspace)) all_matches
                    in
                    let impacted_dirspaces = Status_checks.impacted_dirspaces dirspaces in
                    Ok (fun ~run -> Status_checks.enabled ~notifications ~impacted_dirspaces ~run)
                | Error ((`Noop | `Suspend_eval _ | `Rerun _) as err) -> Error err
                | Error _ -> Ok setting)
              (fetch Keys.all_matches))

    let all_unapplied_matches =
      run ~name:"all_unapplied_matches" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.matches
          >>| fun { Keys.Matches.all_unapplied_matches; _ } -> all_unapplied_matches)

    let all_tag_query_matches =
      run ~name:"all_tag_query_matches" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.matches
          >>| fun { Keys.Matches.all_tag_query_matches; _ } -> all_tag_query_matches)

    let working_layer =
      run ~name:"working_layer" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.matches >>| fun { Keys.Matches.working_layer; _ } -> working_layer)

    let already_planned_matches =
      run ~name:"already_planned_matches" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.matches
          >>| fun { Keys.Matches.already_planned_matches; _ } -> already_planned_matches)

    let plan_in_progress_matches =
      run ~name:"plan_in_progress_matches" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.matches
          >>| fun { Keys.Matches.plan_in_progress_matches; _ } -> plan_in_progress_matches)

    let repo_tree_branch_wm_completed =
      run ~name:"repo_tree_branch_wm_completed" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          fetch Keys.working_branch_ref
          >>= fun branch_ref ->
          fetch Keys.working_branch_name
          >>= fun branch ->
          Repo_tree_wm.run
            ~dest_branch_ref
            ~branch_ref
            ~branch
            ~name:"repo_tree_branch_wm"
            s
            fetcher)

    let built_repo_tree_branch =
      run ~name:"built_repo_tree_branch" (fun s { Bs.Fetcher.fetch } ->
          let module I = Terrat_api_components.Work_manifest_build_tree_result.Files.Items in
          let open Irm in
          fetch Keys.account
          >>= fun account ->
          fetch Keys.branch_ref
          >>= fun branch_ref ->
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          fetch Keys.repo_tree_branch_wm_completed
          >>= fun _ ->
          Builder.run_db s ~f:(fun db ->
              time_it
                s
                (fun m log_id time ->
                  m
                    "%s : QUERY_REPO_TREE : account = %s : branch_ref = %s : time=%f"
                    log_id
                    (S.Api.Account.to_string account)
                    (S.Api.Ref.to_string branch_ref)
                    time)
                (fun () ->
                  S.Db.query_repo_tree
                    ~request_id:(Builder.log_id s)
                    ~base_ref:dest_branch_ref
                    db
                    account
                    branch_ref))
          >>? function
          | Some tree -> Ok (CCList.map (fun { I.path; _ } -> path) tree)
          | None ->
              Logs.err (fun m -> m "%s : EXPECTED_BUILT_REPO_TREE" (Builder.log_id s));
              Error (`Msg_err "EXPECTED_BUILT_REPO_TREE"))

    let built_repo_config_branch_wm_completed =
      run ~name:"built_repo_config_branch_wm_completed" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          (* Ensure the tree is accessible, building if necessary *)
          fetch Keys.repo_tree_branch
          >>= fun _ ->
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          fetch Keys.working_branch_ref
          >>= fun branch_ref ->
          fetch Keys.repo_config_raw'
          >>= fun (_, repo_config_raw) ->
          let cache_ref = Tasks_base.build_config_cache_ref branch_ref repo_config_raw in
          fetch Keys.working_branch_name
          >>= fun branch ->
          Build_config_wm.run
            ~cache_ref
            ~dest_branch_ref
            ~branch_ref
            ~branch
            ~name:"repo_build_config_branch_wm"
            s
            fetcher)

    let compute_data_cache_key tree =
      let sorted_tree = Sln_list.String.sort tree in
      let tree_str = CCString.concat "," sorted_tree in
      let sha256_hex = Sha256.(to_hex (string tree_str)) in
      (("cache2.repo_tree.data", sha256_hex), sha256_hex)

    let store_data_chunks ~chunk_size kv data_cache_key tree =
      let open Abb.Future.Infix_monad in
      let to_yojson = [%to_yojson: string list] in
      Terrat_kv_store.get ~key:data_cache_key kv
      >>= function
      | Ok (Some _) -> Abbs_fc.return_ok ()
      | Ok None ->
          let chunks = CCList.chunks chunk_size tree in
          Fc.List_result.iter
            ~f:(fun (idx, files) ->
              let json = to_yojson files in
              Ee2_fc.ignore @@ Terrat_kv_store.set ~key:data_cache_key ~idx json kv
              >>= function
              | Ok _ as r -> Abb.Future.return r
              | Error (#Terrat_kv_store.err as err) -> Abbs_fc.return_err err)
            (CCList.combine (CCList.range' 0 (CCList.length chunks)) chunks)
      | Error (#Terrat_kv_store.err as err) -> Abbs_fc.return_err err

    let store_ref_key kv cache_key sha256_hex =
      let open Abb.Future.Infix_monad in
      Ee2_fc.ignore @@ Terrat_kv_store.set ~key:cache_key (`String sha256_hex) kv
      >>= function
      | Ok _ -> Abbs_fc.return_ok ()
      | Error (#Terrat_kv_store.err as err) -> Abbs_fc.return_err err

    let load_data_chunks kv data_cache_key =
      let open Abb.Future.Infix_monad in
      Terrat_kv_store.iter ~prefix:true ~limit:100000 ~key:data_cache_key kv
      >>= function
      | Ok [] -> Abbs_fc.return_ok None
      | Ok records ->
          Abbs_fc.return_ok
            (Some
               (CCList.flat_map
                  (fun r ->
                    CCResult.get_or_failwith
                    @@ [%of_yojson: string list]
                    @@ Terrat_kv_store.Record.data r)
                  records))
      | Error (#Terrat_kv_store.err as err) -> Abbs_fc.return_err err

    let store_cache_repo_tree ~log_name ~chunk_size cache_key s tree =
      Builder.run_db s ~f:(fun db ->
          let open Abb.Future.Infix_monad in
          let data_cache_key, sha256_hex = compute_data_cache_key tree in
          Logs.info (fun m ->
              m
                "%s : %s : STORE : cache_key = %a : data_cache_key = %a : num_files=%d"
                (Builder.log_id s)
                log_name
                Cache.Key.pp
                cache_key
                Cache.Key.pp
                data_cache_key
                (CCList.length tree));
          let kv = { Terrat_kv_store.db; user_caps = [] } in
          store_data_chunks ~chunk_size kv data_cache_key tree
          >>= function
          | Ok () -> store_ref_key kv cache_key sha256_hex
          | Error _ as err -> Abb.Future.return err)

    let load_cache_repo_tree ~log_name cache_key s =
      let open Irm in
      Builder.run_db s ~f:(fun db ->
          let open Abb.Future.Infix_monad in
          let kv = { Terrat_kv_store.db; user_caps = [] } in
          Terrat_kv_store.get ~key:cache_key kv
          >>= function
          | Ok None -> Abbs_fc.return_ok None
          | Ok (Some record) -> (
              match Terrat_kv_store.Record.data record with
              | `String sha256_hex ->
                  let data_cache_key = ("cache2.repo_tree.data", sha256_hex) in
                  load_data_chunks kv data_cache_key
              | _ -> Abbs_fc.return_ok None)
          | Error (#Terrat_kv_store.err as err) -> Abbs_fc.return_err err)
      >>| fun files ->
      Logs.info (fun m ->
          m
            "%s : %s : LOAD : cache_key = %a : num_files=%d"
            (Builder.log_id s)
            log_name
            Cache.Key.pp
            cache_key
            (CCOption.map_or ~default:0 CCList.length files));
      files

    (* A fetched tree carries an id per file.  A caller which asks only which files the tree holds
       keeps the paths. *)
    let paths_of_tree files =
      let module Files = Terrat_api_components.Work_manifest_build_tree_result.Files in
      CCList.map (fun { Files.Items.changed = _; id = _; path } -> path) files

    let repo_tree_branch =
      run ~name:"repo_tree_branch" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          let module V1 = Terrat_base_repo_config_v1 in
          fetch Keys.repo_config_raw'
          >>= fun (_, repo_config_raw) ->
          let tree_builder = V1.tree_builder repo_config_raw in
          if tree_builder.V1.Tree_builder.enabled then fetch Keys.built_repo_tree_branch
          else
            Ee2_fc.all4
              (fetch Keys.client)
              (fetch Keys.account)
              (fetch Keys.repo)
              (fetch Keys.branch_ref)
            >>= fun (client, account, repo, branch_ref) ->
            let cache_key =
              ( "cache2.repo_tree",
                S.Api.Account.to_string account
                ^ "."
                ^ S.Api.Repo.to_string repo
                ^ "."
                ^ S.Api.Ref.to_string branch_ref )
            in
            time_it
              s
              (fun m log_id time ->
                m
                  "%s : LOAD_CACHE_REPO_TREE : repo = %s : branch = %s : time=%f"
                  log_id
                  (S.Api.Repo.to_string repo)
                  (S.Api.Ref.to_string branch_ref)
                  time)
              (fun () ->
                (* The intra-pull-request hash check compares the tree of an earlier run with the
                   tree now, and it reads both out of [repo_trees].  The tree builder fills that
                   table; a fetched tree did not.  Ask the database first, because the cache below
                   holds the paths and not the ids: when the tree of this sha is not stored yet,
                   the cache cannot give what the store needs, so skip it and fetch. *)
                Builder.run_db s ~f:(fun db ->
                    S.Db.query_repo_tree_built
                      ~request_id:(Builder.log_id s)
                        (* The tree builder is off here, thus a tree of either producer answers. *)
                      ~script_only:false
                      db
                      account
                      branch_ref)
                >>= function
                | true -> load_cache_repo_tree ~log_name:"CACHE_REPO_TREE" cache_key s
                | false -> Abbs_fc.return_ok None)
            >>= function
            | Some repo_tree -> Abbs_fc.return_ok repo_tree
            | None ->
                time_it
                  s
                  (fun m log_id time ->
                    m
                      "%s : FETCH_TREE : repo = %s : branch = %s : time=%f"
                      log_id
                      (S.Api.Repo.to_string repo)
                      (S.Api.Ref.to_string branch_ref)
                      time)
                  (fun () -> S.Api.fetch_tree ~request_id:(Builder.log_id s) client repo branch_ref)
                >>= fun files ->
                time_it
                  s
                  (fun m log_id time ->
                    m
                      "%s : STORE_REPO_TREE_DB : repo = %s : branch = %s : time=%f"
                      log_id
                      (S.Api.Repo.to_string repo)
                      (S.Api.Ref.to_string branch_ref)
                      time)
                  (fun () ->
                    Builder.run_db s ~f:(fun db ->
                        S.Db.store_repo_tree
                          ~request_id:(Builder.log_id s)
                          ~built_by_script:false
                          db
                          account
                          branch_ref
                          files))
                >>= fun () ->
                let repo_tree = paths_of_tree files in
                time_it
                  s
                  (fun m log_id time ->
                    m
                      "%s : STORE_REPO_TREE : repo = %s : branch = %s : time=%f"
                      log_id
                      (S.Api.Repo.to_string repo)
                      (S.Api.Ref.to_string branch_ref)
                      time)
                  (fun () ->
                    store_cache_repo_tree
                      ~log_name:"CACHE_REPO_TREE"
                      ~chunk_size:2000
                      cache_key
                      s
                      repo_tree)
                >>| fun () -> repo_tree)

    let repo_tree_dest_branch_wm_completed =
      run ~name:"repo_tree_dest_branch_wm_completed" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          fetch Keys.dest_branch_name
          >>= fun branch ->
          Repo_tree_wm.run
            ~dest_branch_ref
            ~branch_ref:dest_branch_ref
            ~branch
            ~name:"repo_tree_dest_branch_wm"
            s
            fetcher)

    let built_repo_tree_dest_branch =
      run ~name:"built_repo_tree_dest_branch" (fun s { Bs.Fetcher.fetch } ->
          let module I = Terrat_api_components.Work_manifest_build_tree_result.Files.Items in
          let open Irm in
          fetch Keys.account
          >>= fun account ->
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          fetch Keys.repo_tree_dest_branch_wm_completed
          >>= fun _ ->
          Builder.run_db s ~f:(fun db ->
              time_it
                s
                (fun m log_id time ->
                  m
                    "%s : QUERY_REPO_TREE : account = %s : branch = %s : time=%f"
                    log_id
                    (S.Api.Account.to_string account)
                    (S.Api.Ref.to_string dest_branch_ref)
                    time)
                (fun () ->
                  S.Db.query_repo_tree ~request_id:(Builder.log_id s) db account dest_branch_ref))
          >>? function
          | Some tree -> Ok (CCList.map (fun { I.path; _ } -> path) tree)
          | None ->
              Logs.err (fun m -> m "%s : EXPECTED_BUILT_REPO_TREE_DEST_BRANCH" (Builder.log_id s));
              Error (`Msg_err "EXPECTED_BUILT_REPO_TREE_DEST_BRANCH"))

    let built_repo_config_dest_branch_wm_completed =
      run
        ~name:"built_repo_config_dest_branch_wm_completed"
        (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          (* Ensure the tree is accessible, building if necessary *)
          fetch Keys.repo_tree_dest_branch
          >>= fun _ ->
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          fetch Keys.repo_config_dest_branch_raw'
          >>= fun (_, repo_config_raw) ->
          let cache_ref = Tasks_base.build_config_cache_ref dest_branch_ref repo_config_raw in
          fetch Keys.dest_branch_name
          >>= fun branch ->
          Build_config_wm.run
            ~cache_ref
            ~dest_branch_ref
            ~branch_ref:dest_branch_ref
            ~branch
            ~name:"repo_build_config_dest_branch_wm"
            s
            fetcher)

    let built_repo_config_dest_branch =
      run ~name:"built_repo_config_dest_branch" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          let module V1 = Terrat_base_repo_config_v1 in
          fetch Keys.account
          >>= fun account ->
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          fetch Keys.repo_config_dest_branch_raw'
          >>= fun (_, repo_config_raw) ->
          let config_builder = V1.config_builder repo_config_raw in
          if config_builder.V1.Config_builder.enabled then
            let cache_ref = Tasks_base.build_config_cache_ref dest_branch_ref repo_config_raw in
            fetch Keys.built_repo_config_dest_branch_wm_completed
            >>= fun _ ->
            Builder.run_db s ~f:(fun db ->
                time_it
                  s
                  (fun m log_id time ->
                    m
                      "%s : QUERY_REPO_CONFIG : account = %s : branch = %s : time=%f"
                      log_id
                      (S.Api.Account.to_string account)
                      (S.Api.Ref.to_string dest_branch_ref)
                      time)
                  (fun () ->
                    S.Db.query_repo_config_json ~request_id:(Builder.log_id s) db account cache_ref))
          else Abbs_fc.return_ok None)

    let repo_tree_dest_branch =
      run ~name:"repo_tree_dest_branch" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          let module V1 = Terrat_base_repo_config_v1 in
          (* The tree of the working branch and the tree of the destination
             branch are compared through the ids that the tree builder script
             writes, so the same script has to build both.  That makes the tree
             builder of the working branch decide for the destination branch as
             well.  Asking the destination branch instead is what made a
             destination branch that does not enable the tree builder store no
             tree at all: every path of the working branch then had nothing to
             compare against and came back changed. *)
          fetch Keys.repo_config_raw'
          >>= fun (_, repo_config_raw) ->
          let tree_builder = V1.tree_builder repo_config_raw in
          if tree_builder.V1.Tree_builder.enabled then fetch Keys.built_repo_tree_dest_branch
          else
            Ee2_fc.all4
              (fetch Keys.client)
              (fetch Keys.account)
              (fetch Keys.repo)
              (fetch Keys.dest_branch_ref)
            >>= fun (client, account, repo, dest_branch_ref) ->
            let cache_key =
              ( "cache2.repo_tree",
                S.Api.Account.to_string account
                ^ "."
                ^ S.Api.Repo.to_string repo
                ^ "."
                ^ S.Api.Ref.to_string dest_branch_ref )
            in
            time_it
              s
              (fun m log_id time ->
                m
                  "%s : LOAD_CACHE_REPO_TREE_DEST_BRANCH : repo = %s : branch = %s : time=%f"
                  log_id
                  (S.Api.Repo.to_string repo)
                  (S.Api.Ref.to_string dest_branch_ref)
                  time)
              (fun () -> load_cache_repo_tree ~log_name:"CACHE_REPO_TREE_DEST_BRANCH" cache_key s)
            >>= function
            | Some repo_tree -> Abbs_fc.return_ok repo_tree
            | None ->
                time_it
                  s
                  (fun m log_id time ->
                    m
                      "%s : FETCH_TREE : repo = %s : branch = %s : time=%f"
                      log_id
                      (S.Api.Repo.to_string repo)
                      (S.Api.Ref.to_string dest_branch_ref)
                      time)
                  (fun () ->
                    S.Api.fetch_tree ~request_id:(Builder.log_id s) client repo dest_branch_ref)
                >>= fun files ->
                let repo_tree = paths_of_tree files in
                time_it
                  s
                  (fun m log_id time ->
                    m
                      "%s : STORE_REPO_TREE : repo = %s : branch = %s : time=%f"
                      log_id
                      (S.Api.Repo.to_string repo)
                      (S.Api.Ref.to_string dest_branch_ref)
                      time)
                  (fun () ->
                    store_cache_repo_tree
                      ~log_name:"CACHE_REPO_TREE_DEST_BRANCH"
                      ~chunk_size:2000
                      cache_key
                      s
                      repo_tree)
                >>| fun () -> repo_tree)

    let built_repo_config_branch =
      run ~name:"built_repo_config_branch" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          let module V1 = Terrat_base_repo_config_v1 in
          fetch Keys.account
          >>= fun account ->
          fetch Keys.branch_ref
          >>= fun branch_ref ->
          fetch Keys.repo_config_raw'
          >>= fun (_, repo_config_raw) ->
          let config_builder = V1.config_builder repo_config_raw in
          if config_builder.V1.Config_builder.enabled then
            let cache_ref = Tasks_base.build_config_cache_ref branch_ref repo_config_raw in
            fetch Keys.built_repo_config_branch_wm_completed
            >>= fun _ ->
            Builder.run_db s ~f:(fun db ->
                time_it
                  s
                  (fun m log_id time ->
                    m
                      "%s : QUERY_REPO_CONFIG : account = %s : branch = %s : time=%f"
                      log_id
                      (S.Api.Account.to_string account)
                      (S.Api.Ref.to_string branch_ref)
                      time)
                  (fun () ->
                    S.Db.query_repo_config_json ~request_id:(Builder.log_id s) db account cache_ref))
          else Abbs_fc.return_ok None)

    (* Only an entry point that drives the commit-and-rerun loop seeds this.
       Everywhere else the answer is "no re-runs have happened".  Giving the key
       a task rather than making all dozen entry points seed it means a [fetch]
       from any evaluation succeeds: a key with neither a store value nor a task
       raises [Failure "Missing_dep_err ..."] out of [Builder.State.get_k],
       which surfaces to the user as an opaque internal error. *)
    let reruns = run ~name:"reruns" (fun _ _ -> Abbs_fc.return_ok [])
    let refs = run ~name:"refs" (fun _ _ -> Abbs_fc.return_ok Keys.Refs.Live)

    let repo_config_system_defaults =
      run ~name:"repo_config_system_defaults" (fun s _ ->
          let module V1 = Terrat_base_repo_config_v1 in
          match Terrat_config.infracost @@ S.Api.Config.config @@ Builder.State.config s with
          | Some _ -> Abbs_fc.return_ok V1.default
          | None ->
              let system_defaults =
                {
                  (V1.to_view V1.default) with
                  V1.View.cost_estimation = V1.Cost_estimation.make ~enabled:false ();
                }
              in
              Abbs_fc.return_ok (V1.of_view system_defaults))

    let repo_config_raw' =
      run ~name:"repo_config_raw'" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          Ee2_fc.all4
            (fetch Keys.client)
            (fetch Keys.branch_ref)
            (fetch Keys.repo_config_system_defaults)
            (fetch Keys.repo)
          >>= fun (client, branch_ref, system_defaults, repo) ->
          time_it
            s
            (fun m log_id time ->
              m
                "%s : REPO_CONFIG : FETCH_WITH_PROVENANCE : repo = %s : branch = %s : time=%f"
                log_id
                (S.Api.Repo.to_string repo)
                (S.Api.Ref.to_string branch_ref)
                time)
            (fun () ->
              S.Repo_config.fetch_with_provenance
                ~system_defaults
                (Builder.log_id s)
                client
                repo
                branch_ref))

    let repo_config_raw =
      run ~name:"repo_config_raw" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          Ee2_fc.all5
            (fetch Keys.client)
            (fetch Keys.branch_ref)
            (fetch Keys.repo_config_system_defaults)
            (fetch Keys.repo)
            (fetch Keys.built_repo_config_branch)
          >>= fun (client, branch_ref, system_defaults, repo, built_config) ->
          time_it
            s
            (fun m log_id time ->
              m
                "%s : REPO_CONFIG : FETCH_WITH_PROVENANCE : repo = %s : branch = %s : time=%f"
                log_id
                (S.Api.Repo.to_string repo)
                (S.Api.Ref.to_string branch_ref)
                time)
            (fun () ->
              S.Repo_config.fetch_with_provenance
                ?built_config
                ~system_defaults
                (Builder.log_id s)
                client
                repo
                branch_ref))

    let derived_repo_config_empty_index =
      run ~name:"derived_repo_config_empty_index" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          Ee2_fc.all2 (fetch Keys.repo_config_raw) (fetch Keys.repo_tree_branch)
          >>= fun ((provenance, repo_config_raw), repo_tree) ->
          fetch Keys.dest_branch_name
          >>= fun dest_branch_name ->
          fetch Keys.branch_name
          >>= fun branch_name ->
          fetch Keys.account
          >>= fun account ->
          fetch Keys.repo
          >>= fun repo ->
          fetch Keys.branch_ref
          >>= fun branch_ref ->
          let cache_key =
            ( "cache2.derived_repo_config_empty_index",
              repo_config_cache_key
                account
                repo
                ~dest_branch_name
                ~branch_name
                branch_ref
                repo_config_raw )
          in
          Cache.derived_repo_config
            ~cache_key
            ~record_history:None
            ~dest_branch_name
            ~branch_name
            ~branch_ref
            ~index:Terrat_base_repo_config_v1.Index.empty
            ~repo_tree
            ~repo_config_raw
            s
            fetcher
          >>| fun repo_config -> (provenance, repo_config))

    let derived_repo_config =
      run ~name:"derived_repo_config" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          Ee2_fc.all2 (fetch Keys.repo_config_raw) (fetch Keys.repo_tree_branch)
          >>= fun ((provenance, repo_config_raw), repo_tree) ->
          fetch Keys.dest_branch_name
          >>= fun dest_branch_name ->
          fetch Keys.branch_name
          >>= fun branch_name ->
          fetch Keys.repo_index_branch
          >>= fun index ->
          fetch Keys.account
          >>= fun account ->
          fetch Keys.repo
          >>= fun repo ->
          fetch Keys.branch_ref
          >>= fun branch_ref ->
          let cache_key =
            ( "cache2.derived_repo_config",
              repo_config_cache_key
                account
                repo
                ~dest_branch_name
                ~branch_name
                branch_ref
                repo_config_raw )
          in
          Cache.derived_repo_config
            ~cache_key
            ~record_history:(Some (account, repo, branch_name))
            ~dest_branch_name
            ~branch_name
            ~branch_ref
            ~index
            ~repo_tree
            ~repo_config_raw
            s
            fetcher
          >>| fun repo_config -> (provenance, repo_config))

    let repo_config_with_provenance =
      run ~name:"repo_config_with_provenance" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.derived_repo_config
          >>= fun repo_config -> fetch Keys.synthesized_config >>| fun _ -> repo_config)

    let synthesized_config_empty_index =
      run ~name:"synthesized_config_empty_index" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.repo_tree_branch
          >>= fun _repo_tree ->
          fetch Keys.derived_repo_config_empty_index
          >>? fun (_provenance, repo_config) ->
          match
            Terrat_change_match3.synthesize_config
              ~index:Terrat_base_repo_config_v1.Index.empty
              repo_config
          with
          | Ok synthesized_config -> Ok synthesized_config
          | Error (#Terrat_change_match3.synthesize_config_err as err) -> Error err)

    let synthesized_config =
      run ~name:"synthesized_config" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.repo_tree_branch
          >>= fun _repo_tree ->
          fetch Keys.repo_index_branch
          >>= fun index ->
          fetch Keys.derived_repo_config
          >>? fun (_provenance, repo_config) ->
          match Terrat_change_match3.synthesize_config ~index repo_config with
          | Ok synthesized_config -> Ok synthesized_config
          | Error (#Terrat_change_match3.synthesize_config_err as err) -> Error err)

    let repo_config =
      run ~name:"repo_config" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.repo_config_with_provenance >>| fun (_, repo_config) -> repo_config)

    (* Repo config dest branch *)
    let repo_config_dest_branch_raw' =
      run ~name:"repo_config_dest_branch_raw'" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          Ee2_fc.all4
            (fetch Keys.client)
            (fetch Keys.dest_branch_ref)
            (fetch Keys.repo_config_system_defaults)
            (fetch Keys.repo)
          >>= fun (client, dest_branch_ref, system_defaults, repo) ->
          time_it
            s
            (fun m log_id time ->
              m
                "%s : REPO_CONFIG : FETCH_WITH_PROVENANCE : repo = %s : branch = %s : time=%f"
                log_id
                (S.Api.Repo.to_string repo)
                (S.Api.Ref.to_string dest_branch_ref)
                time)
            (fun () ->
              S.Repo_config.fetch_with_provenance
                ~system_defaults
                (Builder.log_id s)
                client
                repo
                dest_branch_ref))

    let repo_config_dest_branch_raw =
      run ~name:"repo_config_dest_branch_raw" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          Ee2_fc.all5
            (fetch Keys.client)
            (fetch Keys.dest_branch_ref)
            (fetch Keys.repo_config_system_defaults)
            (fetch Keys.repo)
            (fetch Keys.built_repo_config_dest_branch)
          >>= fun (client, dest_branch_ref, system_defaults, repo, built_config) ->
          time_it
            s
            (fun m log_id time ->
              m
                "%s : REPO_CONFIG : FETCH_WITH_PROVENANCE : repo = %s : branch = %s : time=%f"
                log_id
                (S.Api.Repo.to_string repo)
                (S.Api.Ref.to_string dest_branch_ref)
                time)
            (fun () ->
              S.Repo_config.fetch_with_provenance
                ?built_config
                ~system_defaults
                (Builder.log_id s)
                client
                repo
                dest_branch_ref))

    let derived_repo_config_dest_branch_empty_index =
      run
        ~name:"derived_repo_config_dest_branch_empty_index"
        (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          Ee2_fc.all2 (fetch Keys.repo_config_dest_branch_raw) (fetch Keys.repo_tree_dest_branch)
          >>= fun ((provenance, repo_config_raw), repo_tree) ->
          fetch Keys.dest_branch_name
          >>= fun dest_branch_name ->
          fetch Keys.branch_name
          >>= fun branch_name ->
          fetch Keys.account
          >>= fun account ->
          fetch Keys.repo
          >>= fun repo ->
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          let cache_key =
            ( "cache2.repo_config_empty_index",
              repo_config_cache_key
                account
                repo
                ~dest_branch_name
                ~branch_name
                dest_branch_ref
                repo_config_raw )
          in
          Cache.derived_repo_config
            ~cache_key
            ~record_history:None
            ~dest_branch_name
            ~branch_name
            ~branch_ref:dest_branch_ref
            ~index:Terrat_base_repo_config_v1.Index.empty
            ~repo_tree
            ~repo_config_raw
            s
            fetcher
          >>| fun repo_config -> (provenance, repo_config))

    let derived_repo_config_dest_branch =
      run ~name:"derived_repo_config_dest_branch" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          Ee2_fc.all2 (fetch Keys.repo_config_dest_branch_raw) (fetch Keys.repo_tree_dest_branch)
          >>= fun ((provenance, repo_config_raw), repo_tree) ->
          fetch Keys.dest_branch_name
          >>= fun dest_branch_name ->
          fetch Keys.branch_name
          >>= fun branch_name ->
          fetch Keys.repo_index_dest_branch
          >>= fun index ->
          fetch Keys.account
          >>= fun account ->
          fetch Keys.repo
          >>= fun repo ->
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          let cache_key =
            ( "cache2.derived_repo_config_dest_branch",
              repo_config_cache_key
                account
                repo
                ~dest_branch_name
                ~branch_name
                dest_branch_ref
                repo_config_raw )
          in
          Cache.derived_repo_config
            ~cache_key
            ~record_history:(Some (account, repo, dest_branch_name))
            ~dest_branch_name
            ~branch_name
            ~branch_ref:dest_branch_ref
            ~index
            ~repo_tree
            ~repo_config_raw
            s
            fetcher
          >>| fun repo_config -> (provenance, repo_config))

    let repo_config_dest_branch_with_provenance =
      run ~name:"repo_config_dest_branch_with_provenance" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.derived_repo_config_dest_branch
          >>= fun repo_config -> fetch Keys.synthesized_config_dest_branch >>| fun _ -> repo_config)

    let synthesized_config_dest_branch_empty_index =
      run ~name:"synthesized_config_dest_branch_empty_index" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.repo_tree_dest_branch
          >>= fun _repo_tree ->
          fetch Keys.derived_repo_config_dest_branch_empty_index
          >>? fun (_provenance, repo_config) ->
          match
            Terrat_change_match3.synthesize_config
              ~index:Terrat_base_repo_config_v1.Index.empty
              repo_config
          with
          | Ok synthesized_config -> Ok synthesized_config
          | Error (#Terrat_change_match3.synthesize_config_err as err) -> Error err)

    let synthesized_config_dest_branch =
      run ~name:"synthesized_config_dest_branch" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.repo_tree_dest_branch
          >>= fun _repo_tree ->
          fetch Keys.repo_index_dest_branch
          >>= fun index ->
          fetch Keys.derived_repo_config_dest_branch
          >>? fun (_provenance, repo_config) ->
          match Terrat_change_match3.synthesize_config ~index repo_config with
          | Ok synthesized_config -> Ok synthesized_config
          | Error (#Terrat_change_match3.synthesize_config_err as err) -> Error err)

    let repo_config_dest_branch =
      run ~name:"repo_config_dest_branch" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.repo_config_dest_branch_with_provenance >>| fun (_, repo_config) -> repo_config)

    let repo_index_branch_wm_completed =
      run ~name:"repo_index_branch_wm_completed" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          fetch Keys.working_branch_ref
          >>= fun branch_ref ->
          fetch Keys.working_branch_name
          >>= fun branch ->
          Indexer_wm.run ~dest_branch_ref ~branch_ref ~branch ~name:"repo_index_branch_wm" s fetcher)

    let built_repo_index_branch =
      run ~name:"built_repo_index_branch" (fun s { Bs.Fetcher.fetch } ->
          (* TODO: Handle failed index *)
          let module I = Terrat_vcs_provider2.Index in
          let open Irm in
          fetch Keys.account
          >>= fun account ->
          fetch Keys.working_branch_ref
          >>= fun working_branch_ref ->
          fetch Keys.dest_branch_ref
          >>= fun _dest_branch_ref ->
          fetch Keys.branch_ref
          >>= fun _branch_ref ->
          Ee2_fc.all3
            (fetch Keys.repo_config_raw)
            (fetch Keys.repo_tree_branch)
            (fetch Keys.synthesized_config_empty_index)
          >>= fun ((_, _repo_config_raw), repo_tree, config) ->
          Abbs_time_it.run
            (fun t -> Logs.info (fun m -> m "%s : MATCH_DIFF_LIST : time=%f" (Builder.log_id s) t))
            (fun () ->
              Abbs_fc.to_result
              @@ Abb.Thread.run (fun () ->
                  CCList.filter
                    (Terrat_change_match3.match_tag_query ~tag_query:Terrat_tag_query.any)
                    (CCList.flatten
                       (Terrat_change_match3.match_diff_list
                          config
                          (CCList.map
                             (fun filename -> Terrat_change.Diff.(Change { filename }))
                             repo_tree)))))
          >>= function
          | [] -> Abbs_fc.return_ok Terrat_base_repo_config_v1.Index.empty
          | _ -> (
              fetch Keys.repo_index_branch_wm_completed
              >>= fun _ ->
              Builder.run_db s ~f:(fun db ->
                  time_it
                    s
                    (fun m log_id time ->
                      m
                        "%s : QUERY_INDEX : account = %s ; branch = %s : time=%f"
                        log_id
                        (S.Api.Account.to_string account)
                        (S.Api.Ref.to_string working_branch_ref)
                        time)
                    (fun () ->
                      S.Db.query_index ~request_id:(Builder.log_id s) db account working_branch_ref))
              >>? function
              | Some { I.index; _ } -> Ok index
              | None -> Error (`Msg_err "MISSING_REPO_CONFIG_INDEX_DESPITE_WM_COMPLETED")))

    let repo_index_branch =
      run ~name:"repo_index_branch" (fun _s { Bs.Fetcher.fetch } ->
          let module V1 = Terrat_base_repo_config_v1 in
          let open Irm in
          fetch Keys.dest_branch_name
          >>= fun dest_branch_name ->
          fetch Keys.working_branch_name
          >>= fun working_branch_name ->
          if
            CCString.equal
              (S.Api.Ref.to_string dest_branch_name)
              (S.Api.Ref.to_string working_branch_name)
          then fetch Keys.repo_index_dest_branch
          else
            fetch Keys.repo_config_raw
            >>= fun (_, repo_config_raw) ->
            let indexer = V1.indexer repo_config_raw in
            if indexer.V1.Indexer.enabled then fetch Keys.built_repo_index_branch
            else Abbs_fc.return_ok V1.Index.empty)

    let repo_index_dest_branch_wm_completed =
      run ~name:"repo_index_dest_branch_wm_completed" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          fetch Keys.dest_branch_name
          >>= fun branch ->
          Indexer_wm.run
            ~dest_branch_ref
            ~branch_ref:dest_branch_ref
            ~branch
            ~name:"repo_index_dest_branch_wm"
            s
            fetcher)

    let built_repo_index_dest_branch =
      run ~name:"built_repo_index_dest_branch" (fun s { Bs.Fetcher.fetch } ->
          (* TODO: Handle failed index *)
          let module I = Terrat_vcs_provider2.Index in
          let open Irm in
          fetch Keys.account
          >>= fun account ->
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          Ee2_fc.all3
            (fetch Keys.repo_config_dest_branch_raw)
            (fetch Keys.repo_tree_dest_branch)
            (fetch Keys.synthesized_config_empty_index)
          >>= fun ((_, _repo_config_raw), repo_tree, config) ->
          Abbs_time_it.run
            (fun t -> Logs.info (fun m -> m "%s : MATCH_DIFF_LIST : time=%f" (Builder.log_id s) t))
            (fun () ->
              Abbs_fc.to_result
              @@ Abb.Thread.run (fun () ->
                  CCList.filter
                    (Terrat_change_match3.match_tag_query ~tag_query:Terrat_tag_query.any)
                    (CCList.flatten
                       (Terrat_change_match3.match_diff_list
                          config
                          (CCList.map
                             (fun filename -> Terrat_change.Diff.(Change { filename }))
                             repo_tree)))))
          >>= function
          | [] -> Abbs_fc.return_ok Terrat_base_repo_config_v1.Index.empty
          | _ -> (
              fetch Keys.repo_index_dest_branch_wm_completed
              >>= fun _ ->
              Builder.run_db s ~f:(fun db ->
                  time_it
                    s
                    (fun m log_id time ->
                      m
                        "%s : QUERY_INDEX : account = %s ; branch = %s : time=%f"
                        log_id
                        (S.Api.Account.to_string account)
                        (S.Api.Ref.to_string dest_branch_ref)
                        time)
                    (fun () ->
                      S.Db.query_index ~request_id:(Builder.log_id s) db account dest_branch_ref))
              >>? function
              | Some { I.index; _ } -> Ok index
              | None ->
                  Logs.err (fun m -> m "%s : EXPECTED_BUILT_INDEX_DEST_BRANCH" (Builder.log_id s));
                  Error (`Msg_err "EXPECTED_BUILT_INDEX_DEST_BRANCH")))

    let repo_index_dest_branch =
      run ~name:"repo_index_dest_branch" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          let module V1 = Terrat_base_repo_config_v1 in
          fetch Keys.repo_config_dest_branch_raw
          >>= fun (_, repo_config_raw) ->
          let indexer = V1.indexer repo_config_raw in
          if indexer.V1.Indexer.enabled then fetch Keys.built_repo_index_dest_branch
          else Abbs_fc.return_ok V1.Index.empty)

    (* Dirspaces *)
    let dest_branch_dirspaces =
      run ~name:"dest_branch_dirspaces" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          Ee2_fc.all3
            (fetch Keys.repo_config_dest_branch)
            (fetch Keys.synthesized_config_dest_branch)
            (fetch Keys.repo_tree_dest_branch)
          >>= fun (repo_config, config, repo_tree) ->
          Abbs_time_it.run
            (fun t -> Logs.info (fun m -> m "%s : MATCH_DIFF_LIST : time=%f" (Builder.log_id s) t))
            (fun () ->
              Abbs_fc.to_result
              @@ Abb.Thread.run (fun () ->
                  CCList.flatten
                    (Terrat_change_match3.match_diff_list
                       config
                       (CCList.map
                          (fun filename -> Terrat_change.Diff.(Change { filename }))
                          repo_tree))))
          >>| fun matches ->
          let workflows = Terrat_base_repo_config_v1.workflows repo_config in
          let dirspaceflows =
            let module S = Terrat_base_repo_config_v1.Stacks in
            CCList.map
              (fun ({
                      Terrat_change_match3.Dirspace_config.dirspace;
                      stack_config = { S.Stack.variables; _ };
                      _;
                    } as change)
                 ->
                let workflow =
                  CCList.find_idx
                    (fun { Terrat_base_repo_config_v1.Workflows.Entry.tag_query; _ } ->
                      Terrat_change_match3.match_tag_query ~tag_query change)
                    workflows
                in
                Terrat_change.Dirspaceflow.
                  {
                    dirspace;
                    workflow =
                      CCOption.map (fun (idx, workflow) -> Workflow.{ idx; workflow }) workflow;
                    variables = Some variables;
                  })
              matches
          in
          CCList.map
            (fun Terrat_change.
                   {
                     Dirspaceflow.dirspace = { Dirspace.dir; workspace } as dirspace;
                     workflow;
                     variables;
                     _;
                   }
               ->
              let module Tcm = Terrat_change_match3 in
              let module Wmd = Terrat_api_components.Work_manifest_dir in
              let { Tcm.Dirspace_config.stack_name; _ } =
                CCOption.get_exn_or "dirspaces" @@ Tcm.of_dirspace config dirspace
              in
              {
                Wmd.path = dir;
                workspace;
                workflow =
                  CCOption.map (fun Terrat_change.Dirspaceflow.Workflow.{ idx; _ } -> idx) workflow;
                rank = 0;
                variables =
                  CCOption.map
                    (fun additional -> Wmd.Variables.make ~additional Json_schema.Empty_obj.t)
                    variables;
                stack_name;
              })
            dirspaceflows)

    let branch_dirspaces =
      run ~name:"branch_dirspaces" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          Ee2_fc.all3
            (fetch Keys.repo_config)
            (fetch Keys.synthesized_config)
            (fetch Keys.repo_tree_branch)
          >>= fun (repo_config, config, repo_tree) ->
          Abbs_time_it.run
            (fun t -> Logs.info (fun m -> m "%s : MATCH_DIFF_LIST : time=%f" (Builder.log_id s) t))
            (fun () ->
              Abbs_fc.to_result
              @@ Abb.Thread.run (fun () ->
                  CCList.flatten
                    (Terrat_change_match3.match_diff_list
                       config
                       (CCList.map
                          (fun filename -> Terrat_change.Diff.(Change { filename }))
                          repo_tree))))
          >>| fun matches ->
          let workflows = Terrat_base_repo_config_v1.workflows repo_config in
          let dirspaceflows =
            let module S = Terrat_base_repo_config_v1.Stacks in
            CCList.map
              (fun ({
                      Terrat_change_match3.Dirspace_config.dirspace;
                      stack_config = { S.Stack.variables; _ };
                      _;
                    } as change)
                 ->
                let workflow =
                  CCList.find_idx
                    (fun { Terrat_base_repo_config_v1.Workflows.Entry.tag_query; _ } ->
                      Terrat_change_match3.match_tag_query ~tag_query change)
                    workflows
                in
                Terrat_change.Dirspaceflow.
                  {
                    dirspace;
                    workflow =
                      CCOption.map (fun (idx, workflow) -> Workflow.{ idx; workflow }) workflow;
                    variables = Some variables;
                  })
              matches
          in
          CCList.map
            (fun Terrat_change.
                   {
                     Dirspaceflow.dirspace = { Dirspace.dir; workspace } as dirspace;
                     workflow;
                     variables;
                     _;
                   }
               ->
              let module Tcm = Terrat_change_match3 in
              let module Wmd = Terrat_api_components.Work_manifest_dir in
              let { Tcm.Dirspace_config.stack_name; _ } =
                CCOption.get_exn_or "dirspaces" @@ Tcm.of_dirspace config dirspace
              in
              {
                Wmd.path = dir;
                workspace;
                workflow =
                  CCOption.map (fun Terrat_change.Dirspaceflow.Workflow.{ idx; _ } -> idx) workflow;
                rank = 0;
                variables =
                  CCOption.map
                    (fun additional -> Wmd.Variables.make ~additional Json_schema.Empty_obj.t)
                    variables;
                stack_name;
              })
            dirspaceflows)

    (* Only the poll entry point seeds this.  Everywhere else the answer is "this
       evaluation does not run on a compute node".  See the comment on the key. *)
    let compute_node_id = run ~name:"compute_node_id" (fun _ _ -> Fc.return_ok None)

    let compute_node =
      run ~name:"compute_node" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.compute_node_id
          >>= function
          | None -> Fc.return_ok None
          | Some compute_node_id -> (
              Builder.run_db s ~f:(fun db ->
                  time_it
                    s
                    (fun m log_id time ->
                      m
                        "%s : COMPUTE_NODE : QUERY : id = %a : time=%f"
                        log_id
                        Uuidm.pp
                        compute_node_id
                        time)
                    (fun () ->
                      S.Job_context.Compute_node.query
                        ~request_id:(Builder.log_id s)
                        ~compute_node_id
                        db))
              >>? function
              | Some _ as compute_node -> Ok compute_node
              | None -> Error (`Missing_dep_err "compute_node")))

    let access_control =
      run ~name:"access_control" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.user
          >>= function
          | Some user ->
              fetch Keys.repo_config
              >>= fun repo_config ->
              fetch Keys.client
              >>= fun client ->
              fetch Keys.repo
              >>= fun repo ->
              time_it
                s
                (fun m log_id time ->
                  m
                    "%s : FETCH_REMOTE_REPO : repo = %s : time=%f"
                    log_id
                    (S.Api.Repo.to_string repo)
                    time)
                (fun () -> S.Api.fetch_remote_repo ~request_id:(Builder.log_id s) client repo)
              >>| fun remote_repo ->
              let access_control = Terrat_base_repo_config_v1.access_control repo_config in
              {
                Keys.Access_control_engine.config = access_control;
                ctx =
                  Keys.Access_control_engine.Access_control.Ctx.make
                    ~request_id:(Builder.log_id s)
                    ~client
                    ~config:(S.Api.Config.config (Builder.State.config s))
                    ~repo
                    ~user:(S.Api.User.to_string user)
                    ();
                request_id = Builder.log_id s;
                user = S.Api.User.to_string user;
                policy_branch = S.Api.Remote_repo.default_branch remote_repo;
              }
          | None -> assert false)

    let applied_dirspaces =
      run ~name:"applied_dirspaces" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.context
          >>= fun context ->
          Builder.run_db s ~f:(fun db ->
              time_it
                s
                (fun m log_id time ->
                  m
                    "%s : QUERY_APPLIED_DIRSPACES_FOR_CONTEXT : context = %a : time=%f"
                    log_id
                    Uuidm.pp
                    context.Tjc.Context.id
                    time)
                (fun () ->
                  S.Db.query_applied_dirspaces_for_context ~request_id:(Builder.log_id s) db context)))

    (* Prechecks read the pull request, thus only the pull request flow answers this.  The branch
       flow keeps this default, which stops nothing. *)
    let check_prechecks = run ~name:"check_prechecks" (fun _s _fetcher -> Abbs_fc.return_ok ())

    let check_account_tier =
      run ~name:"check_account_tier" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.user
          >>= function
          | Some user -> (
              fetch Keys.account
              >>= fun account ->
              Abbs_time_it.run
                (fun time ->
                  Logs.info (fun m ->
                      m
                        "%s : TIER_CHECK : account=%s : user=%s : time=%f"
                        (Builder.log_id s)
                        (S.Api.Account.Id.to_string @@ S.Api.Account.id account)
                        (S.Api.User.to_string user)
                        time))
                (fun () ->
                  Builder.run_db s ~f:(fun db ->
                      time_it
                        s
                        (fun m log_id time ->
                          m
                            "%s : TIER : CHECK : account = %s : time=%f"
                            log_id
                            (S.Api.Account.to_string account)
                            time)
                        (fun () -> S.Tier.check ~request_id:(Builder.log_id s) user account db)))
              >>= function
              | None -> Abbs_fc.return_ok ()
              | Some checks ->
                  fetch Keys.publish_comment
                  >>= fun publish_comment ->
                  publish_comment' publish_comment (Msg.Tier_check checks) >>? fun () -> Error `Noop
              )
          | None -> Abbs_fc.return_ok ())

    let check_account_status_expired =
      run ~name:"check_account_status_expired" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.account
          >>= fun account ->
          Builder.run_db s ~f:(fun db ->
              S.Db.query_account_status ~request_id:(Builder.log_id s) db account)
          >>= function
          | `Active -> Abbs_fc.return_ok ()
          | `Trial_ending duration ->
              Logs.info (fun m ->
                  m
                    "EVALUATOR ; %s : TRIAL_ENDING : days=%d"
                    (Builder.log_id s)
                    (Duration.to_day duration));
              Abbs_fc.return_ok ()
          | `Expired | `Disabled ->
              Logs.info (fun m -> m "%s : ACCOUNT_EXPIRED" (Builder.log_id s));
              fetch Keys.publish_comment
              >>= fun publish_comment ->
              publish_comment' publish_comment Msg.Account_expired >>? fun () -> Error `Noop)

    let publish_dest_branch_no_match =
      run ~name:"publish_dest_branch_no_match" (fun _s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.pull_request
          >>= fun pull_request ->
          fetch Keys.publish_comment
          >>= fun publish_comment ->
          publish_comment'
            publish_comment
            (Msg.Dest_branch_no_match (S.Api.Pull_request.set_diff () pull_request)))

    let check_valid_destination_branch =
      run ~name:"check_valid_destination_branch" (fun s { Bs.Fetcher.fetch } ->
          let module Rc = Terrat_base_repo_config_v1 in
          let module Ds = Rc.Destination_branches.Destination_branch in
          let open Irm in
          Ee2_fc.all2 (fetch Keys.client) (fetch Keys.repo_config)
          >>= fun (client, repo_config) ->
          fetch Keys.repo
          >>= fun repo ->
          S.Api.fetch_remote_repo ~request_id:(Builder.log_id s) client repo
          >>= fun remote_repo ->
          let default_branch = S.Api.Remote_repo.default_branch remote_repo in
          fetch Keys.dest_branch_name
          >>= fun base_branch_name ->
          fetch Keys.branch_name
          >>= fun branch_name ->
          let valid_branches =
            match Rc.destination_branches repo_config with
            | [] -> [ Ds.make ~branch:(S.Api.Ref.to_string default_branch) () ]
            | ds -> ds
          in
          let dest_branch = CCString.lowercase_ascii (S.Api.Ref.to_string base_branch_name) in
          let source_branch = CCString.lowercase_ascii (S.Api.Ref.to_string branch_name) in
          match eval_destination_branch_match dest_branch source_branch valid_branches with
          | Ok () -> Abbs_fc.return_ok ()
          | Error `No_matching_dest_branch -> (
              fetch Keys.job
              >>= fun job ->
              let module T = Terrat_job_context.Job.Type_ in
              match job.Terrat_job_context.Job.type_ with
              | T.Autoplan | T.Autoapply ->
                  Logs.info (fun m ->
                      m
                        "%s : DEST_BRANCH_NOT_VALID : branch=%s"
                        (Builder.log_id s)
                        (S.Api.Ref.to_string base_branch_name));
                  Abbs_fc.return_err `Noop
              | T.Plan _ | T.Apply _ ->
                  let open Irm in
                  Logs.info (fun m ->
                      m
                        "%s : DEST_BRANCH_NOT_VALID_BRANCH_EXPLICIT : branch=%s"
                        (Builder.log_id s)
                        (S.Api.Ref.to_string base_branch_name));
                  fetch Keys.publish_dest_branch_no_match >>? fun () -> Error `Noop
              | T.Gate_approval _ | T.Help | T.Index | T.Repo_config | T.Unlock _ | T.Push ->
                  assert false)
          | Error `No_matching_source_branch -> (
              fetch Keys.job
              >>= fun job ->
              let module T = Terrat_job_context.Job.Type_ in
              match job.Terrat_job_context.Job.type_ with
              | T.Autoplan | T.Autoapply ->
                  Logs.info (fun m ->
                      m
                        "%s : SOURCE_BRANCH_NOT_VALID : branch=%s"
                        (Builder.log_id s)
                        (S.Api.Ref.to_string branch_name));
                  Abbs_fc.return_err `Noop
              | T.Plan _ | T.Apply _ ->
                  Logs.info (fun m ->
                      m
                        "%s : SOURCE_BRANCH_NOT_VALID_BRANCH_EXPLICIT : branch=%s"
                        (Builder.log_id s)
                        (S.Api.Ref.to_string branch_name));
                  fetch Keys.publish_dest_branch_no_match >>? fun () -> Error `Noop
              | T.Gate_approval _ | T.Help | T.Index | T.Repo_config | T.Unlock _ | T.Push ->
                  assert false))

    let update_context_branch_hashes =
      run ~name:"update_context_branch_hashes" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          Ee2_fc.all5
            (fetch Keys.repo)
            (fetch Keys.branch_name)
            (fetch Keys.branch_ref)
            (fetch Keys.dest_branch_name)
            (fetch Keys.dest_branch_ref)
          >>= fun (repo, branch_name, branch_ref, dest_branch_name, dest_branch_ref) ->
          Builder.run_db s ~f:(fun db ->
              time_it
                s
                (fun m log_id time ->
                  m
                    "%s : STORE_BRANCH_HASH : branch_name = %s : branch_ref = %s : time=%f"
                    log_id
                    (S.Api.Ref.to_string branch_name)
                    (S.Api.Ref.to_string branch_ref)
                    time)
                (fun () ->
                  S.Db.store_branch_hash
                    ~request_id:(Builder.log_id s)
                    ~branch_name
                    ~branch_ref
                    repo
                    db)
              >>= fun () ->
              time_it
                s
                (fun m log_id time ->
                  m
                    "%s : STORE_BRANCH_HASH : branch_name = %s : branch_ref = %s : time=%f"
                    log_id
                    (S.Api.Ref.to_string dest_branch_name)
                    (S.Api.Ref.to_string dest_branch_ref)
                    time)
                (fun () ->
                  S.Db.store_branch_hash
                    ~request_id:(Builder.log_id s)
                    ~branch_name:dest_branch_name
                    ~branch_ref:dest_branch_ref
                    repo
                    db)))

    (* The checks are finalized at the head of the pull request now.  The evaluation of an event of
       a plan or an apply reads the commits of that run, thus it leaves this to [run_next_layer],
       which reads the refs live. *)
    let maybe_finalize_when_all_applied =
      let open Irm in
      fun s { Bs.Fetcher.fetch } ->
        fetch Keys.refs
        >>= function
        | Keys.Refs.Pinned_run -> Abbs_fc.return_ok ()
        | Keys.Refs.Live -> (
            fetch Keys.all_unapplied_matches
            >>= function
            | [] ->
                Logs.info (fun m -> m "%s : ALL_DIRSPACES_APPLIED" (Builder.log_id s));
                fetch Keys.finalize_unfinished_terrateam_checks
            | _ -> Abbs_fc.return_ok ())

    let run_plan =
      run ~name:"run_plan" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          fetch Keys.working_branch_ref
          >>= fun branch_ref ->
          fetch Keys.working_branch_name
          >>= fun branch ->
          Tf_op_wm.Plan.run ~dest_branch_ref ~branch_ref ~branch ~name:"plan_wm" s fetcher
          >>= fun _wms -> maybe_finalize_when_all_applied s fetcher)

    let run_apply =
      run ~name:"run_apply" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let open Irm in
          fetch Keys.job
          >>= fun job ->
          let force =
            match job.Tjc.Job.type_ with
            | Tjc.Job.Type_.Apply { force = true; _ } -> "true"
            | _ -> "false"
          in
          Prmths.Counter.inc_one (Terrat_metrics.apply_total ~force);
          fetch Keys.dest_branch_ref
          >>= fun dest_branch_ref ->
          fetch Keys.working_branch_ref
          >>= fun branch_ref ->
          fetch Keys.working_branch_name
          >>= fun branch ->
          Tf_op_wm.Apply.run ~dest_branch_ref ~branch_ref ~branch ~name:"apply_wm" s fetcher
          >>= fun _wms -> maybe_finalize_when_all_applied s fetcher)

    let maybe_complete_job =
      run ~name:"maybe_complete_job" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.job
          >>= fun job ->
          (* Query from the database so we get the latest value and lock it *)
          Builder.run_db s ~f:(fun db ->
              time_it
                s
                (fun m log_id time ->
                  m "%s : JOB : QUERY : job_id = %a : time=%f" log_id Uuidm.pp job.Tjc.Job.id time)
                (fun () ->
                  S.Job_context.Job.query ~request_id:(Builder.log_id s) ~job_id:job.Tjc.Job.id db))
          >>= function
          | Some { Tjc.Job.state = Tjc.Job.State.(Completed | Failed); _ } ->
              Logs.info (fun m ->
                  m "%s : JOB_COMPLETE : job_id= %a" (Builder.log_id s) Uuidm.pp job.Tjc.Job.id);
              Abbs_fc.return_err `Noop
          | Some ({ Tjc.Job.state = Tjc.Job.State.Running; _ } as job) ->
              H.complete_job s job @@ fetch Keys.iter_job
          | None -> assert false)

    let maybe_complete_job_from_work_manifest_event =
      run ~name:"maybe_complete_job_from_work_manifest_event" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.work_manifest_event
          >>= function
          | Some event -> (
              let work_manifest =
                match event with
                | Keys.Work_manifest_event.(
                    ( Initiate { work_manifest; _ }
                    | Fail { work_manifest; _ }
                    | Result { work_manifest; _ } )) -> work_manifest
              in
              fetch Keys.work_manifest_event_job
              >>= function
              | None -> raise (Failure "nyi")
              | Some job ->
                  let log_id = Builder.mk_log_id ~request_id:(Builder.log_id s) job.Tjc.Job.id in
                  let context = job.Tjc.Job.context in
                  Logs.info (fun m ->
                      m
                        "%s : context_id=%a : log_id= %s : initiator=%s"
                        (Builder.log_id s)
                        Uuidm.pp
                        context.Tjc.Context.id
                        log_id
                        (CCOption.map_or ~default:"" S.Api.User.to_string job.Tjc.Job.initiator));
                  let s' =
                    s
                    |> Builder.State.orig_store
                    |> Keys.Key.add Keys.job job
                    |> Keys.Key.add Keys.context context
                    |> Keys.Key.add Keys.work_manifest_event None
                    |> Keys.Key.add Keys.user job.Tjc.Job.initiator
                    |> Tasks_base.forward_std_keys s
                    |> add_work_manifest_keys work_manifest
                    |> CCFun.flip Builder.State.set_orig_store s
                    |> Builder.State.set_log_id log_id
                  in
                  Builder.eval s' Keys.maybe_complete_job)
          | None -> assert false)

    (* Give a work manifest a node of its own, and move its row of
       [compute_node_work] to that node.  Move the row, and never write a second
       one: the index [compute_node_work_work_manifest_idx] is unique, so a work
       manifest has one node and one row.

       The new node takes the capabilities of the old one, because the two run the
       same work in the same way.  It counts this work manifest alone: the old
       node was charged every work manifest it was given, and none of that is the
       count of this one.

       The phase comes from this work manifest, and not from the old node.  The
       phase of a node is the phase of the work the node was made for, and this
       node is made for this work manifest alone. *)
    let move_work_manifest_to_its_own_node s compute_node work_manifest =
      let module C = Tjc.Compute_node in
      let module Wm = Terrat_work_manifest3 in
      let { Wm.id = work_manifest_id; steps; _ } = work_manifest in
      let open Irm in
      Builder.run_db s ~f:(fun db ->
          time_it
            s
            (fun m log_id time ->
              m
                "%s : COMPUTE_NODE : MOVE_WORK : from = %a : work_manifest_id = %a : time=%f"
                log_id
                Uuidm.pp
                compute_node.C.id
                Uuidm.pp
                work_manifest_id
                time)
            (fun () ->
              S.Job_context.Compute_node.create
                ~request_id:(Builder.log_id s)
                ~capabilities:
                  {
                    compute_node.C.capabilities with
                    C.Capabilities.used_work_manifests = 1;
                    merge_phase = Merge_steps.phase_of steps;
                  }
                db
              >>= fun { C.id = compute_node_id; _ } ->
              S.Job_context.Compute_node.move_work
                ~request_id:(Builder.log_id s)
                ~compute_node_id
                ~work_manifest:work_manifest_id
                db))

    let terminate_compute_node_id s compute_node_id =
      let module C = Tjc.Compute_node in
      Builder.run_db s ~f:(fun db ->
          time_it
            s
            (fun m log_id time ->
              m
                "%s : COMPUTE_NODE : UPDATE_STATE : compute_node_id = %a : state = terminated : \
                 time=%f"
                log_id
                Uuidm.pp
                compute_node_id
                time)
            (fun () ->
              S.Job_context.Compute_node.update_state
                ~request_id:(Builder.log_id s)
                ~compute_node_id
                db
                C.State.Terminated))

    let terminate_compute_node s compute_node =
      let module C = Tjc.Compute_node in
      terminate_compute_node_id s compute_node.C.id

    (* The run of a work manifest is dead: it can no longer post a result.
       Nothing else takes the work manifest out of [running], and a work
       manifest that runs holds back every apply queued against its dirspaces,
       so end it here. *)
    let abort_dead_work_manifest s work_manifest_id =
      let open Abbs_fc.Infix_result_monad in
      Builder.run_db s ~f:(fun db ->
          time_it
            s
            (fun m log_id time ->
              m
                "%s : WORK_MANIFEST : ABORT_DEAD : work_manifest_id = %a : time=%f"
                log_id
                Uuidm.pp
                work_manifest_id
                time)
            (fun () ->
              S.Work_manifest.update_state
                ~request_id:(Builder.log_id s)
                db
                work_manifest_id
                Terrat_work_manifest3.State.Aborted)
          >>= fun () ->
          Abbs_fc.to_result
            (Tasks_base.release_stategraph_reservation
               ~request_id:(Builder.log_id s)
               db
               work_manifest_id))

    (* A compute node can owe more work manifests than the one its run was
       started for, which is how the tree builder step and the config builder
       step share one action run.  When the run of the node dies, those work
       manifests are queued and they have no run id, because one takes a run id
       only when the node polls for it.  The run of this node is dead, so that
       poll never comes:

         - the dispatcher does not start them, because it starts a node in the
           state [queued] and this node is [starting]; and
         - no task finds them, because the failure task finds a work manifest
           by run id.

       They would then stay queued for ever, and their state machines would
       suspend the job on every later evaluation.  End every one of them with
       this run, and terminate the node, so a later evaluation can make the
       work again.

       The caller aborts the work manifest of the dead run first, so the
       trigger has taken its own row out of the state [created].  The rows
       below are therefore the work manifests the node still owes, and no row
       means the node owed nothing.

       No work manifest here is ever [running] with work of its own: a node
       that polls serves its rows, and a row the poll did not serve belongs to
       a run that never started, so every row below is [queued] and aborting it
       needs no rerun of its job. *)
    let abort_work_the_node_still_owes s compute_node_id =
      let module Cw = Tjc.Compute_node_work in
      let open Irm in
      Builder.run_db s ~f:(fun db ->
          S.Job_context.Compute_node.query_work ~request_id:(Builder.log_id s) ~compute_node_id db)
      >>= fun work_rows ->
      Abbs_fc.List_result.iter
        ~f:(fun { Cw.work_manifest; _ } ->
          Logs.info (fun m ->
              m
                "%s : WORK_MANIFEST : ABORT_ORPHANED : work_manifest_id = %a : compute_node_id = %a"
                (Builder.log_id s)
                Uuidm.pp
                work_manifest
                Uuidm.pp
                compute_node_id);
          abort_dead_work_manifest s work_manifest)
        work_rows
      >>= fun () -> terminate_compute_node_id s compute_node_id

    (* The node-keyed release of the work the node still owes.  The caller puts
       the compute node id in the store, and the release runs inside the
       transaction of the caller and shares its holds. *)
    let release_compute_node_work =
      run ~name:"release_compute_node_work" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.compute_node_id
          >>= function
          | None -> Abbs_fc.return_err (`Missing_dep_err "compute_node_id")
          | Some compute_node_id -> abort_work_the_node_still_owes s compute_node_id)

    let eval_compute_node_poll =
      let query_job_by_work_manifest s db work_manifest_id =
        time_it
          s
          (fun m log_id time ->
            m
              "%s : JOB : QUERY_BY_WORK_MANIFEST : work_manifest_id = %a : time=%f"
              log_id
              Uuidm.pp
              work_manifest_id
              time)
          (fun () ->
            S.Job_context.Job.query_by_work_manifest_id
              ~request_id:(Builder.log_id s)
              db
              ~work_manifest_id
              ())
      in
      let query_work_manifest s db work_manifest_id =
        time_it
          s
          (fun m log_id time ->
            m "%s : WORK_MANIFEST : QUERY : id = %a : time=%f" log_id Uuidm.pp work_manifest_id time)
          (fun () -> S.Work_manifest.query ~request_id:(Builder.log_id s) db work_manifest_id)
      in
      (* Evaluate the job of an aborted work manifest again, in a state of its own, so that its slot
         makes the work again at the refs of now.  The evaluation of the start cannot do this
         itself: a start pins its refs to the work manifest ([pin_work_manifest_refs]), thus it
         would make the work at the old commit. *)
      let rerun_job s work_manifest_id =
        let module Wmc = Terrat_api_components.Work_manifest in
        let module Wmd = Terrat_api_components.Work_manifest_done in
        let open Irm in
        Builder.run_db s ~f:(fun db -> query_job_by_work_manifest s db work_manifest_id)
        >>= function
        | Some
            {
              Tjc.Job.state = Tjc.Job.State.(Completed | Failed);
              id;
              completed_at = _;
              context = _;
              created_at = _;
              initiator = _;
              type_ = _;
              updated_at = _;
            } ->
            (* A job that is over has nothing to make again. *)
            Logs.info (fun m ->
                m
                  "%s : RERUN_JOB : JOB_ALREADY_COMPLETED : job_id = %a"
                  (Builder.log_id s)
                  Uuidm.pp
                  id);
            Abbs_fc.return_ok (Wmc.Work_manifest_done { Wmd.type_ = `Done })
        | Some job ->
            Builder.run_db s ~f:(fun db -> query_work_manifest s db work_manifest_id)
            >>= fun work_manifest ->
            let work_manifest = CCOption.get_exn_or "work_manifest" work_manifest in
            let context = job.Tjc.Job.context in
            let log_id = Builder.mk_log_id ~request_id:(Builder.log_id s) job.Tjc.Job.id in
            let s' =
              s
              |> Builder.State.orig_store
              |> Keys.Key.add Keys.job job
              |> Keys.Key.add Keys.context context
              |> Keys.Key.add Keys.user job.Tjc.Job.initiator
              |> Tasks_base.forward_std_keys s
              |> add_work_manifest_keys work_manifest
              (* The node that polled is answered done below, thus the work made again goes to a
                 node of its own. *)
              |> Keys.Key.add Keys.compute_node None
              |> CCFun.flip Builder.State.set_orig_store s
              |> Builder.State.set_log_id log_id
              |> Builder.State.set_tasks
                   (match context.Tjc.Context.scope with
                   | Tjc.Context.Scope.Pull_request _ -> Tasks_pr.tasks @@ Builder.State.tasks s
                   | Tjc.Context.Scope.Branch _ -> Tasks_branch.tasks @@ Builder.State.tasks s)
            in
            Logs.info (fun m ->
                m
                  "%s : RERUN_JOB : context_id=%a : log_id= %s"
                  (Builder.log_id s)
                  Uuidm.pp
                  context.Tjc.Context.id
                  log_id);
            Fc.to_result @@ Fc.ignore @@ Builder.eval s' Keys.iter_job
            >>| fun () -> Wmc.Work_manifest_done { Wmd.type_ = `Done }
        | None ->
            Logs.err (fun m -> m "%s : JOB_NOT_FOUND" (Builder.log_id s));
            assert false
      in
      (* Run the state machine of the work manifest to make the response for the
         action, then read back the row that the state machine parked.

         A start that parks no response must not leave its work manifest running: nothing would
         ever complete it, and it would hold its dirspaces for ever.  When the state machine aborted
         it, because the commits moved and changed its files, or when the evaluation stopped without
         an answer, abort it and evaluate its job again, which makes the work at the head now.  The
         aborts count toward the limit of the job. *)
      let make_work_manifest_response s compute_node work_manifest offering =
        let module C = Tjc.Compute_node in
        let module Cw = Tjc.Compute_node_work in
        let module Offering = Terrat_api_components.Work_manifest_initiate in
        let module Wm = Terrat_work_manifest3 in
        let module Wmc = Terrat_api_components.Work_manifest in
        let module Wmd = Terrat_api_components.Work_manifest_done in
        match work_manifest with
        | { Wm.state = Wm.State.(Completed | Aborted); _ } ->
            Abbs_fc.return_ok (Wmc.Work_manifest_done { Wmd.type_ = `Done })
        | work_manifest ->
            let open Abb.Future.Infix_monad in
            let work_manifest_event =
              Keys.Work_manifest_event.Initiate
                { work_manifest; run_id = offering.Offering.run_id; sha = offering.Offering.sha }
            in
            let s' =
              s
              |> Builder.State.orig_store
              |> Keys.Key.add Keys.work_manifest_event (Some work_manifest_event)
              |> Tasks_base.forward_std_keys s
              |> CCFun.flip Builder.State.set_orig_store s
            in
            Builder.eval s' Keys.eval_work_manifest_event
            >>= fun evaluated ->
            (match evaluated with
            | Ok () | Error (`Suspend_eval _) -> ()
            | Error (#Builder.err as err) ->
                Logs.info (fun m -> m "%s : %a" (Builder.log_id s) Builder.pp_err err));
            let open Irm in
            Builder.run_db s ~f:(fun db ->
                time_it
                  s
                  (fun m log_id time ->
                    m
                      "%s : COMPUTE_NODE : QUERY_WORK : compute_node_id = %a : time=%f"
                      log_id
                      Uuidm.pp
                      compute_node.C.id
                      time)
                  (fun () ->
                    S.Job_context.Compute_node.query_work
                      ~request_id:(Builder.log_id s)
                      ~compute_node_id:compute_node.C.id
                      db))
            >>= fun work_rows ->
            CCOption.map_lazy
              (fun () ->
                Builder.run_db s ~f:(fun db -> query_work_manifest s db work_manifest.Wm.id)
                >>= fun queried ->
                match CCOption.map (fun wm -> wm.Wm.state) queried with
                | Some Wm.State.(Queued | Running) ->
                    (* A start with pinned refs does not wait for a build, thus this is a safety
                       net: a start that answered nothing is aborted, and the job is evaluated
                       again with live refs. *)
                    Logs.info (fun m ->
                        m
                          "%s : COMPUTE_NODE : START_UNANSWERED : work_manifest_id = %a"
                          (Builder.log_id s)
                          Uuidm.pp
                          work_manifest.Wm.id);
                    Builder.run_db s ~f:(fun db ->
                        Tasks_base.abort_work_manifest
                          s
                          db
                          work_manifest.Wm.id
                          offering.Offering.run_id)
                    >>= fun () -> rerun_job s work_manifest.Wm.id
                | Some Wm.State.Aborted ->
                    Logs.info (fun m ->
                        m
                          "%s : COMPUTE_NODE : START_RESTARTED : work_manifest_id = %a"
                          (Builder.log_id s)
                          Uuidm.pp
                          work_manifest.Wm.id);
                    rerun_job s work_manifest.Wm.id
                | Some Wm.State.Completed | None ->
                    Abbs_fc.return_ok (Wmc.Work_manifest_done { Wmd.type_ = `Done }))
              Abbs_fc.return_ok
              (CCList.find_opt
                 (fun { Cw.work_manifest = id; _ } -> Uuidm.equal id work_manifest.Wm.id)
                 work_rows
              |> CCOption.flat_map (fun cw -> cw.Cw.work))
      in
      (* Hand the action the response the server has already made for a work
         manifest, or make that response.  [work] is that response, read from the
         row of [compute_node_work] by the caller, and [None] means the server has
         not made it yet.

         A work manifest that is over never reaches here: [serve_held_work] skips
         its row, because ending the node on it would leave the work the node still
         owes on a node that is gone. *)
      let handle_sha_match s compute_node work_manifest work offering =
        CCOption.map_lazy
          (fun () -> make_work_manifest_response s compute_node work_manifest offering)
          Abbs_fc.return_ok
          work
      in
      (* The saved response of a work manifest carries no registry token, so that no token is stored
         in clear.  Each poll of a plan or an apply gets a token of its own.  Best effort: a run
         without a registry token still runs, and reads the registry with a [TF_TOKEN_<host>]
         secret of its own. *)
      let add_registry_token s work_manifest_id response =
        let module Wmc = Terrat_api_components.Work_manifest in
        let module Wmp = Terrat_api_components.Work_manifest_plan in
        let module Wma = Terrat_api_components.Work_manifest_apply in
        let mint f =
          let open Abb.Future.Infix_monad in
          Tasks_base.best_effort
            ~on_error:(fun () ->
              Logs.err (fun m ->
                  m
                    "%s : REGISTRY_RUN_TOKEN_FAILED : work_manifest_id = %a"
                    (Builder.log_id s)
                    Uuidm.pp
                    work_manifest_id))
            ~default:None
            (S.Stategraph.registry_token
               ~request_id:(Builder.log_id s)
               ~work_manifest:work_manifest_id)
          >>| fun registry_token ->
          Ok
            (CCOption.map_or
               ~default:response
               (fun { Terrat_stategraph.Registry_token.env_name; token } ->
                 f { Terrat_api_components.Work_manifest_registry_token.env_name; token })
               registry_token)
        in
        match response with
        | Wmc.Work_manifest_plan plan ->
            mint (fun token ->
                Wmc.Work_manifest_plan
                  {
                    plan with
                    Wmp.capabilities = "registry" :: plan.Wmp.capabilities;
                    registry_token = Some token;
                  })
        | Wmc.Work_manifest_apply apply ->
            mint (fun token ->
                Wmc.Work_manifest_apply
                  {
                    apply with
                    Wma.capabilities = "registry" :: apply.Wma.capabilities;
                    registry_token = Some token;
                  })
        | response -> Abbs_fc.return_ok response
      in
      (* Two pushes close together can make two plans of one pull request.  The older one is
         replaced when newer plans of the pull request cover each of its dirspaces (RFD 2356):
         abort it before it does any work and end its node.  Its job does not make the plan again,
         because the newer plans supersede it. *)
      let supersede_plan s compute_node work_manifest offering =
        let module Offering = Terrat_api_components.Work_manifest_initiate in
        let module Wm = Terrat_work_manifest3 in
        let module Wmc = Terrat_api_components.Work_manifest in
        let module Wmd = Terrat_api_components.Work_manifest_done in
        let open Irm in
        let id = work_manifest.Wm.id in
        match (work_manifest.Wm.target, work_manifest.Wm.steps) with
        | Terrat_vcs_provider2.Target.Pr _, [ Wm.Step.Plan ] -> (
            Builder.run_db s ~f:(fun db ->
                query_job_by_work_manifest s db id
                >>= CCOption.map_or ~default:(Abbs_fc.return_ok false) (fun job ->
                    S.Db.query_plan_superseded
                      ~request_id:(Builder.log_id s)
                      ~job_id:job.Tjc.Job.id
                      ~work_manifest_id:id
                      db))
            >>= function
            | false -> Abbs_fc.return_ok None
            | true ->
                Logs.info (fun m ->
                    m
                      "%s : COMPUTE_NODE : PLAN_SUPERSEDED : work_manifest_id = %a"
                      (Builder.log_id s)
                      Uuidm.pp
                      id);
                Builder.run_db s ~f:(fun db ->
                    Tasks_base.abort_work_manifest s db id offering.Offering.run_id)
                >>= fun () ->
                terminate_compute_node s compute_node
                >>| fun () -> Some (Wmc.Work_manifest_done { Wmd.type_ = `Done }))
        | Terrat_vcs_provider2.Target.Pr _, ([] | _ :: _) | Terrat_vcs_provider2.Target.Drift _, _
          -> Abbs_fc.return_ok None
      in
      run ~name:"eval_compute_node_poll" (fun s { Bs.Fetcher.fetch } ->
          let module C = Tjc.Compute_node in
          let module Cw = Tjc.Compute_node_work in
          let module Wm = Terrat_work_manifest3 in
          let module Wmc = Terrat_api_components.Work_manifest in
          let module Wmd = Terrat_api_components.Work_manifest_done in
          let open Irm in
          (* Hand the action the work of one row of the node.  [work] is the
             response the server has already made for that work manifest, when it
             has one.  [`Superseded] says that a newer plan of the pull request
             replaced this one, so the node has ended. *)
          let serve_the_row compute_node work_manifest work =
            fetch Keys.compute_node_offering
            >>= fun offering ->
            (* The runner can offer a sha that is not the one the node was made
               for: the branch moved between the evaluation of the job and the
               run.  A moved commit is not a reason to abort on its own (RFD
               2356): the start of the state machine compares the files of the
               dirspaces and restarts only on a proven impact.  A plan that a
               newer plan of the pull request replaced is aborted before that. *)
            (if CCOption.is_some work then Abbs_fc.return_ok None
             else supersede_plan s compute_node work_manifest offering)
            >>= function
            | Some response -> Abbs_fc.return_ok (`Superseded (offering, response))
            | None ->
                handle_sha_match s compute_node work_manifest work offering
                >>= add_registry_token s work_manifest.Wm.id
                >>| fun served -> `Served served
          in

          (* Give every work manifest the node still owes a node of its own, so
             that no row stays in the state [created] on a node that is over.  No
             sweep reaches such a row, and the work it holds would wait for ever.

             The path that needs this is the supersede: a newer plan of the pull
             request replaced the plan of this row, so the node ends, and the
             work the node still owes is not the superseded plan. *)
          let rec release_held_work compute_node offering = function
            | [] -> Abbs_fc.return_ok ()
            | { Cw.work_manifest = work_manifest_id; work; _ } :: rest -> (
                let module Offering = Terrat_api_components.Work_manifest_initiate in
                Builder.run_db s ~f:(fun db -> query_work_manifest s db work_manifest_id)
                >>= function
                | Some { Wm.state = Wm.State.(Completed | Aborted); _ } ->
                    release_held_work compute_node offering rest
                | Some ({ Wm.state = Wm.State.Running; _ } as work_manifest) -> (
                    (* The dispatcher started this work manifest and no poll ever
                       served it.  Nothing will ever complete it: the run of this
                       node is over, and a work manifest in the state [running] is
                       never dispatched again.  Abort it and evaluate its job
                       again, the way [START_UNANSWERED] does.  A row whose
                       response was already made is left alone: the run is
                       performing it, and finishing it drains the row.

                       On this path the row cannot be the one the dispatcher
                       started: the superseded row is that row, and it never
                       reaches [rest].  The state is reachable after a server
                       restart between the dispatch and the first poll, and it is
                       the wreck the ranking of the dispatcher and the order of
                       the poll used to leave behind when they disagreed. *)
                    match work with
                    | Some _ -> release_held_work compute_node offering rest
                    | None ->
                        Builder.run_db s ~f:(fun db ->
                            Tasks_base.abort_work_manifest
                              s
                              db
                              work_manifest.Wm.id
                              offering.Offering.run_id)
                        >>= fun () ->
                        rerun_job s work_manifest.Wm.id
                        >>= fun _response -> release_held_work compute_node offering rest)
                | Some work_manifest ->
                    move_work_manifest_to_its_own_node s compute_node work_manifest
                    >>= fun () -> release_held_work compute_node offering rest
                | None -> release_held_work compute_node offering rest)
          in

          (* Serve one row, or release the rest of the held work when a newer plan
             of the pull request replaced this one. *)
          let serve_and_finish compute_node work_manifest work rest =
            serve_the_row compute_node work_manifest work
            >>= function
            | `Served served -> Abbs_fc.return_ok served
            | `Superseded (offering, response) ->
                release_held_work compute_node offering rest >>| fun () -> response
          in

          (* Serve the first work manifest the node holds that may run.

             The node holds up to [batch_runs.max_work_manifests_per_node] work
             manifests, and it serves them in the order the job made them.  A work
             manifest that joined this node never reached the dispatcher, so the
             dispatcher cannot hold it back.  Ask the dispatcher's own question
             here instead: may this work manifest run now?  A plan waits for an
             apply that runs on its dirspaces, and two applies never run on one
             dirspace at once.

             Ask it of a work manifest in the state [queued] only.  That state is
             what tells the two apart.  The dispatcher moves a work manifest it
             starts to [running] before the action of the node can poll, and it
             asked these questions itself to pick it.  A work manifest that joined
             a node stays [queued] until [make_work_manifest_response] above makes
             its response.

             A node never waits.  A blocked work manifest gets a node of its own in
             the state [queued] and the poll goes on to the next one.  When none may
             run, the node ends, and the dispatcher starts each moved work manifest
             in the usual way once it is free. *)
          let rec serve_held_work compute_node = function
            | [] ->
                terminate_compute_node s compute_node
                >>| fun () -> Wmc.Work_manifest_done { Wmd.type_ = `Done }
            | { Cw.work_manifest = work_manifest_id; work; _ } :: rest -> (
                Builder.run_db s ~f:(fun db -> query_work_manifest s db work_manifest_id)
                >>= fun work_manifest ->
                (* A row in the state [created] whose work manifest is over is not
                   work the node owes.  The trigger
                   [work_manifest_compute_node_work_state_trigger] moves such a row
                   out of [created] when the work manifest finishes, so this is a
                   safety net: skip the row, and leave the rest of the held work to
                   be served.  Ending the node here would leave those rows on a
                   [terminated] node, and no sweep reaches them. *)
                match work_manifest with
                | Some { Wm.state = Wm.State.(Completed | Aborted); _ } ->
                    serve_held_work compute_node rest
                | Some ({ Wm.state = Wm.State.Queued; _ } as work_manifest) -> (
                    Builder.run_db s ~f:(fun db ->
                        S.Db.work_manifest_can_run
                          ~request_id:(Builder.log_id s)
                          ~work_manifest_id
                          ~stategraph_parallel_applies:S.stategraph_parallel_applies
                          db)
                    >>= function
                    | `Yes -> serve_and_finish compute_node work_manifest work rest
                    | `No | `Busy ->
                        Logs.info (fun m ->
                            m
                              "%s : COMPUTE_NODE : WORK_MANIFEST_BLOCKED : work_manifest_id = %a"
                              (Builder.log_id s)
                              Uuidm.pp
                              work_manifest_id);
                        move_work_manifest_to_its_own_node s compute_node work_manifest
                        >>= fun () -> serve_held_work compute_node rest)
                | Some work_manifest -> serve_and_finish compute_node work_manifest work rest
                | None ->
                    (* If anything failed, be sure to return to the querying node to give up. *)
                    Logs.info (fun m -> m "%s : UNKNOWN_WORK_MANIFEST" (Builder.log_id s));
                    Abbs_fc.return_ok (Wmc.Work_manifest_done { Wmd.type_ = `Done }))
          in
          fetch Keys.compute_node
          >>= function
          | None -> Abbs_fc.return_err (`Missing_dep_err "compute_node")
          | Some { C.state = C.State.Terminated; _ } ->
              Abbs_fc.return_ok (Wmc.Work_manifest_done { Wmd.type_ = `Done })
          | Some compute_node -> (
              Builder.run_db s ~f:(fun db ->
                  time_it
                    s
                    (fun m log_id time ->
                      m
                        "%s : COMPUTE_NODE : QUERY_WORK : compute_node_id = %a : time=%f"
                        log_id
                        Uuidm.pp
                        compute_node.C.id
                        time)
                    (fun () ->
                      S.Job_context.Compute_node.query_work
                        ~request_id:(Builder.log_id s)
                        ~compute_node_id:compute_node.C.id
                        db))
              (* The rows of the node name the work manifests it still owes, in
                 the order the job made them, and every row is in the state
                 [created], so it is always work the node still owes.

                 No row means the node owes nothing.  Its id names no work
                 manifest, because the database chooses it, so there is nothing
                 else to look for: tell the action to stop and end the node. *)
              >>= function
              | [] ->
                  terminate_compute_node s compute_node
                  >>| fun () -> Wmc.Work_manifest_done { Wmd.type_ = `Done }
              | work_rows -> serve_held_work compute_node work_rows))

    let work_manifest_event_job =
      run ~name:"work_manifest_event_job" (fun s { Bs.Fetcher.fetch } ->
          let module Wm = Terrat_work_manifest3 in
          let open Irm in
          fetch Keys.work_manifest_event
          >>= function
          | Some event ->
              let work_manifest =
                match event with
                | Keys.Work_manifest_event.(
                    ( Initiate { work_manifest; _ }
                    | Fail { work_manifest; _ }
                    | Result { work_manifest; _ } )) -> work_manifest
              in
              Builder.run_db s ~f:(fun db ->
                  time_it
                    s
                    (fun m log_id time ->
                      m
                        "%s : JOB : QUERY_BY_WORK_MANIFEST : work_manifest_id = %a : time=%f"
                        log_id
                        Uuidm.pp
                        work_manifest.Wm.id
                        time)
                    (fun () ->
                      S.Job_context.Job.query_by_work_manifest_id
                        ~request_id:(Builder.log_id s)
                        db
                        ~work_manifest_id:work_manifest.Wm.id
                        ()))
          | None -> Abbs_fc.return_ok None)

    let eval_work_manifest_event =
      run ~name:"eval_work_manifest_event" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.work_manifest_event
          >>= function
          | Some event -> (
              let work_manifest, event_type =
                let module E = Keys.Work_manifest_event in
                match event with
                | E.Initiate { work_manifest; _ } -> (work_manifest, "INITIATE")
                | E.Fail { work_manifest; _ } -> (work_manifest, "FAIL")
                | E.Result { work_manifest; _ } -> (work_manifest, "RESULT")
              in
              fetch Keys.work_manifest_event_job
              >>= function
              | None -> raise (Failure "nyi")
              | Some { Tjc.Job.id; state = Tjc.Job.State.(Completed | Failed); _ } ->
                  Logs.info (fun m ->
                      m "%s : JOB_ALREADY_COMPLETED : job_id= %a" (Builder.log_id s) Uuidm.pp id);
                  Abbs_fc.return_err `Noop
              | Some job ->
                  let log_id = Builder.mk_log_id ~request_id:(Builder.log_id s) job.Tjc.Job.id in
                  let context = job.Tjc.Job.context in
                  Logs.info (fun m ->
                      m
                        "%s : EVENT : WORK_MANIFEST : %s : context_id=%a : log_id= %s : \
                         initiator=%s"
                        (Builder.log_id s)
                        event_type
                        Uuidm.pp
                        context.Tjc.Context.id
                        log_id
                        (CCOption.map_or ~default:"" S.Api.User.to_string job.Tjc.Job.initiator));
                  let s' =
                    s
                    |> Builder.State.orig_store
                    |> Keys.Key.add Keys.job job
                    |> Keys.Key.add Keys.context context
                    |> Keys.Key.add Keys.work_manifest_event (Some event)
                    |> Keys.Key.add Keys.user job.Tjc.Job.initiator
                    |> Tasks_base.forward_std_keys s
                    |> add_work_manifest_keys work_manifest
                    |> pin_work_manifest_refs work_manifest
                    |> CCFun.flip Builder.State.set_orig_store s
                    |> Builder.State.set_log_id log_id
                    |> Builder.State.set_tasks
                         (match context.Tjc.Context.scope with
                         | Tjc.Context.Scope.Pull_request _ ->
                             Tasks_pr.tasks @@ Builder.State.tasks s
                         | Tjc.Context.Scope.Branch _ -> Tasks_branch.tasks @@ Builder.State.tasks s)
                  in
                  Builder.eval s' Keys.iter_job)
          | None -> assert false)

    let iter_job =
      run ~name:"iter_job" (fun s { Bs.Fetcher.fetch } ->
          let maybe_publish_msg msg =
            let open Irm in
            fetch Keys.publish_comment
            >>= fun publish_comment -> publish_comment' publish_comment msg
          in
          (* An iteration that ends in [`Noop] has finished the job: there is
             nothing to run, and whatever stopped it -- an apply with no valid
             plan, a dirspace another pull request owns, a disabled repository
             -- has just been published.  Complete the job here, because a job
             left [running] is iterated again by every later work manifest
             event it owns, and each of those iterations reaches this same point
             and publishes that same reason over again: one [terrateam apply]
             answered by the same comment many times.
             [maybe_complete_job] was the only place that completed such a job,
             and the pull request event is its only caller, so a verdict
             reached on a work manifest event never completed anything.
             [iter_job] already completes the job for the operations it
             finishes inline, above. *)
          (* Every constructor is listed rather than falling back on a [#Builder.err]
             catch-all, so that adding a member to [Keys.err] fails the build until someone
             decides whether it finishes the job -- the same reason [msg_of_err] in
             [terrat_vcs_event_evaluator2_tasks_base.ml] spells its own out.
             [`Suspend_eval]/[`Rerun] are not failures but must not complete: completing
             aborts the job's live work manifests. [`Silent_failure] must not complete
             either -- the verdict was reached and the comment did not land, so a later
             event has to publish it.  [`Publish_failure] does not complete for the same
             reason: the announcement was attempted and did not land, thus the owed mark
             waits for the drain. *)
          let complete_when_nothing_to_do (err : Builder.err) =
            match err with
            | `Noop ->
                let open Irm in
                fetch Keys.job
                >>= fun job -> Builder.run_db s ~f:(fun db -> write_end_state s job db)
            | `Suspend_eval _ | `Rerun _ | `Silent_failure | `Publish_failure ->
                Abbs_fc.return_ok ()
            | #Terrat_base_repo_config_v1.of_version_1_err
            | #Terrat_change_match3.synthesize_config_err
            | #Str_template.err
            | `Json_decode_err _
            | `Yaml_decode_err _
            | `Repo_config_schema_err _
            | `Premium_feature_err _
            | `Config_merge_err _
            | `Branch_not_found_err _
            | `Compute_aborted_err _
            | `Vcs_api_err _
            | `Vcs_api_rate_limit_err _
            | `Vcs_api_timeout_err _
            | `Closed
            | #Pgsql_io.err
            | #Pgsql_pool.err
            | `Mql_err _
            | `Missing_dep_err _
            | `Msg_err _
            | `Unexpected_err _
            | `No_matching_token_err _
            | `Work_manifest_err _
            | `Error -> Abbs_fc.return_ok ()
          in
          let run =
            let open Irm in
            fetch Keys.repo_config_raw'
            >>= fun (_, repo_config) ->
            let module V1 = Terrat_base_repo_config_v1 in
            match V1.enabled repo_config with
            | true -> (
                (* The prechecks answer here because this is the last point at which no setup work
                   manifest exists.  [run_plan] below reaches [can_run_plan] and [matches], and each
                   of those builds the tree, the config and the index. *)
                fetch Keys.check_prechecks
                >>= fun () ->
                fetch Keys.job
                >>= fun job ->
                match job.Tjc.Job.type_ with
                | Tjc.Job.Type_.Apply _ | Tjc.Job.Type_.Autoapply -> fetch Keys.run_apply
                | Tjc.Job.Type_.Autoplan | Tjc.Job.Type_.Plan _ ->
                    fetch Keys.run_plan
                    >>= fun () ->
                    (* The checks of the kept dirspaces go to the head of the pull request now, thus
                       this evaluation reads the refs live even in the evaluation of an event. *)
                    let s' =
                      s
                      |> Builder.State.orig_store
                      |> unpin_refs
                      |> Tasks_base.forward_std_keys s
                      |> CCFun.flip Builder.State.set_orig_store s
                    in
                    Builder.eval s' Keys.complete_no_change_dirspaces
                | Tjc.Job.Type_.Repo_config ->
                    H.complete_job s job @@ fetch Keys.publish_repo_config
                | Tjc.Job.Type_.Unlock _ -> H.complete_job s job @@ fetch Keys.publish_unlock
                | Tjc.Job.Type_.Index -> H.complete_job s job @@ fetch Keys.publish_index_complete
                | Tjc.Job.Type_.Help -> H.complete_job s job @@ fetch Keys.publish_help
                | Tjc.Job.Type_.Push -> fetch Keys.eval_push_event
                | Tjc.Job.Type_.Gate_approval _ ->
                    H.complete_job s job @@ fetch Keys.store_gate_approval)
            | false ->
                Logs.info (fun m -> m "%s : DISABLED" (Builder.log_id s));
                Abbs_fc.return_err `Noop
          in
          let open Abb.Future.Infix_monad in
          run
          >>= function
          | Ok _ as r -> Abb.Future.return r
          | Error err ->
              Tasks_base.announce s ~publish:maybe_publish_msg err
              >>= fun announced ->
              complete_when_nothing_to_do err >>= fun _ -> Abbs_fc.return_err announced)

    let eval_work_manifest_failure =
      let module Wm = Terrat_work_manifest3 in
      let query_work_manifest_by_run_id s account run_id =
        Builder.run_db s ~f:(fun db ->
            time_it
              s
              (fun m log_id time ->
                m "%s : WORK_MANIFEST : QUERY_BY_RUN_ID : run_id = %s : time=%f" log_id run_id time)
              (fun () ->
                S.Work_manifest.query_by_run_id ~request_id:(Builder.log_id s) db account run_id))
      in
      let query_job_by_work_manifest s work_manifest_id =
        Builder.run_db s ~f:(fun db ->
            time_it
              s
              (fun m log_id time ->
                m
                  "%s : JOB : QUERY_BY_WORK_MANIFEST : work_manifest_id = %a : time=%f"
                  log_id
                  Uuidm.pp
                  work_manifest_id
                  time)
              (fun () ->
                S.Job_context.Job.query_by_work_manifest_id
                  ~request_id:(Builder.log_id s)
                  db
                  ~work_manifest_id
                  ()))
      in
      let fail_running_job s work_manifest_id =
        let open Irm in
        query_job_by_work_manifest s work_manifest_id
        >>= function
        | Some { Tjc.Job.state = Tjc.Job.State.Running; id = job_id; _ } ->
            Builder.run_db s ~f:(fun db -> update_job_state_failed s job_id db)
        | Some _ | None -> Abbs_fc.return_ok ()
      in
      (* The release of the work the node still owes, keyed by the work
         manifest whose run died.  A work manifest made before the server
         wrote a row with each work manifest owns its node alone, so there is
         nothing to release for it. *)
      let abort_work_of_the_node_of_work_manifest s work_manifest_id =
        let module C = Tjc.Compute_node in
        let open Irm in
        Builder.run_db s ~f:(fun db ->
            S.Job_context.Compute_node.query_by_work_manifest
              ~request_id:(Builder.log_id s)
              ~work_manifest_id
              db)
        >>= function
        | None -> Abbs_fc.return_ok ()
        | Some compute_node -> abort_work_the_node_still_owes s compute_node.C.id
      in
      let bail_out_aborted s work_manifest_id run_id =
        let open Irm in
        Logs.info (fun m ->
            m
              "%s : WORK_MANIFEST_FAILURE_IGNORED_ABORTED : work_manifest_id = %a : run_id = %s"
              (Builder.log_id s)
              Uuidm.pp
              work_manifest_id
              run_id);
        fail_running_job s work_manifest_id >>? fun () -> Error `Noop
      in
      let dispatch_fail_event s work_manifest run_id =
        Logs.info (fun m ->
            m
              "%s : WORK_MANIFEST_FAILURE : work_manifest_id = %a"
              (Builder.log_id s)
              Uuidm.pp
              work_manifest.Wm.id);
        let s' =
          s
          |> Builder.State.orig_store
          |> Tasks_base.forward_std_keys s
          |> Keys.Key.add
               Keys.work_manifest_event
               (Some (Keys.Work_manifest_event.Fail { work_manifest; error = `Job_failed run_id }))
          |> CCFun.flip Builder.State.set_orig_store s
        in
        Builder.eval s' Keys.eval_work_manifest_event
      in
      run ~name:"eval_work_manifest_failure" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          fetch Keys.run_id
          >>= fun run_id ->
          fetch Keys.account
          >>= fun account ->
          query_work_manifest_by_run_id s account run_id
          >>= function
          | None ->
              Logs.info (fun m ->
                  m "%s : WORK_MANIFEST_NOT_FOUND : run_id = %s" (Builder.log_id s) run_id);
              Abbs_fc.return_err `Noop
          | Some work_manifest -> (
              match work_manifest.Wm.state with
              | Wm.State.Aborted -> bail_out_aborted s work_manifest.Wm.id run_id
              | Wm.State.Completed ->
                  (* The live work manifest of a run comes first, thus the run has none: its job
                     died after it reported every result, for example because a user cancelled it.
                     The result already set the checks and told the user, thus only the work the
                     node still owes is released. *)
                  Logs.info (fun m ->
                      m
                        "%s : WORK_MANIFEST_FAILURE_IGNORED_COMPLETED : work_manifest_id = %a : \
                         run_id = %s"
                        (Builder.log_id s)
                        Uuidm.pp
                        work_manifest.Wm.id
                        run_id);
                  abort_work_of_the_node_of_work_manifest s work_manifest.Wm.id
                  >>= fun () -> Abbs_fc.return_err `Noop
              | Wm.State.(Queued | Running) ->
                  (* Abort before the event is dispatched, not after: the dispatch
                     publishes the failure and then suspends, so there is no "after"
                     to run in. *)
                  abort_dead_work_manifest s work_manifest.Wm.id
                  >>= fun () ->
                  abort_work_of_the_node_of_work_manifest s work_manifest.Wm.id
                  >>= fun () -> dispatch_fail_event s work_manifest run_id))

    let eval_push_event =
      let module V1 = Terrat_base_repo_config_v1 in
      let module D = Terrat_base_repo_config_v1.Drift in
      let fetch_remote_repo s client repo =
        time_it
          s
          (fun m log_id time ->
            m "%s : FETCH_REMOTE_REPO : repo = %s : time=%f" log_id (S.Api.Repo.to_string repo) time)
          (fun () -> S.Api.fetch_remote_repo ~request_id:(Builder.log_id s) client repo)
      in
      let fetch_branch_sha s client repo branch_name =
        time_it
          s
          (fun m log_id time ->
            m
              "%s : FETCH_REMOTE_SHA : repo = %s : branch = %s : time=%f"
              log_id
              (S.Api.Repo.to_string repo)
              (S.Api.Ref.to_string branch_name)
              time)
          (fun () -> S.Api.fetch_branch_sha ~request_id:(Builder.log_id s) client repo branch_name)
      in
      let log_drift_schedule_updates s repo drift =
        let { D.enabled; schedules } = drift in
        CCList.iter
          (fun (name, { D.Schedule.tag_query; reconcile; restart_on_change; schedule; window }) ->
            Logs.info (fun m ->
                m
                  "%s : DRIFT : UPDATE_SCHEDULE : name=%s : enabled=%B : repo=%s : schedule=%s : \
                   reconcile=%s : restart_on_change=%B : tag_query=%s : window=%s"
                  (Builder.log_id s)
                  name
                  enabled
                  (S.Api.Repo.to_string repo)
                  (D.Schedule.Sched.to_string schedule)
                  (Bool.to_string reconcile)
                  restart_on_change
                  (Terrat_tag_query.to_string tag_query)
                  (CCOption.map_or
                     ~default:""
                     (fun { D.Window.start; end_ } -> start ^ "-" ^ end_)
                     window)))
          (Sln_map.String.to_list schedules)
      in
      let store_drift_schedule s repo branch drift =
        Builder.run_db s ~f:(fun db ->
            time_it
              s
              (fun m log_id time ->
                m
                  "%s : STORE_DRIFT_SCHEDULE : repo = %s : time=%f"
                  log_id
                  (S.Api.Repo.to_string repo)
                  time)
              (fun () ->
                S.Db.store_drift_schedule ~request_id:(Builder.log_id s) db repo ~branch drift))
      in
      let store_disabled_drift_schedule s repo branch =
        store_drift_schedule
          s
          repo
          branch
          Terrat_base_repo_config_v1.{ Drift.enabled = false; schedules = Sln_map.String.empty }
      in
      let arm_default_branch_drift s repo branch drift =
        let open Irm in
        ignore @@ log_drift_schedule_updates s repo drift;
        store_drift_schedule s repo branch drift
        >>= fun () ->
        (* The rows just armed are keyed on the real branch name, and this push's
           delete is branch-keyed too: a legacy '' row would survive and twin
           them, so drop it while the explicit rows are armed. The delete runs
           only if the arm succeeded — Irm short-circuits — so a failed arm
           leaves the legacy row as the schedule of record. *)
        store_disabled_drift_schedule s repo (S.Api.Ref.of_string "")
      in
      let eval_push_dead_branch s repo branch_name =
        Logs.info (fun m ->
            m
              "%s : DRIFT : DEAD_BRANCH : branch=%s"
              (Builder.log_id s)
              (S.Api.Ref.to_string branch_name));
        store_disabled_drift_schedule s repo branch_name
      in
      (* [destination_branches] is a default-branch override that the raw
         fetch already applies.  The built configuration can dispatch runner
         work, so it is read only for a branch the gate admits. *)
      let eval_push_destination_gate
          s
          repo
          branch_name
          repo_config_raw
          default_branch
          ~fetch_repo_config =
        let open Irm in
        let valid_branches =
          match V1.destination_branches repo_config_raw with
          | [] -> [ Ds.make ~branch:(S.Api.Ref.to_string default_branch) () ]
          | ds -> ds
        in
        let pushed = CCString.lowercase_ascii (S.Api.Ref.to_string branch_name) in
        match eval_destination_branch_match pushed pushed valid_branches with
        | Ok () ->
            fetch_repo_config ()
            >>= fun repo_config ->
            let drift = V1.drift repo_config in
            let () = log_drift_schedule_updates s repo drift in
            store_drift_schedule s repo branch_name drift
        | Error (`No_matching_dest_branch | `No_matching_source_branch) ->
            Logs.info (fun m ->
                m
                  "%s : DRIFT : NOT_IN_DESTINATION_BRANCHES : branch=%s"
                  (Builder.log_id s)
                  (S.Api.Ref.to_string branch_name));
            store_disabled_drift_schedule s repo branch_name
      in
      run ~name:"eval_push_event" (fun s { Bs.Fetcher.fetch } ->
          let open Irm in
          let run =
            fetch Keys.client
            >>= fun client ->
            fetch Keys.repo
            >>= fun repo ->
            fetch_remote_repo s client repo
            >>= fun remote_repo ->
            let default_branch = S.Api.Remote_repo.default_branch remote_repo in
            fetch Keys.branch_name
            >>= function
            | branch_name when S.Api.Ref.equal branch_name default_branch ->
                fetch Keys.repo_config
                >>= fun repo_config ->
                arm_default_branch_drift s repo default_branch (V1.drift repo_config)
            | branch_name -> (
                (* Gate 2 for a non-default branch.  The config chain resolves the
                   pushed branch's sha and raises [`Branch_not_found_err] for a
                   branch that is gone, so the dead-branch probe runs first and
                   turns a missing branch into a prune instead of an error.  The
                   probe is uncached: a branch deleted moments ago must be seen as
                   dead, not answered from the cache. *)
                fetch_branch_sha s client repo branch_name
                >>= function
                | None -> eval_push_dead_branch s repo branch_name
                | Some _ ->
                    fetch Keys.repo_config_raw'
                    >>= fun (_, repo_config_raw) ->
                    eval_push_destination_gate
                      s
                      repo
                      branch_name
                      repo_config_raw
                      default_branch
                      ~fetch_repo_config:(fun () -> fetch Keys.repo_config))
          in
          fetch Keys.job >>= fun job -> H.complete_job s job @@ run)

    let run_missing_drift_schedules =
      let migrate_legacy_branch_schedule s repo ~branch ~branch_ref name =
        (* A [None] branch is a legacy row whose stored value is the ''
           sentinel. The default branch's name is only knowable here, so
           this is the earliest read point that can convert the row:
           copy it to the explicit name and delete the sentinel row.
           Unconverted, the row would twin the explicit row a push
           wrote, and both would fire, because the scheduler picks one
           candidate per physical row. A failure is logged and the run
           continues on the legacy row; the next tick retries. *)
        if CCOption.is_none branch then (
          let open Abb.Future.Infix_monad in
          Builder.run_db s ~f:(fun db ->
              S.Db.migrate_default_branch_drift_schedule
                ~request_id:(Builder.log_id s)
                db
                repo
                ~branch:branch_ref
                ~name)
          >>= function
          | Ok () -> Abbs_fc.return_ok ()
          | Error (#Builder.err as err) ->
              Logs.err (fun m ->
                  m
                    "%s : DRIFT : LEGACY_BRANCH_MIGRATE : repo = %s : %a"
                    (Builder.log_id s)
                    (S.Api.Repo.to_string repo)
                    Builder.pp_err
                    err);
              Abbs_fc.return_ok ())
        else Abbs_fc.return_ok ()
      in
      run ~name:"run_missing_drift_schedules" (fun s { Bs.Fetcher.fetch = _ } ->
          let open Irm in
          Builder.run_db s ~f:(fun db ->
              time_it
                s
                (fun m log_id time ->
                  m "%s : QUERY_MISSING_DRIFT_SCHEDULED_RUNS : time=%f" log_id time)
                (fun () ->
                  S.Db.query_missing_drift_scheduled_runs ~request_id:(Builder.log_id s) db))
          >>= fun schedules ->
          let open Abb.Future.Infix_monad in
          Logs.info (fun m ->
              m
                "%s : MISSING_DRIFT_SCHEDULE_RUNS : count = %d"
                (Builder.log_id s)
                (CCList.length schedules));
          Abbs_fc.List.iter
            ~f:(fun
                (name, account, repo, reconcile, restart_on_change, tag_query, window, branch) ->
              let run =
                let open Irm in
                Logs.info (fun m ->
                    m
                      "%s : DRIFT : RUN : name=%s : account=%s : repo=%s : reconcile=%s : \
                       restart_on_change=%B : tag_query=%s : window=%s : branch=%s"
                      (Builder.log_id s)
                      name
                      (S.Api.Account.to_string account)
                      (S.Api.Repo.to_string repo)
                      (Bool.to_string reconcile)
                      restart_on_change
                      (Terrat_tag_query.to_string tag_query)
                      (CCOption.map_or
                         ~default:""
                         (fun (window_start, window_end) ->
                           Printf.sprintf "%s-%s" window_start window_end)
                         window)
                      (CCOption.get_or ~default:"default" branch));
                Builder.run_db s ~f:(fun db ->
                    S.Api.create_client
                      ~request_id:(Builder.log_id s)
                      (Builder.State.config s)
                      account
                      db)
                >>= fun client ->
                let open Abb.Future.Infix_monad in
                time_it
                  s
                  (fun m log_id time ->
                    m
                      "%s : FETCH_REMOTE_REPO : repo = %s : time=%f"
                      log_id
                      (S.Api.Repo.to_string repo)
                      time)
                  (fun () -> S.Api.fetch_remote_repo ~request_id:(Builder.log_id s) client repo)
                >>= function
                | Ok remote_repo when S.Api.Remote_repo.is_archived remote_repo ->
                    Logs.info (fun m ->
                        m
                          "%s : DRIFT : SKIP_ARCHIVED : repo = %s"
                          (Builder.log_id s)
                          (S.Api.Repo.to_string repo));
                    Abbs_fc.return_ok ()
                | Ok remote_repo -> (
                    let open Irm in
                    let branch_ref =
                      CCOption.map S.Api.Ref.of_string branch
                      |> CCOption.get_or ~default:(S.Api.Remote_repo.default_branch remote_repo)
                    in
                    migrate_legacy_branch_schedule s repo ~branch ~branch_ref name
                    >>= fun () ->
                    Builder.run_db s ~f:(fun db ->
                        S.Job_context.create_or_get_for_branch
                          ~request_id:(Builder.log_id s)
                          db
                          account
                          repo
                          branch_ref)
                    >>= fun context ->
                    Builder.run_db s ~f:(fun db ->
                        time_it
                          s
                          (fun m log_id time ->
                            m
                              "%s : JOB : CREATE : context_id = %a : time=%f"
                              log_id
                              Uuidm.pp
                              context.Tjc.Context.id
                              time)
                          (fun () ->
                            S.Job_context.Job.create
                              ~request_id:(Builder.log_id s)
                              db
                              (Tjc.Job.Type_.Plan
                                 {
                                   tag_query;
                                   kind =
                                     Some
                                       Tjc.Job.Type_.Kind.(Drift { reconcile; restart_on_change });
                                   parameters = Sln_map.String.empty;
                                 })
                              context
                              None))
                    >>= fun job ->
                    let log_id = Builder.mk_log_id ~request_id:(Builder.log_id s) job.Tjc.Job.id in
                    Logs.info (fun m ->
                        m
                          "%s : target=%s : context_id=%a : log_id= %s : job_type=%a"
                          (Builder.log_id s)
                          (Hmap.Key.info Keys.iter_job)
                          Uuidm.pp
                          context.Tjc.Context.id
                          log_id
                          Tjc.Job.Type_.pp
                          job.Tjc.Job.type_);
                    let s' =
                      s
                      |> Builder.State.orig_store
                      |> Keys.Key.add Keys.account account
                      |> Keys.Key.add Keys.repo repo
                      |> Keys.Key.add Keys.job job
                      |> CCFun.flip Builder.State.set_orig_store s
                      |> Builder.State.set_log_id log_id
                      |> Builder.State.set_tasks (Tasks_branch.tasks (Builder.State.tasks s))
                    in
                    let open Abb.Future.Infix_monad in
                    (* Seed the store with the schedule's resolved branch so
                       the apply checks see the branch_commit_hashes rows that
                       a push entry would have written.  The result is logged
                       and discarded: a seeding failure must not reach the
                       disable arms, which would delete the schedule rows when
                       the VCS merely failed to resolve a branch. *)
                    let s_seed =
                      s'
                      |> Builder.State.orig_store
                      |> Keys.Key.add Keys.branch_name branch_ref
                      |> Keys.Key.add Keys.dest_branch_name branch_ref
                      |> CCFun.flip Builder.State.set_orig_store s'
                    in
                    Builder.eval s_seed Keys.update_context_branch_hashes
                    >>= (function
                    | Ok () -> Abb.Future.return ()
                    | Error (`Noop | `Suspend_eval _ | `Rerun _) ->
                        Logs.info (fun m ->
                            m
                              "%s : SEED_BRANCH_HASH : branch = %s : noop"
                              (Builder.log_id s')
                              (S.Api.Ref.to_string branch_ref));
                        Abb.Future.return ()
                    | Error (#Builder.err as err) ->
                        Logs.err (fun m ->
                            m
                              "%s : SEED_BRANCH_HASH : branch = %s : %a"
                              (Builder.log_id s')
                              (S.Api.Ref.to_string branch_ref)
                              Builder.pp_err
                              err);
                        Abb.Future.return ())
                    >>= fun () ->
                    Builder.eval s' Keys.iter_job
                    >>= function
                    (* [`Rerun] is not a failure.  The arm below turns the
                       repository's drift schedule off, so letting one fall
                       through would disable drift for a healthy repository. *)
                    | (Ok _ | Error (`Noop | `Suspend_eval _ | `Rerun _)) as r ->
                        Abb.Future.return r
                    | Error (#Builder.err as err) ->
                        Logs.err (fun m ->
                            m
                              "%s : RUN : DRIFT : account = %s : repo = %s : %a"
                              (Builder.log_id s)
                              (S.Api.Account.to_string account)
                              (S.Api.Repo.to_string repo)
                              Builder.pp_err
                              err);
                        Builder.run_db s ~f:(fun db ->
                            S.Db.store_drift_schedule
                              ~request_id:(Builder.log_id s)
                              ~branch:branch_ref
                              db
                              repo
                              Terrat_base_repo_config_v1.
                                { Drift.enabled = false; schedules = Sln_map.String.empty })
                        >>= fun _ -> Abbs_fc.return_err err)
                (* The VCS did not answer, or refused for a rate limit, so nothing
                   is known about the repository.  The arm below turns the
                   repository's drift schedule off, which is the wrong answer for
                   a VCS that was merely slow or throttling for one tick, so
                   leave the schedule alone and let the next tick try again. *)
                | Error (`Vcs_api_timeout_err operation) ->
                    Logs.err (fun m ->
                        m
                          "%s : DRIFT : LOAD_REMOTE_REPO : TIMEOUT : %s : account = %s : repo = %s"
                          (Builder.log_id s)
                          operation
                          (S.Api.Account.to_string account)
                          (S.Api.Repo.to_string repo));
                    Abbs_fc.return_err `Error
                | Error (`Vcs_api_rate_limit_err operation) ->
                    Logs.err (fun m ->
                        m
                          "%s : DRIFT : LOAD_REMOTE_REPO : RATE_LIMIT : %s : account = %s : repo = \
                           %s"
                          (Builder.log_id s)
                          operation
                          (S.Api.Account.to_string account)
                          (S.Api.Repo.to_string repo));
                    Abbs_fc.return_err `Error
                | Error `Error ->
                    Logs.err (fun m ->
                        m
                          "%s : DRIFT : LOAD_REMOTE_REPO : account = %s : repo = %s"
                          (Builder.log_id s)
                          (S.Api.Account.to_string account)
                          (S.Api.Repo.to_string repo));
                    (* No [remote_repo] in scope, so the default branch's real
                       name is unknowable. A legacy row is reachable only by its
                       '' key; an explicit row by its own name. Nothing is stored
                       here — both are delete keys, permitted by the store
                       contract. *)
                    Builder.run_db s ~f:(fun db ->
                        S.Db.store_drift_schedule
                          ~request_id:(Builder.log_id s)
                          ~branch:(S.Api.Ref.of_string (CCOption.get_or ~default:"" branch))
                          db
                          repo
                          Terrat_base_repo_config_v1.
                            { Drift.enabled = false; schedules = Sln_map.String.empty })
              in
              let open Abb.Future.Infix_monad in
              run
              >>= function
              | Ok () | Error `Noop | Error (`Suspend_eval _) -> Abb.Future.return ()
              | Error (#Builder.err as err) ->
                  Logs.info (fun m -> m "%s : %a" (Builder.log_id s) Builder.pp_err err);
                  Abb.Future.return ())
            schedules
          >>= fun () -> Abbs_fc.return_ok (CCList.length schedules))

    let matched_dirspace_runs =
      run ~name:"matched_dirspace_runs" (fun s { Bs.Fetcher.fetch } ->
          let module Dc = Terrat_change_match3.Dirspace_config in
          let open Irm in
          fetch Keys.all_matches
          >>= fun all_matches ->
          match CCList.map (fun dc -> dc.Dc.dirspace) (CCList.flatten all_matches) with
          | [] -> Fc.return_ok []
          | _ :: _ as dirspaces ->
              fetch Keys.context
              >>= fun context ->
              Builder.run_db s ~f:(fun db ->
                  Tasks_base.query_dirspace_runs_for_context s db context dirspaces))

    let run_plan_changes =
      run ~name:"run_plan_changes" (fun _s { Bs.Fetcher.fetch } ->
          let module Ds = Terrat_intra_pr_hash.Dirspace_state in
          let module P = Terrat_intra_pr_hash.Plan in
          let open Irm in
          fetch Keys.matched_dirspace_runs
          >>= fun runs ->
          let plan_found_changes run =
            match run.Terrat_vcs_provider2.Dirspace_runs.state.Ds.last_plan with
            | Some { P.has_changes; run = _ } -> has_changes
            | None -> false
          in
          Fc.return_ok (if CCList.exists plan_found_changes runs then `Changes else `No_changes))

    let maybe_create_completed_apply_check =
      run ~name:"maybe_create_completed_apply_check" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let module R = Terrat_base_repo_config_v1 in
          let open Irm in
          fetch Keys.repo_config
          >>= fun repo_config ->
          let create_completed_apply_check_on_noop =
            (R.apply_requirements repo_config)
              .R.Apply_requirements.create_completed_apply_check_on_noop
          in
          fetch Keys.all_matches
          >>= fun all_matches ->
          fetch Keys.all_unapplied_matches
          >>= fun all_unapplied_matches ->
          (* No matches at all is gated on the option; matched dirspaces that are all applied are
             not. *)
          match (all_unapplied_matches, all_matches, create_completed_apply_check_on_noop) with
          | [], [], true | [], _ :: _, _ ->
              fetch Keys.run_plan_changes
              >>= fun plan_changes ->
              Tasks_base.create_completed_apply_check
                ~description:(Tasks_base.apply_check_description plan_changes)
                s
                fetcher
          | _ -> Abbs_fc.return_ok ())

    let finalize_unfinished_terrateam_checks =
      run ~name:"finalize_unfinished_terrateam_checks" (fun _s { Bs.Fetcher.fetch } ->
          let module Ch = Terrat_commit_check in
          let module Status = Ch.Status in
          let module Runs = Terrat_vcs_provider2.Dirspace_runs in
          let open Irm in
          fetch Keys.commit_checks
          >>= fun commit_checks ->
          fetch Keys.matched_dirspace_runs
          >>= fun runs ->
          (* The check of a plan still queued or running is not finished: that plan has not run
             yet, and its own result completes the check. *)
          let in_flight_plan_checks =
            CCList.filter_map
              (fun runs ->
                CCOption.map
                  (fun _ ->
                    S.Commit_check.make_dirspace_title
                      ~run_type:"plan"
                      runs.Runs.state.Terrat_intra_pr_hash.Dirspace_state.dirspace)
                  runs.Runs.in_progress_plan)
              runs
          in
          let unfinished =
            CCList.filter_map
              (function
                | { Ch.status = Status.(Completed | Failed | Canceled); _ } -> None
                | { Ch.status = Status.(Queued | Running); title; _ }
                  when Sln_list.String.mem title in_flight_plan_checks -> None
                | { Ch.status = Status.(Queued | Running); title; _ } as c
                  when CCString.prefix ~pre:"terrateam plan" title
                       || CCString.prefix ~pre:"terrateam apply" title -> Some c
                | _ -> None)
              commit_checks
          in
          match unfinished with
          | [] -> Abbs_fc.return_ok ()
          | _ :: _ ->
              (* The run's plans are read only when the combined apply check is among the
                 unfinished checks, because no other check uses them. *)
              let is_combined_apply { Ch.title; status = _; details_url = _; description = _ } =
                CCString.equal title "terrateam apply"
              in
              (if CCList.exists is_combined_apply unfinished then
                 fetch Keys.run_plan_changes
                 >>= fun plan_changes ->
                 Fc.return_ok (Tasks_base.apply_check_description plan_changes)
               else Fc.return_ok "Completed")
              >>= fun combined_description ->
              let unfinished =
                CCList.map
                  (fun c ->
                    let description =
                      if is_combined_apply c then combined_description else "Completed"
                    in
                    { c with Ch.status = Status.Completed; description })
                  unfinished
              in
              fetch Keys.branch_ref
              >>= fun branch_ref ->
              fetch Keys.create_commit_checks
              >>= fun create_commit_checks ->
              create_commit_checks' create_commit_checks branch_ref unfinished)

    let run_next_layer =
      run ~name:"run_next_layer" (fun s { Bs.Fetcher.fetch } ->
          let module Dc = Terrat_change_match3.Dirspace_config in
          let module Pr = Terrat_pull_request in
          (* The two answers that run an autoapply do not start at the same time.  The stack rule
             [auto_apply] applies a plan at once, and [when_modified.autoapply] waits for the
             merge.  A run that completes the plan of an open pull request starts an autoapply for
             its stack rules only: the close event that was refused for a pull request which then
             reopened publishes the same derived marker, and only the merge may run that apply. *)
          let can_stack_auto_apply ~merged ~remaining l =
            CCFun.tap (fun v ->
                Logs.info (fun m ->
                    m "%s : CAN_STACK_AUTO_APPLY : %B : merged=%B" (Builder.log_id s) v merged))
            @@ CCList.exists
                 (fun dc ->
                   (Dc.stack_auto_apply dc || (merged && Dc.autoapply dc))
                   && Work_set.apply_after_is_satisfied ~remaining dc)
                 l
          in
          let module Wm = Terrat_work_manifest3 in
          let open Irm in
          (* A drift whose files changed while it reconciled has a restart job, made when its result
             was handled (RFD 2356).  Run it instead of the next step of this job: the reconcile of
             this job is for a commit that the branch has left. *)
          fetch Keys.job
          >>= fun job ->
          (* A run whose parameter set forces it to fail ends the chain here: the layers after it
             wait for a new plan, the same way they wait when its work manifest fails.  The job is
             already settled failed by the completion that reads the same verdict. *)
          Builder.run_db s ~f:(fun db ->
              S.Job_context.Job.query_force_fail
                ~request_id:(Builder.log_id s)
                db
                ~job_id:job.Tjc.Job.id)
          >>= fun force_fail ->
          if force_fail then (
            Logs.info (fun m ->
                m
                  "%s : FORCE_FAIL : STOP_LAYERS : job=%a"
                  (Builder.log_id s)
                  Uuidm.pp
                  job.Tjc.Job.id);
            Abbs_fc.return_ok ())
          else
            Builder.run_db s ~f:(fun db ->
                S.Db.query_job_restart ~request_id:(Builder.log_id s) ~job_id:job.Tjc.Job.id db
                >>= CCOption.map_or ~default:(Abbs_fc.return_ok None) (fun restart_id ->
                    S.Job_context.Job.query ~request_id:(Builder.log_id s) db ~job_id:restart_id))
            >>= function
            | Some
                ({
                   Tjc.Job.state = Tjc.Job.State.Running;
                   completed_at = _;
                   context = _;
                   created_at = _;
                   id = _;
                   initiator = _;
                   type_ = _;
                   updated_at = _;
                 } as restart) ->
                Logs.info (fun m ->
                    m
                      "%s : DRIFT : RUN_RESTART : job=%a"
                      (Builder.log_id s)
                      Uuidm.pp
                      restart.Tjc.Job.id);
                let s' =
                  s
                  |> Builder.State.orig_store
                  |> Keys.Key.add Keys.job restart
                  |> Keys.Key.add Keys.work_manifest_event None
                  |> Builder.State.forward_store_value Keys.context s
                  |> Tasks_base.forward_std_keys s
                  |> CCFun.flip Builder.State.set_orig_store s
                  |> Builder.State.set_log_id (Uuidm.to_string restart.Tjc.Job.id)
                in
                Builder.eval s' Keys.run_plan
            | Some _ ->
                (* The restart is already over, and it went on from there on its own. *)
                Abbs_fc.return_ok ()
            | None -> (
                match job with
                | {
                 Tjc.Job.type_ =
                   Tjc.Job.Type_.Plan
                     {
                       kind =
                         Some (Tjc.Job.Type_.Kind.Drift { reconcile = true; restart_on_change = _ })
                         as kind;
                       tag_query;
                       parameters;
                     };
                 id = plan_job_id;
                 context;
                 initiator;
                 _;
                } ->
                    (* If we've just finished a drift plan with reconciliation on,
                 then time to run the apply *)
                    Logs.info (fun m -> m "%s : DRIFT : RECONCILE" (Builder.log_id s));
                    (* The apply continues the plan, thus it takes the place of the plan in a chain of
                     restarts, and a restart from the apply counts every restart before it. *)
                    Builder.run_db s ~f:(fun db ->
                        S.Job_context.Job.create
                          ~request_id:(Builder.log_id s)
                          ~continuation_of:plan_job_id
                          db
                          (Tjc.Job.Type_.Apply { tag_query; kind; force = false; parameters })
                          context
                          initiator
                        >>= fun job ->
                        S.Db.inherit_job_restart_of
                          ~request_id:(Builder.log_id s)
                          ~job_id:job.Tjc.Job.id
                          ~from_job_id:plan_job_id
                          db
                        >>| fun () -> job)
                    >>= fun job ->
                    Logs.info (fun m ->
                        m "%s : CREATE_JOB : new_job= %a" (Builder.log_id s) Uuidm.pp job.Tjc.Job.id);
                    let s' =
                      s
                      |> Builder.State.orig_store
                      |> Keys.Key.add Keys.job job
                      |> Keys.Key.add Keys.work_manifest_event None
                      |> Builder.State.forward_store_value Keys.context s
                      |> Tasks_base.forward_std_keys s
                      |> CCFun.flip Builder.State.set_orig_store s
                      |> Builder.State.set_log_id (Uuidm.to_string job.Tjc.Job.id)
                    in
                    Builder.eval s' Keys.run_apply
                | {
                 Tjc.Job.type_ = Tjc.Job.Type_.Plan { kind = Some (Tjc.Job.Type_.Kind.Drift _); _ };
                 _;
                } ->
                    Logs.info (fun m -> m "%s : DRIFT_COMPLETE" (Builder.log_id s));
                    Abbs_fc.return_ok ()
                | ( { Tjc.Job.type_ = Tjc.Job.Type_.Apply _; _ }
                  | { Tjc.Job.type_ = Tjc.Job.Type_.Autoapply; _ }
                  | { Tjc.Job.type_ = Tjc.Job.Type_.Autoplan; _ }
                  | { Tjc.Job.type_ = Tjc.Job.Type_.Plan _; _ } ) as job -> (
                    fetch Keys.all_unapplied_matches
                    >>= function
                    | [] ->
                        Logs.info (fun m -> m "%s : ALL_DIRSPACES_APPLIED" (Builder.log_id s));
                        fetch Keys.maybe_create_completed_apply_check
                        >>= fun () ->
                        fetch Keys.finalize_unfinished_terrateam_checks
                        >>= fun () ->
                        (* The run is complete: the kept dirspaces get their checks and their
                         summary states here.  A dirspace the run output-pruned (RFD 2110) is
                         neither in the work manifests of the job nor unapplied, so it settles
                         applied in the unified summary comment. *)
                        fetch Keys.kept_dirspace_checks >>= fun () -> fetch Keys.maybe_automerge
                    | _ :: _ as all_unapplied_matches -> (
                        fetch Keys.working_layer
                        >>= fun working_layer ->
                        fetch Keys.synthesized_config
                        >>= fun config ->
                        fetch Keys.work_manifests_for_job
                        >>= fun work_manifests ->
                        let just_ran =
                          CCList.flat_map
                            (fun {
                                   Wm.changes;
                                   account = _;
                                   base_ref = _;
                                   branch = _;
                                   branch_ref = _;
                                   completed_at = _;
                                   created_at = _;
                                   denied_dirspaces = _;
                                   environment = _;
                                   id = _;
                                   initiator = _;
                                   params = _;
                                   run_id = _;
                                   runs_on = _;
                                   state = _;
                                   steps = _;
                                   tag_query = _;
                                   target = _;
                                 }
                               -> CCList.map Terrat_change.Dirspaceflow.to_dirspace changes)
                            work_manifests
                        in
                        (* Start another round only if this work manifest left
                     something ready that was not ready before.

                     "Did the first layer gain a member" is the test, not "is
                     what just ran disjoint from the first layer".  After an
                     apply the two are always disjoint, because an applied
                     dirspace has already left the run, so the disjoint test
                     would fire every single time.

                     A plan, in turn, leaves everything it planned in the run,
                     so the first layer is the one it has just planned and
                     nothing is gained.  That is what stops a run from planning
                     the same layer over and over -- and it also holds for a
                     partial apply, which frees nobody and must not set another
                     plan going. *)
                        if Work_set.next_round_ready ~config ~all_unapplied_matches ~just_ran then (
                          let { Tjc.Job.context; initiator; type_; _ } = job in
                          let job_type =
                            match type_ with
                            | Tjc.Job.Type_.(
                                ( Plan { tag_query; kind = Some _ as kind; parameters }
                                | Apply { tag_query; kind = Some _ as kind; force = _; parameters }
                                  )) -> Tjc.Job.Type_.(Plan { tag_query; kind; parameters })
                            | Tjc.Job.Type_.(
                                ( Apply { tag_query = _; parameters; kind = None; force = _ }
                                | Plan { parameters; kind = None; tag_query = _ } )) ->
                                (* The next layer is the same run, thus it carries the run's
                                 parameters.  [any] leaves the job a layer plan and keeps [force]
                                 empty, because both decisions read
                                 {!Terrat_tag_query.selects_dirspaces_only}, which answers false
                                 for [any].  The work manifest and the plan payload then stamp the
                                 parameters, which an [Autoplan] cannot carry. *)
                                Tjc.Job.Type_.(
                                  Plan { tag_query = Terrat_tag_query.any; kind = None; parameters })
                            | Tjc.Job.Type_.Autoapply
                            | Tjc.Job.Type_.Autoplan
                            | Tjc.Job.Type_.Gate_approval _
                            | Tjc.Job.Type_.Help
                            | Tjc.Job.Type_.Index
                            | Tjc.Job.Type_.Push
                            | Tjc.Job.Type_.Repo_config
                            | Tjc.Job.Type_.Unlock _ -> Tjc.Job.Type_.Autoplan
                          in
                          Builder.run_db s ~f:(fun db ->
                              S.Job_context.Job.create
                                ~request_id:(Builder.log_id s)
                                ~continuation_of:job.Tjc.Job.id
                                db
                                job_type
                                context
                                initiator)
                          >>= fun job ->
                          Logs.info (fun m ->
                              m
                                "%s : CREATE_JOB : new_job= %a"
                                (Builder.log_id s)
                                Uuidm.pp
                                job.Tjc.Job.id);
                          let s' =
                            s
                            |> Builder.State.orig_store
                            |> Keys.Key.add Keys.job job
                            |> Keys.Key.add Keys.work_manifest_event None
                            |> Builder.State.forward_store_value Keys.context s
                            |> Tasks_base.forward_std_keys s
                            |> CCFun.flip Builder.State.set_orig_store s
                            |> Builder.State.set_log_id (Uuidm.to_string job.Tjc.Job.id)
                          in
                          Builder.eval s' Keys.run_plan)
                        else
                          match job with
                          | { Tjc.Job.type_ = Tjc.Job.Type_.Apply _; _ } -> Abbs_fc.return_ok ()
                          | {
                              Tjc.Job.type_ = Tjc.Job.Type_.(Plan _ | Autoplan);
                              context;
                              initiator;
                              _;
                            } as job ->
                              (match context.Tjc.Context.scope with
                                | Tjc.Context.Scope.Pull_request _ -> (
                                    fetch Keys.pull_request
                                    >>| fun pull_request ->
                                    match S.Api.Pull_request.state pull_request with
                                    | Pr.State.Merged _ -> true
                                    | Pr.State.Open | Pr.State.Closed -> false)
                                | Tjc.Context.Scope.Branch _ -> Abbs_fc.return_ok false)
                              >>= fun merged ->
                              if
                                can_stack_auto_apply
                                  ~merged
                                  ~remaining:(CCList.flatten all_unapplied_matches)
                                  working_layer
                              then (
                                Builder.run_db s ~f:(fun db ->
                                    S.Job_context.Job.create
                                      ~request_id:(Builder.log_id s)
                                      ~continuation_of:job.Tjc.Job.id
                                      db
                                      Tjc.Job.Type_.Autoapply
                                      context
                                      initiator)
                                >>= fun job ->
                                Logs.info (fun m ->
                                    m
                                      "%s : CREATE_JOB : new_job= %a"
                                      (Builder.log_id s)
                                      Uuidm.pp
                                      job.Tjc.Job.id);
                                let s' =
                                  s
                                  |> Builder.State.orig_store
                                  |> Keys.Key.add Keys.job job
                                  |> Keys.Key.add Keys.work_manifest_event None
                                  |> Builder.State.forward_store_value Keys.context s
                                  |> Tasks_base.forward_std_keys s
                                  |> CCFun.flip Builder.State.set_orig_store s
                                  |> Builder.State.set_log_id (Uuidm.to_string job.Tjc.Job.id)
                                in
                                Builder.eval s' Keys.run_apply)
                              else Abbs_fc.return_ok ()
                          | {
                           Tjc.Job.type_ =
                             Tjc.Job.Type_.(
                               ( Autoapply
                               | Gate_approval _
                               | Help
                               | Index
                               | Repo_config
                               | Unlock _
                               | Push ));
                           _;
                          } -> Abbs_fc.return_ok ()))
                | { Tjc.Job.type_ = Tjc.Job.Type_.Gate_approval _; _ }
                | { Tjc.Job.type_ = Tjc.Job.Type_.Help; _ }
                | { Tjc.Job.type_ = Tjc.Job.Type_.Index; _ }
                | { Tjc.Job.type_ = Tjc.Job.Type_.Repo_config; _ }
                | { Tjc.Job.type_ = Tjc.Job.Type_.Unlock _; _ }
                | {
                    Tjc.Job.type_ = Tjc.Job.Type_.Push;
                    completed_at = _;
                    context = _;
                    created_at = _;
                    id = _;
                    initiator = _;
                    state = _;
                    updated_at = _;
                  } -> Abbs_fc.return_ok ()))

    let complete_no_change_dirspaces =
      run ~name:"complete_no_change_dirspaces" (fun s { Bs.Fetcher.fetch } ->
          let module Wm = Terrat_work_manifest3 in
          let module Dc = Terrat_change_match3.Dirspace_config in
          let open Irm in
          fetch Keys.work_manifests_for_job
          >>= fun work_manifests ->
          let changes =
            CCList.flat_map
              (fun ({ Wm.changes; _ } as wm) ->
                CCList.map (fun c -> (wm, Terrat_change.Dirspaceflow.to_dirspace c)) changes)
              work_manifests
          in
          fetch Keys.all_unapplied_matches
          >>= fun all_unapplied_matches ->
          let unapplied_dirspaces =
            Terrat_data.Dirspace_set.of_list
              (CCList.map
                 (fun { Dc.dirspace; _ } -> dirspace)
                 (CCList.flatten all_unapplied_matches))
          in
          let applied_changes =
            CCList.filter
              (fun (_, dirspace) -> not (Terrat_data.Dirspace_set.mem dirspace unapplied_dirspaces))
              changes
          in
          fetch Keys.account
          >>= fun account ->
          fetch Keys.repo
          >>= fun repo ->
          fetch Keys.status_checks_enabled
          >>= fun status_checks_enabled ->
          let run_type = Wm.Step.to_string Wm.Step.Apply in
          let checks =
            if status_checks_enabled ~run:`Apply then
              CCList.map
                (fun (work_manifest, dirspace) ->
                  S.Commit_check.make_dirspace
                    ~config:(Builder.State.config s)
                    ~description:(Tasks_base.apply_check_description `No_changes)
                    ~run_type
                    ~dirspace
                    ~status:Terrat_commit_check.Status.Completed
                    ~work_manifest
                    ~repo
                    ~account
                    ())
                applied_changes
            else []
          in
          fetch Keys.branch_ref
          >>= fun branch_ref ->
          fetch Keys.create_commit_checks
          >>= fun create_commit_checks ->
          create_commit_checks' create_commit_checks branch_ref checks
          >>= fun () -> fetch Keys.kept_dirspace_checks)

    (* A push to an open pull request makes a new head with no checks.  The intra-PR rule keeps the
       dirspaces whose files did not change, and runs nothing for them, thus nothing else writes
       their checks on the new head (RFD 2356).  A later evaluation can also find that a stale run
       is good again (retroactive freshness), and its checks must say so.

       Each dirspace of the pull request which this job does not run gets the check of its runs:
       Completed for a plan which still stands and for an applied dirspace, Failed when its newest
       run of that type failed.  A check which already says the same, or which is Queued or Running
       because another job runs it now, is not written.  The combined apply check follows the
       unapplied dirspaces. *)
    let kept_dirspace_checks =
      run ~name:"kept_dirspace_checks" (fun s ({ Bs.Fetcher.fetch } as fetcher) ->
          let module Wm = Terrat_work_manifest3 in
          let module K = Tasks_base.Kept in
          let module Status = Terrat_commit_check.Status in
          let open Irm in
          K.query s fetcher
          >>= function
          | None -> Abbs_fc.return_ok ()
          | Some kept -> (
              fetch Keys.matches
              >>= fun { Keys.Matches.all_unapplied_matches; _ } ->
              fetch Keys.branch_ref
              >>= fun branch_ref ->
              (* The states of the kept dirspaces are stored before the checks because a plan
                 comment of a push carries the plans that still count, and the render reads those
                 states.  The checks read the live list of the forge, thus their order against the
                 store does not matter. *)
              K.store s fetcher kept ~sha:branch_ref
              >>= fun () ->
              fetch Keys.account
              >>= fun account ->
              fetch Keys.repo
              >>= fun repo ->
              fetch Keys.repo_config
              >>= fun repo_config ->
              fetch Keys.status_checks_enabled
              >>= fun status_checks_enabled ->
              fetch Keys.commit_checks
              >>= fun commit_checks ->
              let kept_planned = K.kept_planned kept in
              let kept_applied = K.kept_applied kept in
              let failed_plans = K.failed_plans kept in
              let failed_applies = K.failed_applies kept in
              let plan_changes = K.plan_changes kept in
              let plan_in_flight = K.plan_in_flight kept in
              (* A newest run which failed says more than a run which stands, thus it decides the
                     status of the check. *)
              let checks_of ~run ~step ~failed ~completed dirspaces =
                let dirspaces =
                  CCList.sort_uniq
                    ~cmp:Terrat_dirspace.compare
                    (dirspaces @ Terrat_data.Dirspace_set.to_list failed)
                in
                if status_checks_enabled ~run then
                  CCList.map
                    (fun dirspace ->
                      let status, description =
                        if Terrat_data.Dirspace_set.mem dirspace failed then
                          (Status.Failed, "Failed")
                        else (Status.Completed, completed dirspace)
                      in
                      S.Commit_check.make_dirspace
                        ?work_manifest_id:(K.work_manifest kept step dirspace)
                        ~config:(Builder.State.config s)
                        ~description
                        ~run_type:(Wm.Step.to_string step)
                        ~dirspace
                        ~status
                        ~repo
                        ~account
                        ())
                    dirspaces
                else []
              in
              (* [needed] reads only the forge's live check list, never the database.  The
                     plan arm holds back the dirspaces whose plan is still queued or running, so
                     a kept dirspace whose plan is in flight waits for that plan's own verdict
                     even when this read runs before the plan's [Queued] check is visible. *)
              let needed { Terrat_commit_check.title; status; details_url = _; description = _ } =
                CCOption.for_all
                  (function
                    | {
                        Terrat_commit_check.status = Status.(Queued | Running);
                        details_url = _;
                        description = _;
                        title = _;
                      } -> false
                    | {
                        Terrat_commit_check.status = existing;
                        details_url = _;
                        description = _;
                        title = _;
                      } -> not (Status.equal existing status))
                  (CCList.find_opt
                     (fun {
                            Terrat_commit_check.title = existing;
                            details_url = _;
                            description = _;
                            status = _;
                          }
                        -> CCString.equal existing title)
                     commit_checks)
              in
              let checks =
                CCList.filter
                  needed
                  (checks_of
                     ~run:`Plan
                     ~step:Wm.Step.Plan
                     ~failed:failed_plans
                     ~completed:(CCFun.const "Completed")
                     (CCList.filter
                        (fun dirspace -> not (Terrat_data.Dirspace_set.mem dirspace plan_in_flight))
                        kept_planned)
                  @ checks_of
                      ~run:`Apply
                      ~step:Wm.Step.Apply
                      ~failed:failed_applies
                      ~completed:(fun dirspace ->
                        match Terrat_data.Dirspace_map.find_opt dirspace plan_changes with
                        | Some plan_changes -> Tasks_base.apply_check_description plan_changes
                        | None -> Tasks_base.apply_check_description `Not_run)
                      kept_applied)
              in
              Logs.info (fun m ->
                  m
                    "%s : KEPT_DIRSPACE_CHECKS : planned=%d : applied=%d : failed=%d : written=%d"
                    (Builder.log_id s)
                    (CCList.length kept_planned)
                    (CCList.length kept_applied)
                    (Terrat_data.Dirspace_set.cardinal
                       (Terrat_data.Dirspace_set.union failed_plans failed_applies))
                    (CCList.length checks));
              fetch Keys.create_commit_checks
              >>= fun create_commit_checks ->
              create_commit_checks' create_commit_checks branch_ref checks
              >>= fun () ->
              match CCList.flatten all_unapplied_matches with
              | [] -> fetch Keys.maybe_create_completed_apply_check
              | _ :: _ as unapplied_matches ->
                  let apply_requirements =
                    Terrat_base_repo_config_v1.apply_requirements repo_config
                  in
                  let apply_check_failed =
                    CCList.exists
                      (function
                        | {
                            Terrat_commit_check.title;
                            status = Status.Failed;
                            details_url = _;
                            description = _;
                          } -> CCString.equal title "terrateam apply"
                        | {
                            Terrat_commit_check.status =
                              Status.(Queued | Running | Completed | Canceled);
                            title = _;
                            details_url = _;
                            description = _;
                          } -> false)
                      commit_checks
                  in
                  (* A kept dirspace whose newest apply failed is still failed at the head, thus so
                     is the combined apply check. *)
                  create_commit_checks'
                    create_commit_checks
                    branch_ref
                    (if Terrat_data.Dirspace_set.is_empty failed_applies then
                       Tasks_base.pending_apply_check
                         ~config:(Builder.State.config s)
                         ~account
                         ~repo
                         ~apply_requirements
                         ~replace_failed:false
                         ~commit_checks
                         unapplied_matches
                     else if apply_check_failed then []
                     else
                       Tasks_base.failed_apply_check
                         ~config:(Builder.State.config s)
                         ~account
                         ~repo
                         ~apply_requirements)))
  end

  let default_tasks () =
    let coerce = Builder.coerce_to_task in
    Hmap.empty
    |> Hmap.add (coerce Keys.access_control) Tasks.access_control
    |> Hmap.add (coerce Keys.account_status) Tasks.account_status
    |> Hmap.add (coerce Keys.all_matches) Tasks.all_matches
    |> Hmap.add (coerce Keys.all_tag_query_matches) Tasks.all_tag_query_matches
    |> Hmap.add (coerce Keys.all_unapplied_matches) Tasks.all_unapplied_matches
    |> Hmap.add (coerce Keys.matched_dirspace_runs) Tasks.matched_dirspace_runs
    |> Hmap.add (coerce Keys.run_plan_changes) Tasks.run_plan_changes
    |> Hmap.add (coerce Keys.already_planned_matches) Tasks.already_planned_matches
    |> Hmap.add (coerce Keys.plan_in_progress_matches) Tasks.plan_in_progress_matches
    |> Hmap.add (coerce Keys.applied_dirspaces) Tasks.applied_dirspaces
    |> Hmap.add (coerce Keys.branch_dirspaces) Tasks.branch_dirspaces
    |> Hmap.add (coerce Keys.built_repo_config_branch) Tasks.built_repo_config_branch
    |> Hmap.add
         (coerce Keys.built_repo_config_branch_wm_completed)
         Tasks.built_repo_config_branch_wm_completed
    |> Hmap.add (coerce Keys.built_repo_config_dest_branch) Tasks.built_repo_config_dest_branch
    |> Hmap.add
         (coerce Keys.built_repo_config_dest_branch_wm_completed)
         Tasks.built_repo_config_dest_branch_wm_completed
    |> Hmap.add (coerce Keys.built_repo_index_branch) Tasks.built_repo_index_branch
    |> Hmap.add (coerce Keys.built_repo_index_dest_branch) Tasks.built_repo_index_dest_branch
    |> Hmap.add (coerce Keys.built_repo_tree_branch) Tasks.built_repo_tree_branch
    |> Hmap.add (coerce Keys.built_repo_tree_dest_branch) Tasks.built_repo_tree_dest_branch
    |> Hmap.add (coerce Keys.check_account_status_expired) Tasks.check_account_status_expired
    |> Hmap.add (coerce Keys.check_account_tier) Tasks.check_account_tier
    |> Hmap.add (coerce Keys.check_prechecks) Tasks.check_prechecks
    |> Hmap.add (coerce Keys.check_valid_destination_branch) Tasks.check_valid_destination_branch
    |> Hmap.add (coerce Keys.client) Tasks.client
    |> Hmap.add (coerce Keys.commit_checks) Tasks.commit_checks
    |> Hmap.add (coerce Keys.complete_no_change_dirspaces) Tasks.complete_no_change_dirspaces
    |> Hmap.add (coerce Keys.kept_dirspace_checks) Tasks.kept_dirspace_checks
    |> Hmap.add (coerce Keys.compute_node) Tasks.compute_node
    |> Hmap.add (coerce Keys.compute_node_id) Tasks.compute_node_id
    |> Hmap.add (coerce Keys.context) Tasks.context
    |> Hmap.add (coerce Keys.context_id) Tasks.context_id
    |> Hmap.add (coerce Keys.default_branch_sha) Tasks.default_branch_sha
    |> Hmap.add (coerce Keys.derived_repo_config) Tasks.derived_repo_config
    |> Hmap.add (coerce Keys.derived_repo_config_dest_branch) Tasks.derived_repo_config_dest_branch
    |> Hmap.add
         (coerce Keys.derived_repo_config_dest_branch_empty_index)
         Tasks.derived_repo_config_dest_branch_empty_index
    |> Hmap.add (coerce Keys.derived_repo_config_empty_index) Tasks.derived_repo_config_empty_index
    |> Hmap.add (coerce Keys.dest_branch_dirspaces) Tasks.dest_branch_dirspaces
    |> Hmap.add (coerce Keys.eval_compute_node_poll) Tasks.eval_compute_node_poll
    |> Hmap.add (coerce Keys.eval_push_event) Tasks.eval_push_event
    |> Hmap.add (coerce Keys.eval_work_manifest_event) Tasks.eval_work_manifest_event
    |> Hmap.add (coerce Keys.eval_work_manifest_failure) Tasks.eval_work_manifest_failure
    |> Hmap.add (coerce Keys.release_compute_node_work) Tasks.release_compute_node_work
    |> Hmap.add
         (coerce Keys.finalize_unfinished_terrateam_checks)
         Tasks.finalize_unfinished_terrateam_checks
    |> Hmap.add (coerce Keys.initiator) Tasks.initiator
    |> Hmap.add (coerce Keys.iter_job) Tasks.iter_job
    |> Hmap.add (coerce Keys.matches) Tasks.matches
    |> Hmap.add (coerce Keys.maybe_complete_job) Tasks.maybe_complete_job
    |> Hmap.add
         (coerce Keys.maybe_complete_job_from_work_manifest_event)
         Tasks.maybe_complete_job_from_work_manifest_event
    |> Hmap.add
         (coerce Keys.maybe_create_completed_apply_check)
         Tasks.maybe_create_completed_apply_check
    |> Hmap.add (coerce Keys.publish_dest_branch_no_match) Tasks.publish_dest_branch_no_match
    |> Hmap.add (coerce Keys.repo_config) Tasks.repo_config
    |> Hmap.add (coerce Keys.repo_config_dest_branch) Tasks.repo_config_dest_branch
    |> Hmap.add (coerce Keys.repo_config_dest_branch_raw') Tasks.repo_config_dest_branch_raw'
    |> Hmap.add (coerce Keys.repo_config_dest_branch_raw) Tasks.repo_config_dest_branch_raw
    |> Hmap.add
         (coerce Keys.repo_config_dest_branch_with_provenance)
         Tasks.repo_config_dest_branch_with_provenance
    |> Hmap.add (coerce Keys.repo_config_raw') Tasks.repo_config_raw'
    |> Hmap.add (coerce Keys.repo_config_raw) Tasks.repo_config_raw
    |> Hmap.add (coerce Keys.repo_config_system_defaults) Tasks.repo_config_system_defaults
    |> Hmap.add (coerce Keys.repo_config_with_provenance) Tasks.repo_config_with_provenance
    |> Hmap.add (coerce Keys.repo_index_branch) Tasks.repo_index_branch
    |> Hmap.add (coerce Keys.repo_index_branch_wm_completed) Tasks.repo_index_branch_wm_completed
    |> Hmap.add (coerce Keys.repo_index_dest_branch) Tasks.repo_index_dest_branch
    |> Hmap.add
         (coerce Keys.repo_index_dest_branch_wm_completed)
         Tasks.repo_index_dest_branch_wm_completed
    |> Hmap.add (coerce Keys.repo_tree_branch) Tasks.repo_tree_branch
    |> Hmap.add (coerce Keys.repo_tree_branch_wm_completed) Tasks.repo_tree_branch_wm_completed
    |> Hmap.add (coerce Keys.repo_tree_dest_branch) Tasks.repo_tree_dest_branch
    |> Hmap.add
         (coerce Keys.repo_tree_dest_branch_wm_completed)
         Tasks.repo_tree_dest_branch_wm_completed
    |> Hmap.add (coerce Keys.reruns) Tasks.reruns
    |> Hmap.add (coerce Keys.refs) Tasks.refs
    |> Hmap.add (coerce Keys.run_apply) Tasks.run_apply
    |> Hmap.add (coerce Keys.run_missing_drift_schedules) Tasks.run_missing_drift_schedules
    |> Hmap.add (coerce Keys.run_next_layer) Tasks.run_next_layer
    |> Hmap.add (coerce Keys.run_plan) Tasks.run_plan
    |> Hmap.add (coerce Keys.status_checks_enabled) Tasks.status_checks_enabled
    |> Hmap.add (coerce Keys.synthesized_config) Tasks.synthesized_config
    |> Hmap.add (coerce Keys.synthesized_config_dest_branch) Tasks.synthesized_config_dest_branch
    |> Hmap.add
         (coerce Keys.synthesized_config_dest_branch_empty_index)
         Tasks.synthesized_config_dest_branch_empty_index
    |> Hmap.add (coerce Keys.synthesized_config_empty_index) Tasks.synthesized_config_empty_index
    |> Hmap.add (coerce Keys.target) Tasks.target
    |> Hmap.add (coerce Keys.update_context_branch_hashes) Tasks.update_context_branch_hashes
    |> Hmap.add (coerce Keys.user) Tasks.user
    |> Hmap.add (coerce Keys.work_manifest_event) Tasks.work_manifest_event
    |> Hmap.add (coerce Keys.work_manifest_event_job) Tasks.work_manifest_event_job
    |> Hmap.add (coerce Keys.work_manifests_for_job) Tasks.work_manifests_for_job
    |> Hmap.add (coerce Keys.work_manifest_start_timeout) Tasks.work_manifest_start_timeout
    |> Hmap.add (coerce Keys.working_layer) Tasks.working_layer
    |> Hmap.add (coerce Keys.working_set_matches) Tasks.working_set_matches
end

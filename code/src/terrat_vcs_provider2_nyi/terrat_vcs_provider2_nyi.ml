[@@@warning "-32-53"]

let name = "nyi"
let enforce_installation_access ~request_id use account_id db = raise (Failure "nyi")

module Api = Terrat_vcs_api_nyi

module Unlock_id = struct
  type t = unit

  let of_pull_request id = raise (Failure "nyi")
  let drift () = raise (Failure "nyi")
  let to_string t = raise (Failure "nyi")
  let pull_request t = raise (Failure "nyi")
end

module Db = struct
  type t = Pgsql_io.t

  let store_account_repository ~request_id db account repo = raise (Failure "nyi")
  let lock_repository ~request_id db account repo = raise (Failure "nyi")
  let store_pull_request ~request_id db pull_request = raise (Failure "nyi")
  let store_index ~request_id db work_manifest_id index = raise (Failure "nyi")
  let store_index_result ~request_id db work_manifest_id index_result = raise (Failure "nyi")
  let store_repo_config_json ~request_id db account ref_ json = raise (Failure "nyi")

  let store_repo_config_history ~request_id db account repo ~branch ~sha json =
    raise (Failure "nyi")

  let store_repo_tree ~request_id ~built_by_script db account ref_ files = raise (Failure "nyi")
  let store_flow_state ~request_id db work_manifest_id state = raise (Failure "nyi")

  let store_dirspaceflows ~request_id ~base_ref ~branch_ref ~lock_policy db repo dirspaceflows =
    raise (Failure "nyi")

  let store_tf_operation_result ~request_id ~force_fail db work_manifest_id result =
    raise (Failure "nyi")

  let store_tf_operation_result2 ~request_id ~force_fail db work_manifest_id result =
    raise (Failure "nyi")

  let store_drift_schedule ~request_id db repo ~branch drift = raise (Failure "nyi")

  let migrate_default_branch_drift_schedule ~request_id db repo ~branch ~name =
    raise (Failure "nyi")

  let query_account_status ~request_id db account = raise (Failure "nyi")
  let query_index ~request_id db account ref_ = raise (Failure "nyi")
  let query_repo_config_json ~request_id db account ref_ = raise (Failure "nyi")

  let query_recent_derived_repo_config ~request_id db account repo ~branch ~shas ~stale_min =
    raise (Failure "nyi")

  let query_repo_tree ?base_ref ~request_id db accoutn ref_ = raise (Failure "nyi")
  let query_repo_tree_built ~request_id ~script_only db account ref_ = raise (Failure "nyi")
  let query_repo_tree_changes ~request_id ~base_ref db account ref_ = raise (Failure "nyi")
  let query_dirspace_runs_for_context ~request_id db context dirspaces = raise (Failure "nyi")

  let store_dirspace_summaries ~request_id db context ~sha ~work_manifest summaries =
    raise (Failure "nyi")

  let query_next_pending_work_manifest
      ?new_age
      ~exclude_jobs:_
      ~request_id
      ~stategraph_parallel_applies
      db =
    raise (Failure "nyi")

  let claim_work_manifest_job ~request_id ~job_id db = raise (Failure "nyi")

  let work_manifest_can_run ~request_id ~work_manifest_id ~stategraph_parallel_applies db =
    raise (Failure "nyi")

  let set_job_restart_of ~request_id ~job_id ~restart_of db = raise (Failure "nyi")
  let inherit_job_restart_of ~request_id ~job_id ~from_job_id db = raise (Failure "nyi")
  let query_job_restart ~request_id ~job_id db = raise (Failure "nyi")
  let query_job_restart_depth ~request_id ~job_id db = raise (Failure "nyi")
  let query_plan_superseded ~request_id ~job_id ~work_manifest_id db = raise (Failure "nyi")
  let query_flow_state ~request_id db work_manifest_id = raise (Failure "nyi")
  let delete_flow_state ~request_id db work_manifest_id = raise (Failure "nyi")
  let query_pull_request_out_of_change_applies ~request_id db pull_request = raise (Failure "nyi")
  let store_pruned_dirspaces_in_tx ~request_id db pull_request dirspaces = raise (Failure "nyi")
  let query_dirspace_outputs ~request_id db pull_request dirspaces = raise (Failure "nyi")
  let query_applied_dirspaces_for_context ~request_id db context = raise (Failure "nyi")
  let query_applied_dirspaces ~request_id db pull_request = raise (Failure "nyi")

  let query_dirspaces_without_valid_plans
      ~request_id
      ~base_ref
      ~branch_ref
      ~stategraph_parallel_apply_dirspaces:_
      db
      pull_request
      dirspaces =
    raise (Failure "nyi")

  let query_conflicting_work_manifests_in_repo ~request_id db pull_request dirspaces op =
    raise (Failure "nyi")

  let query_conflicting_work_manifests_in_repo_for_context
      ~request_id
      ~job_id
      ~start_timeout
      ~changed_dirspaces
      ~stategraph_parallel_apply_dirspaces:_
      db
      context
      dirspaces
      op =
    raise (Failure "nyi")

  let query_blocking_work_manifests_in_repo_for_context
      ~request_id
      ~job_id
      db
      context
      dirspaces
      ~stategraph_parallel_apply_dirspaces:_ =
    raise (Failure "nyi")

  let query_dirspaces_owned_by_other_pull_requests
      ~request_id
      db
      pull_request
      dirspaces
      ~stategraph_parallel_apply_dirspaces:_ =
    raise (Failure "nyi")

  let query_parallel_apply_transactions ~request_id db pull_request dirspaces =
    raise (Failure "nyi")

  let query_pull_request_core_id ~request_id db repo pull_request_id = raise (Failure "nyi")
  let query_releasable_stategraph_hold ~request_id db work_manifest_id = raise (Failure "nyi")
  let query_missing_drift_scheduled_runs ~request_id db = raise (Failure "nyi")
  let cleanup_repo_configs ~request_id db = raise (Failure "nyi")
  let cleanup_flow_states ~request_id db = raise (Failure "nyi")
  let cleanup_plans ~request_id db = raise (Failure "nyi")
  let cleanup_stale_work_manifests ~request_id db = raise (Failure "nyi")
  let unlock ~request_id db repo unlock_id = raise (Failure "nyi")
  let query_plan ~request_id db work_manifest_id dirspace = raise (Failure "nyi")
  let store_plan ~request_id db work_manifest_id dirspace data has_changes = raise (Failure "nyi")
  let store_branch_hash ~request_id ~branch_name ~branch_ref repo db = raise (Failure "nyi")
  let query_repo_by_id ~request_id db installation_id repo_id = raise (Failure "nyi")
  let delete_repo ~request_id db installation_id repo_id = raise (Failure "nyi")
end

module Apply_requirements = struct
  module Result = struct
    type t

    let passed t = raise (Failure "nyi")
    let approved_reviews t = raise (Failure "nyi")
  end

  let eval ~request_id config user client repo_config pull_request dirspace_configs =
    raise (Failure "nyi")
end

module Tier = struct
  let check ~request_id user account db = raise (Failure "nyi")
end

module Gate = struct
  let add_approval ~request_id ~token ~approver pull_request db = raise (Failure "nyi")
  let eval ~request_id client dirspaces pull_request db = raise (Failure "nyi")
end

module Comment = struct
  let publish_comment ~request_id ~brand client user pull_request msg = raise (Failure "nyi")
  let prepare_classic ~request_id ~brand client pull_request payload = raise (Failure "nyi")

  let drain_unified_comment ~request_id ~fetch_brand config storage work_manifest_id =
    raise (Failure "nyi")

  let drain_unified_comment_for_pull_request
      ~request_id
      ~fetch_brand
      config
      storage
      repo
      pull_request_id =
    raise (Failure "nyi")

  let mark_unified_comment_dirty ~request_id db work_manifest_id = raise (Failure "nyi")

  let publish_unified_comment_at_start
      ~request_id
      ~fetch_brand
      ~repo_config
      config
      db
      work_manifest_id =
    raise (Failure "nyi")
end

module Repo_config = struct
  let fetch_brand ~request_id client repo = raise (Failure "nyi")

  let fetch_with_provenance ?system_defaults ?built_config request_id client repo ref_ =
    raise (Failure "nyi")
end

module Access_control = struct
  let query ~request_id client repo user match_ = raise (Failure "nyi")
  let is_ci_changed ~request_id client repo diffs = raise (Failure "nyi")
end

module Commit_check = struct
  let make_dirspace_title ~run_type dirspace = raise (Failure "nyi")

  let make_dirspace
      ?work_manifest
      ?work_manifest_id
      ?resource_summary
      ~config
      ~description
      ~run_type
      ~dirspace
      ~status
      ~repo
      ~account
      () =
    raise (Failure "nyi")

  let make_hook ?work_manifest ~config ~description ~run_type ~hook ~status ~repo ~account () =
    raise (Failure "nyi")

  let make_str ?work_manifest ~config ~description ~status ~repo ~account s = raise (Failure "nyi")
end

module Work_manifest = struct
  let run ~request_id ~compute_node_id config client work_manifest = raise (Failure "nyi")
  let create ~request_id db work_manifest = raise (Failure "nyi")
  let query' ~request_id db ids = raise (Failure "nyi")
  let query ~request_id db work_manifest_id = raise (Failure "nyi")
  let query_by_run_id ~request_id db account run_id = raise (Failure "nyi")
  let update_state ~request_id db work_manifest_id state = raise (Failure "nyi")
  let update_run_id ~request_id db work_manifest_id run_id = raise (Failure "nyi")

  let update_start_refs ~request_id db work_manifest_id ~start_sha ~start_dest_sha =
    raise (Failure "nyi")

  let query_start_refs ~request_id db work_manifest_id = raise (Failure "nyi")

  let update_result_refs ~request_id db work_manifest_id ~result_sha ~result_dest_sha =
    raise (Failure "nyi")

  let update_changes ~request_id db work_manifest_id dirspaceflows = raise (Failure "nyi")
  let update_denied_dirspaces ~request_id db work_manifest_id denies = raise (Failure "nyi")
  let update_steps ~request_id db work_manifest_id steps = raise (Failure "nyi")
  let result result = raise (Failure "nyi")
  let result2 result = raise (Failure "nyi")
end

module Ui = struct
  let work_manifest_url ~brand:_ config account = raise (Failure "nyi")
end

module Stacks = struct
  include Terrat_vcs_stacks.Make (struct
    module Installation_id = Api.Account.Id
    module Repo_id = Api.Repo.Id
    module Pull_request_id = Api.Pull_request.Id
    module Config = Api.Config

    type db = Db.t

    let vcs = name
    let route_root () = raise (Failure "nyi")

    let store_stacks ~request_id ~installation_id:_ ~repo_id ~pull_request_id stacks db =
      raise (Failure "nyi")

    let query_stacks ~request_id ~installation_id:_ ~repo_id ~pull_request_id db =
      raise (Failure "nyi")

    let query_dirspace_states ~request_id ~installation_id:_ ~repo_id ~pull_request_id db =
      raise (Failure "nyi")

    let enforce_installation_access ~request_id user installation_id db = raise (Failure "nyi")
  end)
end

module Job_context = struct
  let create_or_get_for_pull_request ~request_id db account repo pull_request_id =
    raise (Failure "nyi")

  let create_or_get_for_branch ~request_id db account repo branch = raise (Failure "nyi")
  let query ~request_id db id = raise (Failure "nyi")

  module Job = struct
    let create ~request_id ?continuation_of db type_ context initiator = raise (Failure "nyi")
    let query ~request_id db ~job_id = raise (Failure "nyi")
    let lock ~request_id:_ _db ~job_id:_ = raise (Failure "nyi")
    let query_origin ~request_id db ~job_id () = raise (Failure "nyi")
    let query_all_by_context_id ~request_id db ~context_id () = raise (Failure "nyi")
    let query_pending_by_context_id ~request_id db ~context_id () = raise (Failure "nyi")
    let query_explicit_plan_exists ~request_id db ~context_id () = raise (Failure "nyi")
    let query_with_queued_work_manifests ~request_id db ~context_id () = raise (Failure "nyi")
    let query_by_work_manifest_id ~request_id db ~work_manifest_id () = raise (Failure "nyi")
    let update_state ~request_id db ~job_id state = raise (Failure "nyi")
    let set_force_fail ~request_id:_ _db ~job_id:_ ~force_fail:_ = raise (Failure "nyi")
    let query_force_fail ~request_id:_ _db ~job_id:_ = raise (Failure "nyi")
    let add_work_manifest ~request_id db ~job_id ~work_manifest_id () = raise (Failure "nyi")
    let query_work_manifests ~request_id db ~job_id () = raise (Failure "nyi")
  end

  module Compute_node = struct
    let create ~request_id ~capabilities db = raise (Failure "nyi")
    let query ~request_id ~compute_node_id db = raise (Failure "nyi")
    let lock ~request_id:_ ~compute_node_id:_ _db = raise (Failure "nyi")
    let query_by_work_manifest ~request_id ~work_manifest_id db = raise (Failure "nyi")
    let query_work ~request_id ~compute_node_id db = raise (Failure "nyi")
    let update_state ~request_id ~compute_node_id db state = raise (Failure "nyi")
    let update_capabilities ~request_id ~compute_node_id db capabilities = raise (Failure "nyi")
    let move_work ~request_id ~compute_node_id ~work_manifest db = raise (Failure "nyi")
    let add_work ~request_id ~compute_node_id ~work_manifest db = raise (Failure "nyi")
    let set_work ~request_id ~compute_node_id ~work_manifest db work = raise (Failure "nyi")
  end
end

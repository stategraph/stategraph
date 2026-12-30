let src = Logs.Src.create "vcs_service_github_provider"

module Api = Terrat_vcs_api_github
module By_scope = Terrat_scope.By_scope
module Logs = (val Logs.src_log src : Logs.LOG)
module Scope = Terrat_scope.Scope
module Tmpl = Terrat_vcs_github_comment_templates.Tmpl
module Ui = Terrat_vcs_github_comment_ui.Ui

let not_a_bad_chunk_size = 500
let replace_nul_byte = CCString.replace ~which:`All ~sub:"\x00" ~by:"\\0"

(* How many times a workflow dispatch is tried when the forge answers with a transport fault. *)
let dispatch_tries = 4

let rec replace_nul_byte_json = function
  | `List l -> `List (CCList.map replace_nul_byte_json l)
  | `Assoc assoc ->
      `Assoc (CCList.map (fun (k, v) -> (replace_nul_byte k, replace_nul_byte_json v)) assoc)
  | `String s -> `String (replace_nul_byte s)
  | (`Bool _ | `Intlit _ | `Null | `Float _ | `Int _) as t -> t

module Metrics = struct
  module Psql_query_time = Prmths.Histogram (struct
    let spec = Prmths.Histogram_spec.of_linear ~start:0.0 ~interval:0.1 ~count:15
  end)

  module Time_histogram = Prmths.DefaultHistogram

  let namespace = "terrat"
  let subsystem = "github_evaluator"
  let pgsql_errors_total = Terrat_metrics.errors_total ~m:subsystem ~t:"pgsql"

  let psql_query_time =
    let help = "Time for PostgreSQL query" in
    Psql_query_time.v_label ~help ~label_name:"q" ~namespace ~subsystem "psql_query_time"

  let run_overall_result_count =
    let help = "Count of the results of overall runs" in
    Prmths.Counter.v_label
      ~label_name:"success"
      ~help
      ~namespace
      ~subsystem
      "run_overall_result_count"
end

module Sql = struct
  let select_user_installation_sql = Mql_sql.read [%blob "sql/select_user_installation.sql"]

  let select_user_installation () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* installation_id *)
      Ret.bigint
      /^ select_user_installation_sql
      /% Var.uuid "user_id"
      /% Var.bigint "installation_id")
end

(* Do not change this willy-nilly, values in the database probablye depend on it. *)
let name = "github"

let enforce_installation_access ~request_id user account_id db =
  if
    Terrat_user.has_capability
      (Terrat_user.Capability.Installation_id (CCInt.to_string account_id))
      user
  then Abbs_fc.return_ok ()
  else
    let open Abb.Future.Infix_monad in
    Pgsql_io.Prepared_stmt.fetch
      db
      (Sql.select_user_installation ())
      ~f:CCFun.id
      (Terrat_user.id user)
      (CCInt64.of_int account_id)
    >>= function
    | Ok (_ :: _) -> Abbs_fc.return_ok ()
    | Ok [] -> Abbs_fc.return_err `Forbidden
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : ENFORCE_INSTALLATION_ACCESS : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Forbidden

module Unlock_id = struct
  type t =
    | Pull_request of int
    | Drift

  let of_pull_request id = Pull_request id
  let drift () = Drift

  let to_string = function
    | Pull_request id -> CCInt.to_string id
    | Drift -> "drift"

  let pull_request = function
    | Pull_request id -> Some id
    | Drift -> None
end

module Db = struct
  module Sql = struct
    let policy =
      let module P = struct
        type t = Terrat_base_repo_config_v1.Access_control.Match_list.t [@@deriving yojson]
      end in
      CCFun.(P.of_yojson %> CCResult.to_opt)

    (* The job holds the run parameters as one JSON object of parameter name to value, under
       [params->'run_params'].  A run that sets no parameter has no object, thus its row is the
       same as a row of a run that sets none.  A malformed object fails the query, as a malformed
       [tag_query] does. *)
    let params_of_json = CCFun.(Terrat_job_context.Job.Type_.Params.of_yojson %> CCResult.to_opt)

    let lock_policy =
      let open Terrat_base_repo_config_v1.Workflows.Entry.Lock_policy in
      function
      | Apply -> "apply"
      | Merge -> "merge"
      | None -> "none"
      | Strict -> "strict"

    let branch_target =
      let open Terrat_base_repo_config_v1.Dirs.Dir.Branch_target in
      function
      | All -> "all"
      | Dest_branch -> "dest_branch"

    let select_work_manifests_batch_query =
      Mql_sql.read [%blob "sql/select_work_manifests_batch.sql"]

    let select_work_manifests_batch () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* base_sha *)
        Ret.text
        //
        (* completed_at *)
        Ret.(option text)
        //
        (* created_at *)
        Ret.text
        //
        (* pull_number *)
        Ret.(option bigint)
        //
        (* repository *)
        Ret.bigint
        //
        (* run_id *)
        Ret.(option text)
        //
        (* run_type *)
        Ret.(u text Terrat_work_manifest3.Step.of_string)
        //
        (* sha *)
        Ret.text
        //
        (* state *)
        Ret.(u text Terrat_work_manifest3.State.of_string)
        //
        (* tag_query *)
        Ret.(u text CCFun.(Terrat_tag_query.of_string %> CCResult.to_opt))
        //
        (* username *)
        Ret.(option text)
        //
        (* run_kind *)
        Ret.text
        //
        (* installation_id *)
        Ret.bigint
        //
        (* repo_owner *)
        Ret.text
        //
        (* repo_name *)
        Ret.text
        //
        (* environment *)
        Ret.(option text)
        //
        (* runs_on *)
        Ret.(option json)
        //
        (* branch *)
        Ret.(option text)
        //
        (* params *)
        Ret.(option (u json params_of_json))
        /^ select_work_manifests_batch_query
        /% Var.(str_array (uuid "ids")))

    let select_work_manifest_dirspaceflows_batch_sql =
      Mql_sql.read [%blob "sql/select_work_manifest_dirspaceflows_batch.sql"]

    let select_work_manifest_dirspaceflows_batch =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* work_manifest *)
        Ret.uuid
        //
        (* path *)
        Ret.text
        //
        (* workflow_idx *)
        Ret.(option smallint)
        //
        (* workspace *)
        Ret.text
        /^ select_work_manifest_dirspaceflows_batch_sql
        /% Var.(str_array (uuid "ids")))

    let select_work_manifest_access_control_denied_dirspaces_batch_sql =
      Mql_sql.read [%blob "sql/select_work_manifest_access_control_denied_dirspaces_batch.sql"]

    let select_work_manifest_access_control_denied_dirspaces_batch =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* work_manifest *)
        Ret.uuid
        //
        (* path *)
        Ret.text
        //
        (* workspace *)
        Ret.text
        //
        (* policy *)
        Ret.(option (u json policy))
        /^ select_work_manifest_access_control_denied_dirspaces_batch_sql
        /% Var.(str_array (uuid "ids")))

    let select_work_manifest_pull_requests_batch_query =
      Mql_sql.read [%blob "sql/select_work_manifest_pull_requests_batch.sql"]

    let select_work_manifest_pull_requests_batch () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* base_branch_name *)
        Ret.text
        //
        (* base_ref *)
        Ret.text
        //
        (* branch_name *)
        Ret.text
        //
        (* branch_ref *)
        Ret.text
        //
        (* pull_number *)
        Ret.bigint
        //
        (* state *)
        Ret.text
        //
        (* merged_sha *)
        Ret.(option text)
        //
        (* merged_at *)
        Ret.(option text)
        //
        (* title *)
        Ret.(option text)
        //
        (* username *)
        Ret.(option text)
        /^ select_work_manifest_pull_requests_batch_query
        /% Var.(str_array (uuid "ids")))

    let select_drift_work_manifests_batch_query =
      Mql_sql.read [%blob "sql/select_drift_work_manifests_batch.sql"]

    let select_drift_work_manifests_batch () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* work_manifest *)
        Ret.uuid
        //
        (* branch *)
        Ret.text
        //
        (* reconcile *)
        Ret.boolean
        /^ select_drift_work_manifests_batch_query
        /% Var.(str_array (uuid "ids")))

    let insert_github_installation_repository_sql =
      Mql_sql.read [%blob "sql/insert_installation_repository.sql"]

    let insert_github_installation_repository =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_github_installation_repository_sql
        /% Var.bigint "id"
        /% Var.bigint "installation_id"
        /% Var.text "owner"
        /% Var.text "name")

    let select_repository_for_update_sql =
      Mql_sql.read [%blob "sql/select_repository_for_update.sql"]

    let select_repository_for_update =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.bigint
        /^ select_repository_for_update_sql
        /% Var.bigint "id")

    let insert_pull_request_sql = Mql_sql.read [%blob "sql/insert_pull_request.sql"]

    let insert_pull_request =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_pull_request_sql
        /% Var.text "base_branch"
        /% Var.text "base_sha"
        /% Var.text "branch"
        /% Var.bigint "pull_number"
        /% Var.bigint "repository"
        /% Var.text "sha"
        /% Var.(option (text "merged_sha"))
        /% Var.(option (timestamptz "merged_at"))
        /% Var.text "state"
        /% Var.(option (text "title"))
        /% Var.(option (text "username")))

    let insert_index_query = Mql_sql.read [%blob "sql/insert_code_index.sql"]

    let insert_index () =
      Pgsql_io.Typed_sql.(sql /^ insert_index_query /% Var.uuid "work_manifest" /% Var.json "index")

    let insert_github_work_manifest_result_sql =
      Mql_sql.read [%blob "sql/insert_work_manifest_result.sql"]

    let insert_github_work_manifest_result =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_github_work_manifest_result_sql
        /% Var.(str_array (uuid "work_manifest"))
        /% Var.(str_array (text "path"))
        /% Var.(str_array (text "workspace"))
        /% Var.(array (boolean "success")))

    let insert_repo_config_sql = Mql_sql.read [%blob "sql/insert_repo_config.sql"]

    let insert_repo_config =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_repo_config_sql
        /% Var.bigint "installation_id"
        /% Var.text "sha"
        /% Var.json "data")

    let insert_repo_config_history_sql = Mql_sql.read [%blob "sql/insert_repo_config_history.sql"]

    let insert_repo_config_history =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_repo_config_history_sql
        /% Var.text "branch"
        /% Var.text "sha"
        /% Var.json "data"
        /% Var.bigint "repository_id"
        /% Var.bigint "installation_id")

    let try_repo_config_history_lock_sql =
      Mql_sql.read [%blob "sql/try_repo_config_history_lock.sql"]

    let try_repo_config_history_lock =
      Pgsql_io.Typed_sql.(sql // Ret.boolean /^ try_repo_config_history_lock_sql /% Var.text "key")

    let insert_repo_tree_sql = Mql_sql.read [%blob "sql/insert_repo_tree.sql"]

    let insert_repo_tree =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_repo_tree_sql
        /% Var.(array (bigint "installation_ids"))
        /% Var.(str_array (text "shas"))
        /% Var.(str_array (text "paths"))
        /% Var.(array (option (boolean "changed")))
        /% Var.(str_array (option (text "id"))))

    let insert_repo_tree_build_sql = Mql_sql.read [%blob "sql/insert_repo_tree_build.sql"]

    let insert_repo_tree_build =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_repo_tree_build_sql
        /% Var.bigint "installation_id"
        /% Var.text "sha"
        /% Var.boolean "built_by_script")

    let upsert_flow_state_query = Mql_sql.read [%blob "sql/update_flow_state.sql"]

    let upsert_flow_state () =
      Pgsql_io.Typed_sql.(sql /^ upsert_flow_state_query /% Var.uuid "id" /% Var.text "data")

    let insert_dirspace_sql = Mql_sql.read [%blob "sql/insert_dirspaces.sql"]

    let insert_dirspace =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_dirspace_sql
        /% Var.(str_array (text "base_sha"))
        /% Var.(str_array (text "path"))
        /% Var.(array (bigint "repository"))
        /% Var.(str_array (text "sha"))
        /% Var.(str_array (text "workspace"))
        /% Var.(str_array (ud (text "lock_policy") lock_policy))
        /% Var.(str_array (ud (text "branch_target") branch_target)))

    let insert_workflow_step_output =
      let query = Mql_sql.read [%blob "sql/insert_workflow_step_output.sql"] in
      Pgsql_io.Typed_sql.(
        sql
        /^ query
        /% Var.(array (smallint "idx"))
        /% Var.(array (boolean "ignore_errors"))
        /% Var.(str_array (json "payload"))
        /% Var.(str_array (json "scope"))
        /% Var.(str_array (text "step"))
        /% Var.(array (boolean "success"))
        /% Var.(str_array (uuid "work_manifest")))

    let upsert_drift_schedule_sql = Mql_sql.read [%blob "sql/upsert_drift_schedule.sql"]

    let upsert_drift_schedule =
      Pgsql_io.Typed_sql.(
        sql
        /^ upsert_drift_schedule_sql
        /% Var.bigint "repo"
        /% Var.(ud (text "schedule") Terrat_base_repo_config_v1.Drift.Schedule.Sched.to_string)
        /% Var.boolean "reconcile"
        /% Var.boolean "restart_on_change"
        /% Var.(option (ud (text "tag_query") Terrat_tag_query.to_string))
        /% Var.text "name"
        /% Var.(option (timetz "window_start"))
        /% Var.(option (timetz "window_end"))
        /% Var.text "branch")

    let delete_drift_schedules_sql = Mql_sql.read [%blob "sql/delete_drift_schedules.sql"]

    let delete_drift_schedules =
      Pgsql_io.Typed_sql.(
        sql
        /^ delete_drift_schedules_sql
        /% Var.bigint "repo_id"
        /% Var.(str_array (text "names"))
        /% Var.text "branch")

    let migrate_default_branch_drift_schedule_sql =
      Mql_sql.read [%blob "sql/migrate_default_branch_drift_schedule.sql"]

    let migrate_default_branch_drift_schedule =
      Pgsql_io.Typed_sql.(
        sql
        /^ migrate_default_branch_drift_schedule_sql
        /% Var.bigint "repo"
        /% Var.text "name"
        /% Var.text "branch")

    let select_installation_account_status_query =
      Mql_sql.read [%blob "sql/select_account_status.sql"]

    let select_installation_account_status () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* account_status *)
        Ret.text
        //
        (* trial_end_days *)
        Ret.(option integer)
        /^ select_installation_account_status_query
        /% Var.bigint "installation_id")

    let select_index_query = Mql_sql.read [%blob "sql/select_index.sql"]

    let select_index =
      let index = CCFun.(Terrat_code_idx.of_yojson %> CCResult.to_opt) in
      Pgsql_io.Typed_sql.(
        sql
        //
        (* Index *)
        Ret.(u json index)
        /^ select_index_query
        /% Var.bigint "installation_id"
        /% Var.text "sha")

    let select_repo_config_sql = Mql_sql.read [%blob "sql/select_repo_config.sql"]

    let select_repo_config =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* repo_config *)
        Ret.json
        /^ select_repo_config_sql
        /% Var.bigint "installation_id"
        /% Var.text "sha")

    let select_recent_derived_repo_config_sql =
      Mql_sql.read [%blob "sql/select_recent_derived_repo_config.sql"]

    let select_recent_derived_repo_config =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* repo_config *)
        Ret.json
        /^ select_recent_derived_repo_config_sql
        /% Var.bigint "installation_id"
        /% Var.bigint "repository_id"
        /% Var.text "branch"
        /% Var.(str_array (text "shas"))
        /% Var.integer "stale_min")

    let select_repo_tree_sql = Mql_sql.read [%blob "sql/select_repo_tree.sql"]

    let select_repo_tree =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* path *)
        Ret.text
        //
        (* changed *)
        Ret.(option boolean)
        /^ select_repo_tree_sql
        /% Var.bigint "installation_id"
        /% Var.text "sha"
        /% Var.(option (text "base_sha")))

    let promote_repo_tree_sql = Mql_sql.read [%blob "sql/promote_repo_tree.sql"]

    let promote_repo_tree =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* sha *)
        Ret.text
        /^ promote_repo_tree_sql
        /% Var.bigint "installation_id"
        /% Var.text "sha"
        /% Var.(option (text "base_sha")))

    let select_repo_tree_build_sql = Mql_sql.read [%blob "sql/select_repo_tree_build.sql"]

    let select_repo_tree_build =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* sha *)
        Ret.text
        /^ select_repo_tree_build_sql
        /% Var.bigint "installation_id"
        /% Var.text "sha"
        /% Var.boolean "script_only")

    let select_repo_tree_changes_sql = Mql_sql.read [%blob "sql/select_repo_tree_changes.sql"]

    let select_repo_tree_changes =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* path *)
        Ret.text
        /^ select_repo_tree_changes_sql
        /% Var.bigint "installation_id"
        /% Var.text "base_sha"
        /% Var.text "sha")

    let select_dirspace_runs_for_context_sql =
      Mql_sql.read [%blob "sql/select_dirspace_runs_for_context.sql"]

    let select_dirspace_runs_for_context =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* dir *)
        Ret.text
        //
        (* workspace *)
        Ret.text
        //
        (* sha of the most recent successful plan *)
        Ret.(option text)
        //
        (* time of the most recent successful plan *)
        Ret.(option text)
        //
        (* whether that plan found changes *)
        Ret.(option boolean)
        //
        (* heads at the start and at the result of that plan: start_sha, result_sha,
           start_dest_sha, result_dest_sha *)
        Ret.(option text)
        // Ret.(option text)
        // Ret.(option text)
        // Ret.(option text)
        //
        (* sha of the most recent successful apply *)
        Ret.(option text)
        //
        (* time of the most recent successful apply *)
        Ret.(option text)
        //
        (* heads at the start and at the result of that apply, as for the plan *)
        Ret.(option text)
        // Ret.(option text)
        // Ret.(option text)
        // Ret.(option text)
        //
        (* whether the most recent plan failed *)
        Ret.boolean
        //
        (* whether the most recent apply failed *)
        Ret.boolean
        //
        (* the commit the plan of this pull request that is running now started on *)
        Ret.(option text)
        //
        (* the time of that plan's work manifest *)
        Ret.(option text)
        //
        (* the newest plan *)
        Ret.(option uuid)
        //
        (* the newest apply *)
        Ret.(option uuid)
        /^ select_dirspace_runs_for_context_sql
        /% Var.uuid "context_id"
        /% Var.(str_array (text "dirs"))
        /% Var.(str_array (text "workspaces")))

    let upsert_pull_request_dirspace_summaries_sql =
      Mql_sql.read [%blob "sql/upsert_pull_request_dirspace_summaries.sql"]

    let upsert_pull_request_dirspace_summaries =
      Pgsql_io.Typed_sql.(
        sql
        /^ upsert_pull_request_dirspace_summaries_sql
        /% Var.uuid "context_id"
        /% Var.text "sha"
        /% Var.(str_array (text "dirs"))
        /% Var.(str_array (text "workspaces"))
        /% Var.(str_array (text "states"))
        /% Var.(option (uuid "work_manifest")))

    let select_next_work_manifest_sql = Mql_sql.read [%blob "sql/select_next_work_manifest.sql"]
    let claim_work_manifest_job_sql = Mql_sql.read [%blob "sql/claim_work_manifest_job.sql"]

    let select_next_work_manifest =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* compute_node *)
        Ret.(option uuid)
        //
        (* job_id *)
        Ret.(option uuid)
        /^ select_next_work_manifest_sql
        /% Var.boolean "new_age"
        /% Var.(option (uuid "work_manifest_id"))
        /% Var.boolean "stategraph_parallel_applies"
        /% Var.(str_array (uuid "excluded_jobs")))

    (* Hold the row of the job of a candidate without waiting.  An empty answer
       means the job row is held by another transaction: the caller excludes
       the job from its drain.  A work manifest with no job row never reaches
       this statement. *)
    let claim_work_manifest_job =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        /^ claim_work_manifest_job_sql
        /% Var.uuid "job_id")

    let update_job_restart_of_sql = Mql_sql.read [%blob "sql/update_job_restart_of.sql"]

    let update_job_restart_of =
      Pgsql_io.Typed_sql.(
        sql /^ update_job_restart_of_sql /% Var.uuid "id" /% Var.uuid "restart_of")

    let update_job_inherit_restart_of_sql =
      Mql_sql.read [%blob "sql/update_job_inherit_restart_of.sql"]

    let update_job_inherit_restart_of =
      Pgsql_io.Typed_sql.(
        sql /^ update_job_inherit_restart_of_sql /% Var.uuid "id" /% Var.uuid "from_job_id")

    let select_job_restart_sql = Mql_sql.read [%blob "sql/select_job_restart.sql"]

    let select_job_restart =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        /^ select_job_restart_sql
        /% Var.uuid "id")

    let select_job_restart_depth_sql = Mql_sql.read [%blob "sql/select_job_restart_depth.sql"]

    let select_job_restart_depth =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* depth *)
        Ret.integer
        /^ select_job_restart_depth_sql
        /% Var.uuid "id")

    let select_plan_superseded_sql = Mql_sql.read [%blob "sql/select_plan_superseded.sql"]

    let select_plan_superseded =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* covered *)
        Ret.integer
        /^ select_plan_superseded_sql
        /% Var.uuid "job_id"
        /% Var.uuid "work_manifest_id")

    let select_work_manifest_can_run_sql = Mql_sql.read [%blob "sql/select_next_work_manifest.sql"]
    let lock_work_manifest_job_sql = Mql_sql.read [%blob "sql/lock_work_manifest_job.sql"]
    let lock_work_manifest_sql = Mql_sql.read [%blob "sql/lock_work_manifest.sql"]

    let lock_work_manifest_job =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        /^ lock_work_manifest_job_sql
        /% Var.uuid "work_manifest_id")

    (* Reserve the work manifest for the caller.  [skip locked] answers nothing
       for a row another transaction already holds, which the caller reads as
       'busy'. *)
    let lock_work_manifest =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        /^ lock_work_manifest_sql
        /% Var.uuid "work_manifest_id")

    (* The same query, asked about one work manifest.

       Keep it a binding of its own, and do not "simplify" it away.  A
       [Typed_sql] value carries the row of errors that its uses give it, so two
       call sites of one binding must agree on that row.  The dispatcher's call
       handles [Pgsql_pool.err] and this one does not, so sharing the binding
       fails to compile at the dispatcher's call, which is code this RFD did not
       touch. *)
    let select_work_manifest_can_run =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* compute_node *)
        Ret.(option uuid)
        //
        (* job_id *)
        Ret.(option uuid)
        /^ select_work_manifest_can_run_sql
        /% Var.boolean "new_age"
        /% Var.(option (uuid "work_manifest_id"))
        /% Var.boolean "stategraph_parallel_applies"
        /% Var.(str_array (uuid "excluded_jobs")))

    let select_flow_state_query = Mql_sql.read [%blob "sql/select_flow_data.sql"]

    let select_flow_state () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* data *)
        Ret.text
        /^ select_flow_state_query
        /% Var.uuid "id")

    let delete_flow_state_query = Mql_sql.read [%blob "sql/delete_flow_state.sql"]
    let delete_flow_state () = Pgsql_io.Typed_sql.(sql /^ delete_flow_state_query /% Var.uuid "id")
    let delete_pruned_dirspaces_sql = Mql_sql.read [%blob "sql/delete_pruned_dirspaces.sql"]

    let delete_pruned_dirspaces () =
      Pgsql_io.Typed_sql.(
        sql /^ delete_pruned_dirspaces_sql /% Var.bigint "repo_id" /% Var.bigint "pull_number")

    let insert_pruned_dirspaces_sql = Mql_sql.read [%blob "sql/insert_pruned_dirspaces.sql"]

    let insert_pruned_dirspaces () =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_pruned_dirspaces_sql
        /% Var.(str_array (text "path"))
        /% Var.(str_array (text "workspace"))
        /% Var.bigint "repo_id"
        /% Var.bigint "pull_number")

    let select_pull_request_core_ids_sql =
      Mql_sql.read [%blob "sql/select_pull_request_core_ids.sql"]

    let select_pull_request_core_ids () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* repo *)
        Ret.uuid
        //
        (* pull_request *)
        Ret.uuid
        /^ select_pull_request_core_ids_sql
        /% Var.bigint "repo_id"
        /% Var.bigint "pull_number")

    let select_out_of_diff_applies_sql = Mql_sql.read [%blob "sql/select_out_of_diff_applies.sql"]

    let select_out_of_diff_applies =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* path *)
        Ret.text
        //
        (* workspace *)
        Ret.text
        /^ select_out_of_diff_applies_sql
        /% Var.bigint "repository"
        /% Var.bigint "pull_number")

    let select_dirspace_applies_for_pull_request_sql =
      Mql_sql.read [%blob "sql/select_dirspace_applies_for_pull_request.sql"]

    let select_dirspace_applies_for_pull_request =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* path *)
        Ret.text
        //
        (* workspace *)
        Ret.text
        /^ select_dirspace_applies_for_pull_request_sql
        /% Var.bigint "repo_id"
        /% Var.bigint "pull_number")

    let select_dirspace_applies_for_context_sql =
      Mql_sql.read [%blob "sql/select_dirspace_applies_for_context.sql"]

    let select_dirspace_applies_for_context =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* path *)
        Ret.text
        //
        (* workspace *)
        Ret.text
        /^ select_dirspace_applies_for_context_sql
        /% Var.(ud (uuid "context_id") (fun c -> c.Terrat_job_context.Context.id)))

    let select_dirspaces_without_valid_plans_sql =
      Mql_sql.read [%blob "sql/select_dirspaces_without_valid_plans.sql"]

    let select_dirspaces_without_valid_plans =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* dir *)
        Ret.text
        //
        (* workspace *)
        Ret.text
        //
        (* reason *)
        Ret.text
        //
        (* pull number that invalidated the plan *)
        Ret.(option bigint)
        /^ select_dirspaces_without_valid_plans_sql
        /% Var.bigint "repository"
        /% Var.bigint "pull_number"
        /% Var.(str_array (text "dirs"))
        /% Var.(str_array (text "workspaces"))
        /% Var.(ud (text "base_ref") Api.Ref.to_string)
        /% Var.(ud (text "branch_ref") Api.Ref.to_string)
        /% Var.(str_array (text "parallel_dirs"))
        /% Var.(str_array (text "parallel_workspaces")))

    let update_abort_duplicate_work_manifests_query =
      Mql_sql.read [%blob "sql/abort_duplicate_work_manifests.sql"]

    let update_abort_duplicate_work_manifests () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* work manifest id *)
        Ret.uuid
        /^ update_abort_duplicate_work_manifests_query
        /% Var.bigint "repository"
        /% Var.bigint "pull_number"
        /% Var.(ud (text "run_type") Terrat_work_manifest3.Step.to_string)
        /% Var.(str_array (text "dirs"))
        /% Var.(str_array (text "workspaces")))

    let update_abort_duplicate_work_manifests_for_context_query =
      Mql_sql.read [%blob "sql/abort_duplicate_work_manifests_for_context.sql"]

    let update_abort_duplicate_work_manifests_for_context () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* work manifest id *)
        Ret.uuid
        /^ update_abort_duplicate_work_manifests_for_context_query
        /% Var.(ud (uuid "context_id") (fun c -> c.Terrat_job_context.Context.id))
        /% Var.(ud (text "run_type") Terrat_work_manifest3.Step.to_string)
        /% Var.(str_array (text "dirs"))
        /% Var.(str_array (text "workspaces"))
        /% Var.uuid "job_id"
        /% Var.(str_array (text "changed_dirs"))
        /% Var.(str_array (text "changed_workspaces"))
        /% Var.integer "start_timeout")

    let select_conflicting_work_manifests_in_repo_query =
      Mql_sql.read [%blob "sql/select_conflicting_work_manifests_in_repo2.sql"]

    let select_conflicting_work_manifests_in_repo () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* maybe_stale *)
        Ret.boolean
        /^ select_conflicting_work_manifests_in_repo_query
        /% Var.bigint "repository"
        /% Var.bigint "pull_number"
        /% Var.(ud (text "run_type") Terrat_work_manifest3.Step.to_string)
        /% Var.(str_array (text "dirs"))
        /% Var.(str_array (text "workspaces")))

    let select_conflicting_work_manifests_in_repo_for_context_query =
      Mql_sql.read [%blob "sql/select_conflicting_work_manifests_in_repo_for_context.sql"]

    let select_conflicting_work_manifests_in_repo_for_context () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* maybe_stale *)
        Ret.boolean
        /^ select_conflicting_work_manifests_in_repo_for_context_query
        /% Var.(ud (uuid "context_id") (fun c -> c.Terrat_job_context.Context.id))
        /% Var.(ud (text "run_type") Terrat_work_manifest3.Step.to_string)
        /% Var.(str_array (text "dirs"))
        /% Var.(str_array (text "workspaces"))
        /% Var.(str_array (text "parallel_dirs"))
        /% Var.(str_array (text "parallel_workspaces"))
        /% Var.uuid "job_id"
        /% Var.integer "start_timeout")

    let select_blocking_work_manifests_in_repo_for_context_query =
      Mql_sql.read [%blob "sql/select_blocking_work_manifests_in_repo_for_context.sql"]

    let select_blocking_work_manifests_in_repo_for_context () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        /^ select_blocking_work_manifests_in_repo_for_context_query
        /% Var.(ud (uuid "context_id") (fun c -> c.Terrat_job_context.Context.id))
        /% Var.(str_array (text "dirs"))
        /% Var.(str_array (text "workspaces"))
        /% Var.(str_array (text "parallel_dirs"))
        /% Var.(str_array (text "parallel_workspaces"))
        /% Var.uuid "job_id")

    let select_dirspaces_owned_by_other_pull_requests_query =
      Mql_sql.read [%blob "sql/select_dirspaces_owned_by_other_pull_requests.sql"]

    let select_dirspaces_owned_by_other_pull_requests () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* dir *)
        Ret.text
        //
        (* workspace *)
        Ret.text
        //
        (* base_branch *)
        Ret.text
        //
        (* branch *)
        Ret.text
        //
        (* base_hash *)
        Ret.text
        //
        (* hash *)
        Ret.text
        //
        (* merged_hash *)
        Ret.(option text)
        //
        (* merged_at *)
        Ret.(option text)
        //
        (* pull_number *)
        Ret.bigint
        //
        (* state *)
        Ret.text
        //
        (* title *)
        Ret.(option text)
        //
        (* username *)
        Ret.(option text)
        /^ select_dirspaces_owned_by_other_pull_requests_query
        /% Var.bigint "repository"
        /% Var.bigint "pull_number"
        /% Var.(str_array (text "dirs"))
        /% Var.(str_array (text "workspaces"))
        /% Var.(str_array (text "parallel_dirs"))
        /% Var.(str_array (text "parallel_workspaces")))

    let select_pull_request_core_id_sql = Mql_sql.read [%blob "sql/select_pull_request_core_id.sql"]

    let select_pull_request_core_id () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* core_id *)
        Ret.uuid
        /^ select_pull_request_core_id_sql
        /% Var.bigint "repository"
        /% Var.bigint "pull_number")

    let select_releasable_stategraph_hold_sql =
      Mql_sql.read [%blob "sql/select_releasable_stategraph_hold.sql"]

    let select_releasable_stategraph_hold () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* core_id *)
        Ret.uuid
        /^ select_releasable_stategraph_hold_sql
        /% Var.uuid "work_manifest")

    let select_parallel_apply_transactions_sql =
      Mql_sql.read [%blob "sql/select_parallel_apply_transactions.sql"]

    let select_parallel_apply_transactions () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* dir *)
        Ret.text
        //
        (* workspace *)
        Ret.text
        //
        (* installation *)
        Ret.uuid
        //
        (* our plan *)
        Ret.text
        //
        (* other pull_number *)
        Ret.(option bigint)
        //
        (* other work_manifest *)
        Ret.(option uuid)
        //
        (* other plan *)
        Ret.(option text)
        //
        (* other applied *)
        Ret.(option boolean)
        /^ select_parallel_apply_transactions_sql
        /% Var.bigint "repository"
        /% Var.bigint "pull_number"
        /% Var.(str_array (text "dirs"))
        /% Var.(str_array (text "workspaces")))

    let select_missing_drift_scheduled_runs_query =
      Mql_sql.read [%blob "sql/select_missing_drift_scheduled_runs.sql"]

    let select_missing_drift_scheduled_runs () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* drift name *)
        Ret.text
        //
        (* installation_id *)
        Ret.bigint
        //
        (* repository *)
        Ret.bigint
        //
        (* owner *)
        Ret.text
        //
        (* name *)
        Ret.text
        //
        (* reconcile *)
        Ret.boolean
        //
        (* restart_on_change *)
        Ret.boolean
        //
        (* tag_query *)
        Ret.(option (u text CCFun.(Terrat_tag_query.of_string %> CCResult.to_opt)))
        //
        (* window_start *)
        Ret.(option text)
        //
        (* window_end *)
        Ret.(option text)
        //
        (* branch *)
        Ret.(option text)
        /^ select_missing_drift_scheduled_runs_query)

    let cleanup_repo_configs_sql = Mql_sql.read [%blob "sql/cleanup_repo_configs.sql"]
    let cleanup_repo_configs = Pgsql_io.Typed_sql.(sql /^ cleanup_repo_configs_sql)
    let delete_stale_flow_states_query = Mql_sql.read [%blob "sql/delete_stale_flow_states.sql"]
    let delete_stale_flow_states () = Pgsql_io.Typed_sql.(sql /^ delete_stale_flow_states_query)
    let delete_old_plans_sql = Mql_sql.read [%blob "sql/delete_old_terraform_plans.sql"]

    let delete_old_plans =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* count *)
        Ret.integer
        /^ delete_old_plans_sql)

    let abort_stale_work_manifests_sql = Mql_sql.read [%blob "sql/abort_stale_work_manifests.sql"]

    let abort_stale_work_manifests =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        /^ abort_stale_work_manifests_sql)

    let insert_pull_request_unlock_query = Mql_sql.read [%blob "sql/insert_pull_request_unlock.sql"]

    let insert_pull_request_unlock () =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_pull_request_unlock_query
        /% Var.bigint "repository"
        /% Var.bigint "pull_number")

    let insert_drift_unlock_query = Mql_sql.read [%blob "sql/insert_drift_unlock.sql"]

    let insert_drift_unlock () =
      Pgsql_io.Typed_sql.(sql /^ insert_drift_unlock_query /% Var.bigint "repository")

    let select_recent_plan_sql = Mql_sql.read [%blob "sql/select_recent_plan.sql"]

    let select_recent_plan =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* data *)
        Ret.text
        /^ select_recent_plan_sql
        /% Var.uuid "id"
        /% Var.text "dir"
        /% Var.text "workspace")

    let delete_plan_query = Mql_sql.read [%blob "sql/delete_terraform_plan.sql"]

    let delete_plan () =
      Pgsql_io.Typed_sql.(
        sql /^ delete_plan_query /% Var.uuid "id" /% Var.text "dir" /% Var.text "workspace")

    let upsert_plan_sql = Mql_sql.read [%blob "sql/upsert_terraform_plan.sql"]

    let upsert_plan =
      Pgsql_io.Typed_sql.(
        sql
        /^ upsert_plan_sql
        /% Var.uuid "work_manifest"
        /% Var.text "path"
        /% Var.text "workspace"
        /% Var.(ud (text "data") Base64.encode_string)
        /% Var.boolean "has_changes")

    let insert_gate_sql = Mql_sql.read [%blob "sql/insert_gate.sql"]

    let insert_gate =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_gate_sql
        /% Var.(option (text "name"))
        /% Var.(option (text "token"))
        /% Var.json "gate"
        /% Var.bigint "repository"
        /% Var.bigint "pull_number"
        /% Var.text "sha"
        /% Var.text "dir"
        /% Var.text "workspace")

    let upsert_branch_hash_sql = Mql_sql.read [%blob "sql/upsert_branch_hash.sql"]

    let upsert_branch_hash =
      Pgsql_io.Typed_sql.(
        sql
        /^ upsert_branch_hash_sql
        /% Var.(ud (bigint "repo_id") CCFun.(Api.Repo.id %> CCInt64.of_int))
        /% Var.(ud (text "branch") Api.Ref.to_string)
        /% Var.(ud (text "hash") Api.Ref.to_string))

    let select_repo_by_id_sql = Mql_sql.read [%blob "sql/select_repo_by_id.sql"]

    let select_repo_by_id () =
      Pgsql_io.Typed_sql.(
        sql
        // Ret.bigint
        // Ret.text
        // Ret.text
        /^ select_repo_by_id_sql
        /% Var.bigint "repo_id"
        /% Var.bigint "installation_id")

    let delete_repo_sql = Mql_sql.read [%blob "sql/delete_repo.sql"]

    let delete_repo () =
      Pgsql_io.Typed_sql.(
        sql
        /^ delete_repo_sql
        /% Var.(ud (bigint "repo_id") CCInt64.of_int)
        /% Var.(ud (bigint "installation_id") CCInt64.of_int))
  end

  type t = Pgsql_io.t

  let load_work_manifests ~request_id db ids =
    let module Wm = Terrat_work_manifest3 in
    let module Dsf = Terrat_change.Dirspaceflow in
    let module Ds = Terrat_change.Dirspace in
    let ids = CCList.sort_uniq ~cmp:Uuidm.compare ids in
    match ids with
    | [] -> Abbs_fc.return_ok []
    | _ -> (
        let group_rows_by_id rows =
          let tbl = Hashtbl.create (CCList.length rows) in
          CCList.iter
            (fun (id, v) ->
              let prev = CCOption.get_or ~default:[] (Hashtbl.find_opt tbl id) in
              Hashtbl.replace tbl id (v :: prev))
            rows;
          tbl
        in
        let index_rows_by_id rows =
          let tbl = Hashtbl.create (CCList.length rows) in
          CCList.iter (fun (id, v) -> Hashtbl.replace tbl id v) rows;
          tbl
        in
        let fetch_dirspaceflows () =
          Metrics.Psql_query_time.time
            (Metrics.psql_query_time "select_work_manifest_dirspaceflows_batch")
            (fun () ->
              Pgsql_io.Prepared_stmt.fetch
                db
                Sql.select_work_manifest_dirspaceflows_batch
                ~f:(fun wm_id dir idx workspace ->
                  (wm_id, { Dsf.dirspace = { Ds.dir; workspace }; workflow = idx; variables = None }))
                ids)
        in
        let fetch_denied_dirspaces () =
          Metrics.Psql_query_time.time
            (Metrics.psql_query_time "select_work_manifest_access_control_denied_dirspaces_batch")
            (fun () ->
              Pgsql_io.Prepared_stmt.fetch
                db
                Sql.select_work_manifest_access_control_denied_dirspaces_batch
                ~f:(fun wm_id dir workspace policy ->
                  (wm_id, { Wm.Deny.dirspace = { Terrat_change.Dirspace.dir; workspace }; policy }))
                ids)
        in
        let fetch_manifests dsf_tbl denied_tbl =
          Metrics.Psql_query_time.time
            (Metrics.psql_query_time "select_work_manifests_batch")
            (fun () ->
              Pgsql_io.Prepared_stmt.fetch
                db
                (Sql.select_work_manifests_batch ())
                ~f:(fun
                    id
                    base_ref
                    completed_at
                    created_at
                    pull_request_id
                    repo_id
                    run_id
                    run_type
                    branch_ref
                    state
                    tag_query
                    user
                    _run_kind
                    installation_id
                    owner
                    name
                    environment
                    runs_on
                    branch
                    params
                  ->
                  let changes =
                    CCOption.get_or ~default:[] (Hashtbl.find_opt dsf_tbl id) |> CCList.rev
                  in
                  let denied_dirspaces =
                    CCOption.get_or ~default:[] (Hashtbl.find_opt denied_tbl id) |> CCList.rev
                  in
                  {
                    Wm.account = Api.Account.make (CCInt64.to_int installation_id);
                    base_ref;
                    branch;
                    branch_ref;
                    changes;
                    completed_at;
                    created_at;
                    denied_dirspaces;
                    environment;
                    id;
                    initiator =
                      (match user with
                      | Some user -> Wm.Initiator.User user
                      | None -> Wm.Initiator.System);
                    params = CCOption.get_or ~default:Sln_map.String.empty params;
                    run_id;
                    runs_on;
                    steps = [ run_type ];
                    state;
                    tag_query;
                    target =
                      ( CCOption.map CCInt64.to_int pull_request_id,
                        Api.Repo.make ~id:(CCInt64.to_int repo_id) ~owner ~name () );
                  })
                ids)
        in
        let fetch_pull_request_details pr_ids =
          match pr_ids with
          | [] -> Abbs_fc.return_ok (Hashtbl.create 0)
          | _ ->
              let open Abbs_fc.Infix_result_monad in
              Metrics.Psql_query_time.time
                (Metrics.psql_query_time "select_work_manifest_pull_requests_batch")
                (fun () ->
                  Pgsql_io.Prepared_stmt.fetch
                    db
                    (Sql.select_work_manifest_pull_requests_batch ())
                    ~f:(fun
                        id
                        base_branch_name
                        base_ref
                        branch_name
                        branch_ref
                        pull_number
                        state
                        merged_sha
                        merged_at
                        title
                        user
                      ->
                      ( id,
                        ( base_branch_name,
                          base_ref,
                          branch_name,
                          branch_ref,
                          pull_number,
                          state,
                          merged_sha,
                          merged_at,
                          title,
                          user ) ))
                    pr_ids)
              >>| fun rows -> index_rows_by_id rows
        in
        let fetch_drift_details drift_ids =
          match drift_ids with
          | [] -> Abbs_fc.return_ok (Hashtbl.create 0)
          | _ ->
              let open Abbs_fc.Infix_result_monad in
              Metrics.Psql_query_time.time
                (Metrics.psql_query_time "select_drift_work_manifests_batch")
                (fun () ->
                  Pgsql_io.Prepared_stmt.fetch
                    db
                    (Sql.select_drift_work_manifests_batch ())
                    ~f:(fun id branch _reconcile -> (id, branch))
                    drift_ids)
              >>| fun rows -> index_rows_by_id rows
        in
        let resolve_targets pr_tbl drift_tbl wms =
          CCList.filter_map
            (fun wm ->
              match wm.Wm.target with
              | Some _pull_request_id, repo -> (
                  match Hashtbl.find_opt pr_tbl wm.Wm.id with
                  | Some
                      ( base_branch_name,
                        base_ref,
                        branch_name,
                        branch_ref,
                        pull_number,
                        state,
                        merged_sha,
                        merged_at,
                        title,
                        user ) ->
                      let pr =
                        Api.Pull_request.make
                          ~base_branch_name:(Api.Ref.of_string base_branch_name)
                          ~base_ref:(Api.Ref.of_string base_ref)
                          ~branch_name:(Api.Ref.of_string branch_name)
                          ~branch_ref:(Api.Ref.of_string branch_ref)
                          ~diff:()
                          ~draft:false
                          ~id:(CCInt64.to_int pull_number)
                          ~provisional_merge_ref:None
                          ~repo
                          ~state:
                            (match (state, merged_sha, merged_at) with
                            | "open", _, _ -> Terrat_pull_request.State.Open
                            | "closed", _, _ -> Terrat_pull_request.State.Closed
                            | "merged", Some merged_hash, Some merged_at ->
                                Terrat_pull_request.State.(Merged Merged.{ merged_hash; merged_at })
                            | _ -> assert false)
                          ~title
                          ~user
                          ()
                      in
                      Some { wm with Wm.target = Terrat_vcs_provider2.Target.Pr pr }
                  | None -> None)
              | None, repo -> (
                  match Hashtbl.find_opt drift_tbl wm.Wm.id with
                  | Some branch ->
                      Some
                        { wm with Wm.target = Terrat_vcs_provider2.Target.Drift { repo; branch } }
                  | None -> None))
            wms
        in
        let run =
          let open Abbs_fc.Infix_result_monad in
          fetch_dirspaceflows ()
          >>= fun dsf_rows ->
          fetch_denied_dirspaces ()
          >>= fun denied_rows ->
          let dsf_tbl = group_rows_by_id dsf_rows in
          let denied_tbl = group_rows_by_id denied_rows in
          fetch_manifests dsf_tbl denied_tbl
          >>= fun wms ->
          let pr_wms, drift_wms =
            CCList.partition
              (fun wm ->
                match wm.Wm.target with
                | Some _, _ -> true
                | None, _ -> false)
              wms
          in
          fetch_pull_request_details (CCList.map (fun wm -> wm.Wm.id) pr_wms)
          >>= fun pr_tbl ->
          fetch_drift_details (CCList.map (fun wm -> wm.Wm.id) drift_wms)
          >>? fun drift_tbl ->
          let results = resolve_targets pr_tbl drift_tbl wms in
          if CCList.length results <> CCList.length wms then (
            Logs.info (fun m ->
                m
                  "%s : QUERY_WORK_MANIFESTS_BATCH : MISSING_TARGET_DETAILS : expected=%d got=%d"
                  request_id
                  (CCList.length wms)
                  (CCList.length results));
            Error `Error)
          else Ok results
        in
        let open Abb.Future.Infix_monad in
        run
        >>= function
        | Ok _ as ret -> Abb.Future.return ret
        | Error (#Pgsql_io.err as err) ->
            Prmths.Counter.inc_one Metrics.pgsql_errors_total;
            Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
            Abbs_fc.return_err `Error
        | Error `Error -> Abbs_fc.return_err `Error)

  let query_work_manifests ~request_id db ids =
    let ids = CCList.sort_uniq ~cmp:Uuidm.compare ids in
    let open Abb.Future.Infix_monad in
    load_work_manifests ~request_id db ids
    >>= function
    | Ok results when CCList.length results <> CCList.length ids ->
        Logs.info (fun m ->
            m
              "%s : QUERY_WORK_MANIFESTS : MISSING_MANIFESTS : expected=%d got=%d"
              request_id
              (CCList.length ids)
              (CCList.length results));
        Abbs_fc.return_err `Error
    | Ok _ as ret -> Abb.Future.return ret
    | Error `Error -> Abbs_fc.return_err `Error

  let query_work_manifest ~request_id db work_manifest_id =
    let open Abb.Future.Infix_monad in
    load_work_manifests ~request_id db [ work_manifest_id ]
    >>= function
    | Ok [] -> Abbs_fc.return_ok None
    | Ok (wm :: _) -> Abbs_fc.return_ok (Some wm)
    | Error `Error -> Abbs_fc.return_err `Error

  let store_account_repository ~request_id db account repo =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "insert_github_installation_repository")
      (fun () ->
        Pgsql_io.Prepared_stmt.execute
          db
          Sql.insert_github_installation_repository
          (CCInt64.of_int (Api.Repo.id repo))
          (CCInt64.of_int (Api.Account.id account))
          (Api.Repo.owner repo)
          (Api.Repo.name repo))
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let lock_repository ~request_id db _account repo =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "select_repository_for_update") (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_repository_for_update
          ~f:CCFun.id
          (CCInt64.of_int (Api.Repo.id repo)))
    >>= function
    | Ok _ -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let store_pull_request ~request_id db pull_request =
    let open Abb.Future.Infix_monad in
    let module Pr = Api.Pull_request in
    let module State = Terrat_pull_request.State in
    let merged_sha, merged_at, state =
      match Pr.state pull_request with
      | State.Open -> (None, None, "open")
      | State.Closed -> (None, None, "closed")
      | State.(Merged { Merged.merged_hash; merged_at }) ->
          (Some merged_hash, Some merged_at, "merged")
    in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "insert_pull_request") (fun () ->
        Pgsql_io.Prepared_stmt.execute
          db
          Sql.insert_pull_request
          (Api.Ref.to_string @@ Pr.base_branch_name pull_request)
          (Api.Ref.to_string @@ Pr.base_ref pull_request)
          (Api.Ref.to_string @@ Pr.branch_name pull_request)
          (CCInt64.of_int @@ Pr.id pull_request)
          (CCInt64.of_int @@ Api.Repo.id @@ Pr.repo pull_request)
          (Api.Ref.to_string @@ Pr.branch_ref pull_request)
          merged_sha
          merged_at
          state
          (Pr.title pull_request)
          (Pr.user pull_request))
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let index_of_index idx =
    let module Idx = Terrat_code_idx in
    let module Paths = Terrat_api_components.Work_manifest_index_paths in
    let module Symlinks = Terrat_api_components.Work_manifest_index_symlinks in
    let success = idx.Idx.success in
    let paths = Sln_map.String.to_list (Paths.additional idx.Idx.paths) in
    let symlinks =
      CCOption.map_or
        ~default:[]
        (fun idx -> Sln_map.String.to_list (Symlinks.additional idx))
        idx.Idx.symlinks
    in
    let failures =
      CCList.flat_map
        (fun (_path, { Paths.Additional.failures; _ }) ->
          let failures = Sln_map.String.to_list (Paths.Additional.Failures.additional failures) in
          CCList.map
            (fun (path, { Paths.Additional.Failures.Additional.lnum; msg }) ->
              { Terrat_vcs_provider2.Index.Failure.file = path; line_num = lnum; error = msg })
            failures)
        paths
    in
    let index =
      Terrat_base_repo_config_v1.Index.make
        ~symlinks
        (CCList.map
           (fun (path, { Paths.Additional.modules; _ }) ->
             (path, CCList.map (fun m -> Terrat_base_repo_config_v1.Index.Dep.Module m) modules))
           paths)
    in
    { Terrat_vcs_provider2.Index.success; failures; index }

  let store_index ~request_id db work_manifest_id index =
    let module R = Terrat_api_components.Work_manifest_index_result in
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "insert_index") (fun () ->
        Pgsql_io.Prepared_stmt.execute db (Sql.insert_index ()) work_manifest_id (R.to_yojson index))
    >>= function
    | Ok () -> Abbs_fc.return_ok (index_of_index index)
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let store_index_result ~request_id db work_manifest_id index =
    let module Wm = Terrat_work_manifest3 in
    let module Idx = Terrat_code_idx in
    let run =
      let open Abbs_fc.Infix_result_monad in
      let success = index.Idx.success in
      query_work_manifest ~request_id db work_manifest_id
      >>= function
      | Some { Wm.changes; _ } ->
          Abbs_fc.List_result.iter
            ~f:(fun chunk ->
              let module Ds = Terrat_change.Dirspace in
              let work_manifest_id = CCList.replicate (CCList.length chunk) work_manifest_id in
              let success = CCList.replicate (CCList.length chunk) success in
              let dir =
                CCList.map
                  (fun dsf ->
                    let { Ds.dir; _ } = Terrat_change.Dirspaceflow.to_dirspace dsf in
                    dir)
                  chunk
              in
              let workspace =
                CCList.map
                  (fun dsf ->
                    let { Ds.workspace; _ } = Terrat_change.Dirspaceflow.to_dirspace dsf in
                    workspace)
                  chunk
              in
              Metrics.Psql_query_time.time
                (Metrics.psql_query_time "insert_github_work_manifest_result")
                (fun () ->
                  Pgsql_io.Prepared_stmt.execute
                    db
                    Sql.insert_github_work_manifest_result
                    work_manifest_id
                    dir
                    workspace
                    success))
            (CCList.chunks not_a_bad_chunk_size changes)
      | None -> assert false
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
    | Error `Error -> Abbs_fc.return_err `Error

  let store_repo_config_json ~request_id db account ref_ json =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "insert_repo_config") (fun () ->
        Pgsql_io.Prepared_stmt.execute
          db
          Sql.insert_repo_config
          (CCInt64.of_int @@ Api.Account.id account)
          (Api.Ref.to_string ref_)
          json)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let store_repo_config_history ~request_id db account repo ~branch ~sha json =
    let open Abb.Future.Infix_monad in
    let on_err err =
      Prmths.Counter.inc_one Metrics.pgsql_errors_total;
      Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
      Abbs_fc.return_err `Error
    in
    (* A concurrent pass for the same (installation, repo, branch, sha) holds the row lock until
       its transaction commits at pass end. Skip the write instead of waiting on it: the history
       row is best-effort, and the holder writes the same key. *)
    let key =
      Printf.sprintf
        "%d:%d:%s:%s"
        (Api.Account.id account)
        (Api.Repo.id repo)
        (Api.Ref.to_string branch)
        (Api.Ref.to_string sha)
    in
    let insert () =
      Metrics.Psql_query_time.time (Metrics.psql_query_time "insert_repo_config_history") (fun () ->
          Pgsql_io.Prepared_stmt.execute
            db
            Sql.insert_repo_config_history
            (Api.Ref.to_string branch)
            (Api.Ref.to_string sha)
            json
            (CCInt64.of_int @@ Api.Repo.id repo)
            (CCInt64.of_int @@ Api.Account.id account))
      >>= function
      | Ok () -> Abbs_fc.return_ok ()
      | Error (#Pgsql_io.err as err) -> on_err err
    in
    Pgsql_io.Prepared_stmt.fetch db Sql.try_repo_config_history_lock ~f:CCFun.id key
    >>= function
    | Error (#Pgsql_io.err as err) -> on_err err
    | Ok [ true ] -> insert ()
    | Ok _ ->
        Logs.info (fun m ->
            m "%s : SKIP_REPO_CONFIG_HISTORY : another pass holds the lock for this key" request_id);
        Abbs_fc.return_ok ()

  let store_repo_tree ~request_id ~built_by_script db account ref_ files =
    let module I = Terrat_api_components.Work_manifest_build_tree_result.Files.Items in
    let open Abb.Future.Infix_monad in
    (* The tree rows and the build row of one store join the evaluation pass's transaction, and
       every row carries [current_date] as its cache_day: [current_date] is frozen at the start
       of the transaction, so the rows of one store land in one day partition even when the two
       insert statements run apart, and a re-store of a tree moves the whole tree to today.  The
       store opens no transaction of its own: every caller runs on the connection the evaluator
       holds inside [Pgsql_io.tx], and [Pgsql_io.tx] raises on a connection that is already in
       one. *)
    let store =
      let open Abbs_fc.Infix_result_monad in
      Abbs_fc.List_result.iter
        ~f:(fun chunk ->
          Metrics.Psql_query_time.time (Metrics.psql_query_time "insert_repo_tree") (fun () ->
              Pgsql_io.Prepared_stmt.execute
                db
                Sql.insert_repo_tree
                (CCList.replicate (CCList.length chunk) (Int64.of_int @@ Api.Account.id account))
                (CCList.replicate (CCList.length chunk) (Api.Ref.to_string ref_))
                (CCList.map (fun { I.path; _ } -> path) chunk)
                (CCList.map (fun { I.changed; _ } -> changed) chunk)
                (CCList.map (fun { I.id; _ } -> id) chunk)))
        (CCList.chunks not_a_bad_chunk_size files)
      >>= fun () ->
      (* Record the build itself.  An empty tree stores no rows, so this is
         the only way to tell a built-but-empty tree apart from one that was
         never built. *)
      Metrics.Psql_query_time.time (Metrics.psql_query_time "insert_repo_tree_build") (fun () ->
          Pgsql_io.Prepared_stmt.execute
            db
            Sql.insert_repo_tree_build
            (CCInt64.of_int @@ Api.Account.id account)
            (Api.Ref.to_string ref_)
            built_by_script)
    in
    store
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
    | Error `Error -> Abbs_fc.return_err `Error

  let store_flow_state ~request_id db work_manifest_id data =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "upsert_flow_state") (fun () ->
        Pgsql_io.Prepared_stmt.execute db (Sql.upsert_flow_state ()) work_manifest_id data)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s: ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let store_dirspaceflows ~request_id ~base_ref ~branch_ref ~lock_policy db repo dirspaceflows =
    let id = CCInt64.of_int (Api.Repo.id repo) in
    let run =
      Abbs_fc.List_result.iter
        ~f:(fun dirspaceflows ->
          Metrics.Psql_query_time.time (Metrics.psql_query_time "insert_dirspace") (fun () ->
              Pgsql_io.Prepared_stmt.execute
                db
                Sql.insert_dirspace
                (CCList.replicate (CCList.length dirspaceflows) (Api.Ref.to_string base_ref))
                (CCList.map
                   (fun Terrat_change.{ Dirspaceflow.dirspace = { Dirspace.dir; _ }; _ } -> dir)
                   dirspaceflows)
                (CCList.replicate (CCList.length dirspaceflows) id)
                (CCList.replicate (CCList.length dirspaceflows) (Api.Ref.to_string branch_ref))
                (CCList.map
                   (fun Terrat_change.{ Dirspaceflow.dirspace = { Dirspace.workspace; _ }; _ } ->
                     workspace)
                   dirspaceflows)
                (CCList.map
                   (fun Terrat_change.{ Dirspaceflow.workflow = _, workflow; _ } ->
                     let module Dfwf = Terrat_change.Dirspaceflow.Workflow in
                     let module Wf = Terrat_base_repo_config_v1.Workflows.Entry in
                     CCOption.map_or
                       ~default:lock_policy
                       (fun { Dfwf.workflow = { Wf.lock_policy; _ }; _ } -> lock_policy)
                       workflow)
                   dirspaceflows)
                (CCList.map
                   (fun Terrat_change.{ Dirspaceflow.workflow = lock_branch_target, _; _ } ->
                     lock_branch_target)
                   dirspaceflows)))
        (CCList.chunks not_a_bad_chunk_size dirspaceflows)
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let store_tf_operation_result ~request_id ~force_fail db work_manifest_id result =
    let module Rb = Terrat_api_components_work_manifest_tf_operation_result in
    let open Abb.Future.Infix_monad in
    Prmths.Counter.inc_one
      (Metrics.run_overall_result_count (Bool.to_string result.Rb.overall.Rb.Overall.success));
    Abbs_time_it.run
      (fun time -> Logs.info (fun m -> m "%s : DIRSPACE_RESULT_STORE : time=%f" request_id time))
      (fun () ->
        let module Wmr = Terrat_api_components.Work_manifest_dirspace_result in
        CCList.iter
          (fun result ->
            let success = result.Wmr.success && not force_fail in
            Logs.info (fun m ->
                m
                  "%s : RESULT_STORE : id=%a : dir=%s : workspace=%s : result=%s"
                  request_id
                  Uuidm.pp
                  work_manifest_id
                  result.Wmr.path
                  result.Wmr.workspace
                  (if success then "SUCCESS" else "FAILURE")))
          result.Rb.dirspaces;
        Abbs_fc.List_result.iter
          ~f:(fun chunk ->
            let work_manifest_id = CCList.replicate (CCList.length chunk) work_manifest_id in
            let dir = CCList.map (fun result -> result.Wmr.path) chunk in
            let workspace = CCList.map (fun result -> result.Wmr.workspace) chunk in
            let success = CCList.map (fun result -> result.Wmr.success && not force_fail) chunk in
            Metrics.Psql_query_time.time
              (Metrics.psql_query_time "insert_github_work_manifest_result")
              (fun () ->
                Pgsql_io.Prepared_stmt.execute
                  db
                  Sql.insert_github_work_manifest_result
                  work_manifest_id
                  dir
                  workspace
                  success))
          (CCList.chunks not_a_bad_chunk_size result.Rb.dirspaces))
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
    | Error `Error -> Abbs_fc.return_err `Error

  let maybe_store_gates ~request_id db work_manifest_id = function
    | Some [] | None -> Abbs_fc.return_ok ()
    | Some gates -> (
        let open Abbs_fc.Infix_result_monad in
        let module G = Terrat_api_components.Gate in
        let module Wm = Terrat_work_manifest3 in
        query_work_manifest ~request_id db work_manifest_id
        >>= function
        | Some { Wm.target = Terrat_vcs_provider2.Target.Pr pr; _ } ->
            let repo = CCInt64.of_int @@ Api.Repo.id @@ Terrat_pull_request.repo pr in
            let pull_number = CCInt64.of_int @@ Terrat_pull_request.id pr in
            let sha = Api.Ref.to_string @@ Terrat_pull_request.branch_ref pr in
            Abbs_fc.List_result.iter
              ~f:(fun { G.all_of; any_of; any_of_count; dir; workspace; token; name } ->
                Abb.Future.return
                @@ CCResult.map_l Terrat_gate.Match.make
                @@ CCOption.get_or ~default:[] all_of
                >>= fun all_of ->
                Abb.Future.return
                @@ CCResult.map_l Terrat_gate.Match.make
                @@ CCOption.get_or ~default:[] any_of
                >>= fun any_of ->
                let gate =
                  {
                    Terrat_gate.all_of;
                    any_of;
                    any_of_count = CCOption.get_or ~default:0 any_of_count;
                  }
                in
                Pgsql_io.Prepared_stmt.execute
                  db
                  Sql.insert_gate
                  name
                  token
                  (Terrat_gate.to_yojson gate)
                  repo
                  pull_number
                  sha
                  (CCOption.get_or ~default:"" dir)
                  (CCOption.get_or ~default:"" workspace))
              gates
        | Some _ | None -> Abbs_fc.return_ok ())

  let store_tf_operation_result2 ~request_id ~force_fail db work_manifest_id result =
    let module R2 = Terrat_api_components_work_manifest_tf_operation_result2 in
    let open Abb.Future.Infix_monad in
    let by_scope = By_scope.group result.R2.steps in
    let overall_success = CCList.for_all (fun (_, steps) -> Scope.steps_success steps) by_scope in
    let dirspaces =
      CCList.filter_map
        (function
          | Scope.Dirspace dirspace, steps -> Some (dirspace, steps)
          | _ -> None)
        by_scope
    in
    Prmths.Counter.inc_one (Metrics.run_overall_result_count (Bool.to_string overall_success));
    Abbs_time_it.run
      (fun time -> Logs.info (fun m -> m "%s : DIRSPACE_RESULT_STORE : time=%f" request_id time))
      (fun () ->
        let module O = Terrat_api_components.Workflow_step_output in
        let module Scope = Terrat_api_components.Workflow_step_output_scope in
        let open Abbs_fc.Infix_result_monad in
        let steps = CCList.mapi (fun idx step -> (idx, step)) result.R2.steps in
        let gates = result.R2.gates in
        maybe_store_gates ~request_id db work_manifest_id gates
        >>= fun () ->
        let run =
          Abbs_fc.List_result.iter
            ~f:(fun chunk ->
              let idx = CCList.map (fun (idx, _) -> idx) chunk in
              let ignore_errors =
                CCList.map (fun (_, { O.ignore_errors; _ }) -> ignore_errors) chunk
              in
              let payload =
                CCList.map
                  (fun (_, { O.payload; _ }) -> replace_nul_byte_json (O.Payload.to_yojson payload))
                  chunk
              in
              let scope =
                CCList.map
                  (fun (_, { O.scope; _ }) -> replace_nul_byte_json (Scope.to_yojson scope))
                  chunk
              in
              let step = CCList.map (fun (_, { O.step; _ }) -> replace_nul_byte step) chunk in
              let success = CCList.map (fun (_, { O.success; _ }) -> success) chunk in
              let work_manifest_id = CCList.replicate (CCList.length chunk) work_manifest_id in
              Metrics.Psql_query_time.time
                (Metrics.psql_query_time "insert_workflow_step_output")
                (fun () ->
                  Pgsql_io.Prepared_stmt.execute
                    db
                    Sql.insert_workflow_step_output
                    idx
                    ignore_errors
                    payload
                    scope
                    step
                    success
                    work_manifest_id))
            (CCList.chunks not_a_bad_chunk_size steps)
          >>= fun () ->
          let dirspaces =
            CCList.map
              (fun (dirspace, steps) -> (dirspace, Terrat_scope.Scope.steps_success steps))
              dirspaces
          in
          CCList.iter
            (fun ({ Terrat_dirspace.dir; workspace }, success) ->
              let success = success && not force_fail in
              Logs.info (fun m ->
                  m
                    "%s : RESULT_STORE : id=%a : dir=%s : workspace=%s : result=%s"
                    request_id
                    Uuidm.pp
                    work_manifest_id
                    dir
                    workspace
                    (if success then "SUCCESS" else "FAILURE")))
            dirspaces;
          Abbs_fc.List_result.iter
            ~f:(fun chunk ->
              let work_manifest_id = CCList.replicate (CCList.length chunk) work_manifest_id in
              let dir = CCList.map (fun ({ Terrat_dirspace.dir; _ }, _) -> dir) chunk in
              let workspace =
                CCList.map (fun ({ Terrat_dirspace.workspace; _ }, _) -> workspace) chunk
              in
              let success = CCList.map (fun (_, success) -> success && not force_fail) chunk in
              Metrics.Psql_query_time.time
                (Metrics.psql_query_time "insert_github_work_manifest_result")
                (fun () ->
                  Pgsql_io.Prepared_stmt.execute
                    db
                    Sql.insert_github_work_manifest_result
                    work_manifest_id
                    dir
                    workspace
                    success))
            (CCList.chunks not_a_bad_chunk_size dirspaces)
        in
        let open Abb.Future.Infix_monad in
        (* Not sure why, but the type system was upset at me about something and this resolved it. *)
        run
        >>= function
        | Ok _ as res -> Abb.Future.return res
        | Error (#Pgsql_io.err as err) -> Abbs_fc.return_err err
        | Error `Error -> Abbs_fc.return_err `Error)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (`Match_parse_err err) ->
        Logs.info (fun m -> m "%s : MATCH_PARSE_ERR : %s" request_id err);
        Abbs_fc.return_err `Error
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
    | Error `Error -> Abbs_fc.return_err `Error

  let store_drift_schedule ~request_id db repo ~branch drift =
    let module D = Terrat_base_repo_config_v1.Drift in
    let { D.enabled; schedules; _ } = drift in
    let branch = Api.Ref.to_string branch in
    let open Abb.Future.Infix_monad in
    (if enabled then
       Metrics.Psql_query_time.time (Metrics.psql_query_time "upsert_drift_schedule") (fun () ->
           let open Abbs_fc.Infix_result_monad in
           let names = Iter.to_list @@ Sln_map.String.keys schedules in
           Pgsql_io.Prepared_stmt.execute
             db
             Sql.delete_drift_schedules
             (CCInt64.of_int @@ Api.Repo.id repo)
             names
             branch
           >>= fun () ->
           Abbs_fc.List_result.iter
             ~f:(fun
                 (name, { D.Schedule.reconcile; restart_on_change; schedule; tag_query; window }) ->
               let window_start, window_end =
                 CCOption.map_or
                   ~default:(None, None)
                   (fun { D.Window.start; end_ } -> (Some start, Some end_))
                   window
               in
               Pgsql_io.Prepared_stmt.execute
                 db
                 Sql.upsert_drift_schedule
                 (CCInt64.of_int @@ Api.Repo.id repo)
                 schedule
                 reconcile
                 restart_on_change
                 (Some tag_query)
                 name
                 window_start
                 window_end
                 branch)
             (Sln_map.String.to_list schedules))
     else
       Pgsql_io.Prepared_stmt.execute
         db
         Sql.delete_drift_schedules
         (CCInt64.of_int @@ Api.Repo.id repo)
         []
         branch)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let migrate_default_branch_drift_schedule ~request_id db repo ~branch ~name =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "migrate_default_branch_drift_schedule")
      (fun () ->
        Pgsql_io.Prepared_stmt.execute
          db
          Sql.migrate_default_branch_drift_schedule
          (CCInt64.of_int @@ Api.Repo.id repo)
          name
          (Api.Ref.to_string branch))
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_account_status ~request_id db account =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "select_installation_account_status")
      (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          (Sql.select_installation_account_status ())
          ~f:(fun account_status trial_end_days -> (account_status, trial_end_days))
          (CCInt64.of_int @@ Api.Account.id account))
    >>= function
    | Ok (("expired", _) :: _) -> Abbs_fc.return_ok `Expired
    | Ok (("disabled", _) :: _) -> Abbs_fc.return_ok `Disabled
    | Ok (("trial_ending", Some trial_end_days) :: _) ->
        (* Ensure that trial end always is now or in the future *)
        Abbs_fc.return_ok
          (`Trial_ending (Duration.of_day (CCInt.max 0 (CCInt32.to_int trial_end_days))))
    | Ok (("trial_ending", None) :: _) -> Abbs_fc.return_ok (`Trial_ending (Duration.of_day 0))
    | Ok _ -> Abbs_fc.return_ok `Active
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_index ~request_id db account ref_ =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "select_index") (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_index
          ~f:CCFun.id
          (CCInt64.of_int @@ Api.Account.id account)
          (Api.Ref.to_string ref_))
    >>= function
    | Ok (idx :: _) -> Abbs_fc.return_ok (Some (index_of_index idx))
    | Ok [] -> Abbs_fc.return_ok None
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_repo_config_json ~request_id db account ref_ =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "select_repo_config") (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_repo_config
          ~f:CCFun.id
          (CCInt64.of_int @@ Api.Account.id account)
          (Api.Ref.to_string ref_))
    >>= function
    | Ok (repo_config :: _) -> Abbs_fc.return_ok (Some repo_config)
    | Ok [] -> Abbs_fc.return_ok None
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_recent_derived_repo_config ~request_id db account repo ~branch ~shas ~stale_min =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "select_recent_derived_repo_config")
      (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_recent_derived_repo_config
          ~f:CCFun.id
          (CCInt64.of_int @@ Api.Account.id account)
          (CCInt64.of_int @@ Api.Repo.id repo)
          (Api.Ref.to_string branch)
          (CCList.map Api.Ref.to_string shas)
          (CCInt32.of_int stale_min))
    >>= function
    | Ok repo_configs -> Abbs_fc.return_ok (CCList.head_opt repo_configs)
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_repo_tree ?base_ref ~request_id db account ref_ =
    let module I = Terrat_api_components.Work_manifest_build_tree_result.Files.Items in
    let open Abb.Future.Infix_monad in
    let account_id = CCInt64.of_int @@ Api.Account.id account in
    let sha = Api.Ref.to_string ref_ in
    let base_sha = CCOption.map Api.Ref.to_string base_ref in
    let read () =
      Metrics.Psql_query_time.time (Metrics.psql_query_time "select_repo_tree") (fun () ->
          Pgsql_io.Prepared_stmt.fetch
            db
            Sql.select_repo_tree
            ~f:(fun path changed ->
              (* We are being a bit lazy here and re-using the tree result object
                 for the response from the database.  We are setting [id] to
                 [None] because the query directly tells us if [changed] is true
                 or false. *)
              { I.changed; path; id = None })
            account_id
            sha
            base_sha)
    in
    (* The read answers only the rows of today, so a tree whose newest stored day is earlier
       reads as not-there.  The promotion lifts the newest stored day of the sha -- and of every
       sha the base lookup may fall back to -- to [current_date], and the re-read then answers
       the promoted rows. *)
    let promote () =
      Metrics.Psql_query_time.time (Metrics.psql_query_time "promote_repo_tree") (fun () ->
          Pgsql_io.Prepared_stmt.fetch db Sql.promote_repo_tree ~f:CCFun.id account_id sha base_sha)
    in
    (* No rows is ambiguous: either the tree was built and is empty, or it was never built.
       [repo_tree_builds] tells the two apart. *)
    let built () =
      Metrics.Psql_query_time.time (Metrics.psql_query_time "select_repo_tree_build") (fun () ->
          Pgsql_io.Prepared_stmt.fetch
            db
            Sql.select_repo_tree_build
            ~f:CCFun.id
            account_id
            sha
            (* This reads the tree that is stored, whoever made it.  Which producer answers is a
               question for the caller that decides whether to build. *)
            false)
    in
    let err e =
      Prmths.Counter.inc_one Metrics.pgsql_errors_total;
      Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err e);
      Abbs_fc.return_err `Error
    in
    read ()
    >>= function
    | Ok (_ :: _ as files) -> Abbs_fc.return_ok (Some files)
    | Ok [] -> (
        promote ()
        >>= function
        | Ok (_ :: _) -> (
            read ()
            >>= function
            | Ok files -> Abbs_fc.return_ok (Some files)
            | Error (#Pgsql_io.err as e) -> err e)
        | Ok [] -> (
            built ()
            >>= function
            | Ok (_ :: _) -> Abbs_fc.return_ok (Some [])
            | Ok [] -> Abbs_fc.return_ok None
            | Error (#Pgsql_io.err as e) -> err e)
        | Error (#Pgsql_io.err as e) -> err e)
    | Error (#Pgsql_io.err as e) -> err e

  (* The built check promotes the day that answers it: the statement copies the answering
     day's build row and the whole sha's tree rows to the current day, so the tree reads, which
     answer only the current day's rows, keep finding the tree. *)
  let query_repo_tree_built ~request_id ~script_only db account ref_ =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "select_repo_tree_build") (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_repo_tree_build
          ~f:CCFun.id
          (CCInt64.of_int @@ Api.Account.id account)
          (Api.Ref.to_string ref_)
          script_only)
    >>= function
    | Ok (_ :: _) -> Abbs_fc.return_ok true
    | Ok [] -> Abbs_fc.return_ok false
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_repo_tree_changes ~request_id ~base_ref db account ref_ =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "select_repo_tree_changes") (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_repo_tree_changes
          ~f:CCFun.id
          (CCInt64.of_int @@ Api.Account.id account)
          (Api.Ref.to_string base_ref)
          (Api.Ref.to_string ref_))
    >>= function
    | Ok paths -> Abbs_fc.return_ok paths
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_dirspace_runs_for_context ~request_id db context dirspaces =
    let module Ipr = Terrat_intra_pr_hash in
    let open Abb.Future.Infix_monad in
    (* A sha and a time come together or not at all: the query gives both of them from one row, or
       gives neither because there is no such run.  A pair of heads counts only when both commits are
       known and they differ: nothing moved otherwise. *)
    let run sha created_at ~start_sha ~result_sha ~start_dest_sha ~result_dest_sha =
      let pair from_sha to_sha =
        CCOption.map2 CCPair.make from_sha to_sha
        |> CCOption.filter (fun (from_sha, to_sha) -> not (CCString.equal from_sha to_sha))
      in
      let during =
        CCList.filter_map
          CCFun.id
          [ pair start_sha result_sha; pair start_dest_sha result_dest_sha ]
      in
      CCOption.map2 (fun sha created_at -> { Ipr.Run.sha; created_at; during }) sha created_at
    in
    let dirs = CCList.map (fun { Terrat_dirspace.dir; workspace = _ } -> dir) dirspaces in
    let workspaces =
      CCList.map (fun { Terrat_dirspace.dir = _; workspace } -> workspace) dirspaces
    in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "select_dirspace_runs_for_context")
      (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_dirspace_runs_for_context
          ~f:(fun
              dir
              workspace
              plan_sha
              plan_created_at
              plan_has_changes
              plan_start_sha
              plan_result_sha
              plan_start_dest_sha
              plan_result_dest_sha
              apply_sha
              apply_created_at
              apply_start_sha
              apply_result_sha
              apply_start_dest_sha
              apply_result_dest_sha
              plan_failed
              apply_failed
              in_progress_sha
              in_progress_created_at
              plan_work_manifest
              apply_work_manifest
            ->
            let module Dr = Terrat_vcs_provider2.Dirspace_runs in
            {
              Dr.plan_failed;
              apply_failed;
              plan_work_manifest;
              apply_work_manifest;
              (* A plan that is running has no result yet, thus it carries no pair of heads that
                 moved while it operated. *)
              in_progress_plan =
                run
                  in_progress_sha
                  in_progress_created_at
                  ~start_sha:None
                  ~result_sha:None
                  ~start_dest_sha:None
                  ~result_dest_sha:None;
              state =
                {
                  Ipr.Dirspace_state.dirspace = { Terrat_dirspace.dir; workspace };
                  last_plan =
                    CCOption.map
                      (fun run ->
                        {
                          Ipr.Plan.run;
                          has_changes = CCOption.get_or ~default:true plan_has_changes;
                        })
                      (run
                         plan_sha
                         plan_created_at
                         ~start_sha:plan_start_sha
                         ~result_sha:plan_result_sha
                         ~start_dest_sha:plan_start_dest_sha
                         ~result_dest_sha:plan_result_dest_sha);
                  last_apply =
                    run
                      apply_sha
                      apply_created_at
                      ~start_sha:apply_start_sha
                      ~result_sha:apply_result_sha
                      ~start_dest_sha:apply_start_dest_sha
                      ~result_dest_sha:apply_result_dest_sha;
                };
            })
          context.Terrat_job_context.Context.id
          dirs
          workspaces)
    >>= function
    | Ok states -> Abbs_fc.return_ok states
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let store_dirspace_summaries ~request_id db context ~sha ~work_manifest summaries =
    let open Abb.Future.Infix_monad in
    let module Ds = Terrat_vcs_provider2.Dirspace_summary in
    let dirs = CCList.map (fun ({ Terrat_dirspace.dir; workspace = _ }, _) -> dir) summaries in
    let workspaces =
      CCList.map (fun ({ Terrat_dirspace.dir = _; workspace }, _) -> workspace) summaries
    in
    let states = CCList.map (fun (_, state) -> Ds.to_string state) summaries in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "upsert_pull_request_dirspace_summaries")
      (fun () ->
        Pgsql_io.Prepared_stmt.execute
          db
          Sql.upsert_pull_request_dirspace_summaries
          context.Terrat_job_context.Context.id
          (Api.Ref.to_string sha)
          dirs
          workspaces
          states
          work_manifest)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_next_pending_work_manifest
      ?(new_age = false)
      ~exclude_jobs
      ~request_id
      ~stategraph_parallel_applies
      db =
    let run =
      let open Abbs_fc.Infix_result_monad in
      Metrics.Psql_query_time.time (Metrics.psql_query_time "select_next_work_manifest") (fun () ->
          Abbs_time_it.run
            (fun time ->
              Logs.info (fun m ->
                  m "%s : QUERY_NEXT_PENDING_WORK_MANIFEST : time=%f" request_id time))
            (fun () ->
              Pgsql_io.Prepared_stmt.fetch
                db
                ~f:(fun id compute_node job_id -> (id, compute_node, job_id))
                Sql.select_next_work_manifest
                new_age
                None
                stategraph_parallel_applies
                exclude_jobs))
      >>= function
      | [] -> Abbs_fc.return_ok None
      | [ (id, compute_node, job_id) ] ->
          Abbs_time_it.run
            (fun time ->
              Logs.info (fun m ->
                  m "%s : QUERY_WORK_MANIFEST : id=%a : time=%f" request_id Uuidm.pp id time))
            (fun () ->
              let module Wm = Terrat_work_manifest3 in
              query_work_manifest ~request_id db id
              >>= function
              | Some wm -> (
                  match wm.Wm.state with
                  | Wm.State.Queued -> Abbs_fc.return_ok (Some (wm, compute_node, job_id))
                  | (Wm.State.Running | Wm.State.Completed | Wm.State.Aborted) as state ->
                      Logs.err (fun m ->
                          m
                            "%s : QUERY_WORK_MANIFEST : id=%a : unexpected_state=%s"
                            request_id
                            Uuidm.pp
                            id
                            (Wm.State.to_string state));
                      Abbs_fc.return_err `Error)
              | None -> Abbs_fc.return_ok None)
      | _ :: _ -> assert false
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok _ as ret -> Abb.Future.return ret
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s: ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
    | Error (#Pgsql_pool.err as err) ->
        Logs.err (fun m -> m "%s: ERROR : %a" request_id Pgsql_pool.pp_err err);
        Abbs_fc.return_err `Error
    | Error `Error -> Abbs_fc.return_err `Error

  (* The same query as the dispatcher, asked about one work manifest.  The rules
     that decide it live in that one file, so the two cannot drift.

     The answer is three-valued.  'No' is a rule of the query that declined the
     work manifest.  'Busy' is the reservation statement, which answers nothing
     while another transaction holds the row of the work manifest: that
     transaction is dispatching it.

     The answer comes with two holds: the row of the job of the work manifest,
     then the row of the work manifest itself.  The count that the query
     applies is true of the state that the locks serialized, and the hold of
     the work manifest row is the reservation: no other dispatcher can answer
     'yes' for it while the caller acts on the answer.  The caller must ask
     inside a transaction, or the holds end before the caller acts on the
     answer. *)
  let work_manifest_can_run ~request_id ~work_manifest_id ~stategraph_parallel_applies db =
    let open Abb.Future.Infix_monad in
    Pgsql_io.Prepared_stmt.fetch db Sql.lock_work_manifest_job ~f:CCFun.id work_manifest_id
    >>= function
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : LOCK_WORK_MANIFEST_JOB : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
    | Error `Error -> Abbs_fc.return_err `Error
    | Ok _ -> (
        Pgsql_io.Prepared_stmt.fetch db Sql.lock_work_manifest ~f:CCFun.id work_manifest_id
        >>= function
        | Ok [] -> Abbs_fc.return_ok `Busy
        | Ok _ -> (
            Pgsql_io.Prepared_stmt.fetch
              db
              ~f:(fun id compute_node _job_id -> (id, compute_node))
              Sql.select_work_manifest_can_run
              true
              (Some work_manifest_id)
              stategraph_parallel_applies
              []
            >>= function
            | Ok [] -> Abbs_fc.return_ok `No
            | Ok (_ :: _) -> Abbs_fc.return_ok `Yes
            | Error (#Pgsql_io.err as err) ->
                Logs.err (fun m ->
                    m "%s : WORK_MANIFEST_CAN_RUN : %a" request_id Pgsql_io.pp_err err);
                Abbs_fc.return_err `Error
            | Error `Error -> Abbs_fc.return_err `Error)
        | Error (#Pgsql_io.err as err) ->
            Logs.err (fun m -> m "%s : LOCK_WORK_MANIFEST : %a" request_id Pgsql_io.pp_err err);
            Abbs_fc.return_err `Error
        | Error `Error -> Abbs_fc.return_err `Error)

  let log_pgsql_err ~request_id name err =
    Prmths.Counter.inc_one Metrics.pgsql_errors_total;
    Logs.err (fun m -> m "%s : %s : %a" request_id name Pgsql_io.pp_err err)

  (* Hold the row of the job of a candidate without waiting for it.  [false] is
     a job row another transaction holds: the caller excludes the job from its
     drain and asks for the next candidate.  [true] holds the row until the
     transaction of the caller ends, which makes the count of the running work
     manifests of the job true for the dispatch that follows. *)
  let claim_work_manifest_job ~request_id ~job_id db =
    let open Abb.Future.Infix_monad in
    Pgsql_io.Prepared_stmt.fetch db Sql.claim_work_manifest_job ~f:CCFun.id job_id
    >>= function
    | Ok [] -> Abbs_fc.return_ok false
    | Ok [ _ ] -> Abbs_fc.return_ok true
    | Ok _ -> Abbs_fc.return_err `Error
    | Error (#Pgsql_io.err as err) ->
        log_pgsql_err ~request_id "CLAIM_WORK_MANIFEST_JOB" err;
        Abbs_fc.return_err `Error
    | Error `Error -> Abbs_fc.return_err `Error

  let set_job_restart_of ~request_id ~job_id ~restart_of db =
    let open Abb.Future.Infix_monad in
    Pgsql_io.Prepared_stmt.execute db Sql.update_job_restart_of job_id restart_of
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        log_pgsql_err ~request_id "UPDATE_JOB_RESTART_OF" err;
        Abbs_fc.return_err `Error

  let inherit_job_restart_of ~request_id ~job_id ~from_job_id db =
    let open Abb.Future.Infix_monad in
    Pgsql_io.Prepared_stmt.execute db Sql.update_job_inherit_restart_of job_id from_job_id
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        log_pgsql_err ~request_id "UPDATE_JOB_INHERIT_RESTART_OF" err;
        Abbs_fc.return_err `Error

  let query_job_restart ~request_id ~job_id db =
    let open Abb.Future.Infix_monad in
    Pgsql_io.Prepared_stmt.fetch db ~f:CCFun.id Sql.select_job_restart job_id
    >>= function
    | Ok ids -> Abbs_fc.return_ok (CCList.head_opt ids)
    | Error (#Pgsql_io.err as err) ->
        log_pgsql_err ~request_id "SELECT_JOB_RESTART" err;
        Abbs_fc.return_err `Error

  let query_job_restart_depth ~request_id ~job_id db =
    let open Abb.Future.Infix_monad in
    Pgsql_io.Prepared_stmt.fetch db ~f:CCInt32.to_int Sql.select_job_restart_depth job_id
    >>= function
    | Ok depths -> Abbs_fc.return_ok (CCOption.get_or ~default:0 (CCList.head_opt depths))
    | Error (#Pgsql_io.err as err) ->
        log_pgsql_err ~request_id "SELECT_JOB_RESTART_DEPTH" err;
        Abbs_fc.return_err `Error

  let query_plan_superseded ~request_id ~job_id ~work_manifest_id db =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "select_plan_superseded") (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          ~f:CCFun.id
          Sql.select_plan_superseded
          job_id
          work_manifest_id)
    >>= function
    | Ok [] -> Abbs_fc.return_ok false
    | Ok (_ :: _) -> Abbs_fc.return_ok true
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : SELECT_PLAN_SUPERSEDED : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_flow_state ~request_id db work_manifest_id =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "select_flow_state") (fun () ->
        Pgsql_io.Prepared_stmt.fetch db (Sql.select_flow_state ()) ~f:CCFun.id work_manifest_id)
    >>= function
    | Ok (data :: _) -> Abbs_fc.return_ok (Some data)
    | Ok [] -> Abbs_fc.return_ok None
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s: ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let delete_flow_state ~request_id db work_manifest_id =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "delete_flow_state") (fun () ->
        Pgsql_io.Prepared_stmt.execute db (Sql.delete_flow_state ()) work_manifest_id)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s: ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_pull_request_out_of_change_applies ~request_id db pull_request =
    let run =
      Metrics.Psql_query_time.time (Metrics.psql_query_time "select_out_of_diff_applies") (fun () ->
          Pgsql_io.Prepared_stmt.fetch
            db
            Sql.select_out_of_diff_applies
            ~f:(fun dir workspace -> Terrat_change.Dirspace.{ dir; workspace })
            (CCInt64.of_int @@ Api.Repo.id @@ Api.Pull_request.repo pull_request)
            (CCInt64.of_int @@ Api.Pull_request.id pull_request))
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok dirspaces -> Abbs_fc.return_ok dirspaces
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let store_pruned_dirspaces_in_tx ~request_id db pull_request dirspaces =
    let repo_id = CCInt64.of_int @@ Api.Repo.id @@ Api.Pull_request.repo pull_request in
    let pull_number = CCInt64.of_int @@ Api.Pull_request.id pull_request in
    (* No transaction here: the caller holds one. The evaluator runs every [matches] computation
       inside its [Pgsql_io.tx], so the delete and the insert commit with the evaluation, and the
       lock triggers that read this set from other connections never see it empty. A nested
       [Pgsql_io.tx] would raise [Pgsql_io.Nested_tx_not_supported]. *)
    let run =
      let open Abbs_fc.Infix_result_monad in
      Metrics.Psql_query_time.time (Metrics.psql_query_time "delete_pruned_dirspaces") (fun () ->
          Pgsql_io.Prepared_stmt.execute db (Sql.delete_pruned_dirspaces ()) repo_id pull_number)
      >>= fun () ->
      match dirspaces with
      | [] -> Abbs_fc.return_ok ()
      | _ :: _ ->
          Metrics.Psql_query_time.time
            (Metrics.psql_query_time "insert_pruned_dirspaces")
            (fun () ->
              Pgsql_io.Prepared_stmt.execute
                db
                (Sql.insert_pruned_dirspaces ())
                (CCList.map (fun { Terrat_dirspace.dir; workspace = _ } -> dir) dirspaces)
                (CCList.map (fun { Terrat_dirspace.dir = _; workspace } -> workspace) dirspaces)
                repo_id
                pull_number)
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_dirspace_outputs ~request_id db pull_request dirspaces =
    let open Abb.Future.Infix_monad in
    let run =
      let open Abbs_fc.Infix_result_monad in
      Metrics.Psql_query_time.time
        (Metrics.psql_query_time "select_pull_request_core_ids")
        (fun () ->
          Pgsql_io.Prepared_stmt.fetch
            db
            (Sql.select_pull_request_core_ids ())
            ~f:CCPair.make
            (CCInt64.of_int @@ Api.Repo.id @@ Api.Pull_request.repo pull_request)
            (CCInt64.of_int @@ Api.Pull_request.id pull_request))
      >>= function
      | [] -> Abbs_fc.return_ok []
      | (repo, pull_request) :: _ ->
          Metrics.Psql_query_time.time (Metrics.psql_query_time "select_output_baseline") (fun () ->
              Abbs_fc.List_result.filter_map
                ~f:(fun dirspace ->
                  Terrat_output_baseline.outputs db ~repo ~pull_request ~dirspace
                  >>| CCOption.map (CCPair.make dirspace))
                dirspaces)
    in
    run
    >>= function
    | Ok outputs -> Abbs_fc.return_ok outputs
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_applied_dirspaces ~request_id db pull_request =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "select_dirspace_applies_for_pull_request")
      (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_dirspace_applies_for_pull_request
          ~f:(fun dir workspace -> { Terrat_dirspace.dir; workspace })
          (CCInt64.of_int @@ Api.Repo.id @@ Api.Pull_request.repo pull_request)
          (CCInt64.of_int @@ Api.Pull_request.id pull_request))
    >>= function
    | Ok dirspaces -> Abbs_fc.return_ok dirspaces
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_applied_dirspaces_for_context ~request_id db context =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "select_dirspace_applies_for_context")
      (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_dirspace_applies_for_context
          ~f:(fun dir workspace -> { Terrat_dirspace.dir; workspace })
          context)
    >>= function
    | Ok dirspaces -> Abbs_fc.return_ok dirspaces
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_dirspaces_without_valid_plans
      ~request_id
      ~base_ref
      ~branch_ref
      ~stategraph_parallel_apply_dirspaces
      db
      pull_request
      dirspaces =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "select_dirspaces_without_valid_plans")
      (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          ~f:(fun dir workspace reason pull_number ->
            let module Mp = Terrat_vcs_provider2.Missing_plan in
            let reason =
              match (reason, pull_number) with
              | "invalidated", Some pull_number ->
                  Mp.Invalidated_by_pull_request (CCInt64.to_int pull_number)
              | "last_run_failed", _ -> Mp.Last_run_failed
              (* An explicit arm above the wildcard: a reason that fell through
                 to [Never_planned] silently drops out of the gate, which is
                 the failure this match exists to prevent. *)
              | "plan_in_progress", _ -> Mp.Plan_in_progress
              (* [never_planned], and [invalidated] with no pull number to name,
                 which the query should not produce but which must not be a
                 crash if it ever does. *)
              | _, _ -> Mp.Never_planned
            in
            { Mp.dirspace = Terrat_change.Dirspace.{ dir; workspace }; reason })
          Sql.select_dirspaces_without_valid_plans
          (CCInt64.of_int @@ Api.Repo.id @@ Api.Pull_request.repo pull_request)
          (CCInt64.of_int @@ Api.Pull_request.id pull_request)
          (CCList.map (fun { Terrat_change.Dirspace.dir; _ } -> dir) dirspaces)
          (CCList.map (fun { Terrat_change.Dirspace.workspace; _ } -> workspace) dirspaces)
          base_ref
          branch_ref
          (CCList.map
             (fun { Terrat_change.Dirspace.dir; _ } -> dir)
             stategraph_parallel_apply_dirspaces)
          (CCList.map
             (fun { Terrat_change.Dirspace.workspace; _ } -> workspace)
             stategraph_parallel_apply_dirspaces))
    >>= function
    | Ok _ as ret -> Abb.Future.return ret
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_conflicting_work_manifests_in_repo ~request_id db pull_request dirspaces op =
    let run_type =
      match op with
      | `Plan -> Terrat_work_manifest3.Step.Plan
      | `Apply -> Terrat_work_manifest3.Step.Apply
    in
    let dirs = CCList.map (fun Terrat_change.Dirspace.{ dir; _ } -> dir) dirspaces in
    let workspaces =
      CCList.map (fun Terrat_change.Dirspace.{ workspace; _ } -> workspace) dirspaces
    in
    let run =
      let open Abbs_fc.Infix_result_monad in
      Metrics.Psql_query_time.time
        (Metrics.psql_query_time "update_abort_duplicate_work_manifests")
        (fun () ->
          Pgsql_io.Prepared_stmt.fetch
            db
            (Sql.update_abort_duplicate_work_manifests ())
            ~f:CCFun.id
            (CCInt64.of_int @@ Api.Repo.id @@ Api.Pull_request.repo pull_request)
            (CCInt64.of_int @@ Api.Pull_request.id pull_request)
            run_type
            dirs
            workspaces)
      >>= fun ids ->
      CCList.iter
        (fun id -> Logs.info (fun m -> m "%s : ABORTED_WORK_MANIFEST : %a" request_id Uuidm.pp id))
        ids;
      Metrics.Psql_query_time.time
        (Metrics.psql_query_time "select_conflicting_work_manifests_in_repo")
        (fun () ->
          Pgsql_io.Prepared_stmt.fetch
            db
            (Sql.select_conflicting_work_manifests_in_repo ())
            ~f:(fun id maybe_stale -> (id, maybe_stale))
            (CCInt64.of_int @@ Api.Repo.id @@ Api.Pull_request.repo pull_request)
            (CCInt64.of_int @@ Api.Pull_request.id pull_request)
            run_type
            dirs
            workspaces)
      >>= fun ids ->
      match
        CCList.partition_filter_map
          (function
            | id, true -> `Right id
            | id, false -> `Left id)
          ids
      with
      | (_ :: _ as conflicting), _ ->
          Abbs_fc.List_result.map ~f:(query_work_manifest ~request_id db) conflicting
          >>| fun wms ->
          Some
            (Terrat_vcs_provider2.Conflicting_work_manifests.Conflicting
               (CCList.filter_map CCFun.id wms))
      | _, (_ :: _ as maybe_stale) ->
          Abbs_fc.List_result.map ~f:(query_work_manifest ~request_id db) maybe_stale
          >>| fun wms ->
          Some
            (Terrat_vcs_provider2.Conflicting_work_manifests.Maybe_stale
               (CCList.filter_map CCFun.id wms))
      | _, _ -> Abbs_fc.return_ok None
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok wms -> Abbs_fc.return_ok wms
    | Error `Error -> Abbs_fc.return_err `Error
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_conflicting_work_manifests_in_repo_for_context
      ~request_id
      ~job_id
      ~start_timeout
      ~changed_dirspaces
      ~stategraph_parallel_apply_dirspaces
      db
      context
      dirspaces
      op =
    let start_timeout_sec = CCInt32.of_int (Duration.to_sec start_timeout) in
    let run_type =
      match op with
      | `Plan -> Terrat_work_manifest3.Step.Plan
      | `Apply -> Terrat_work_manifest3.Step.Apply
    in
    let dirs = CCList.map (fun Terrat_change.Dirspace.{ dir; _ } -> dir) dirspaces in
    let workspaces =
      CCList.map (fun Terrat_change.Dirspace.{ workspace; _ } -> workspace) dirspaces
    in
    let parallel_dirs =
      CCList.map (fun Terrat_change.Dirspace.{ dir; _ } -> dir) stategraph_parallel_apply_dirspaces
    in
    let parallel_workspaces =
      CCList.map
        (fun Terrat_change.Dirspace.{ workspace; _ } -> workspace)
        stategraph_parallel_apply_dirspaces
    in
    let changed_dirs =
      CCList.map (fun Terrat_change.Dirspace.{ dir; _ } -> dir) changed_dirspaces
    in
    let changed_workspaces =
      CCList.map (fun Terrat_change.Dirspace.{ workspace; _ } -> workspace) changed_dirspaces
    in
    let run =
      let open Abbs_fc.Infix_result_monad in
      Metrics.Psql_query_time.time
        (Metrics.psql_query_time "update_abort_duplicate_work_manifests_for_context")
        (fun () ->
          Pgsql_io.Prepared_stmt.fetch
            db
            (Sql.update_abort_duplicate_work_manifests_for_context ())
            ~f:CCFun.id
            context
            run_type
            dirs
            workspaces
            job_id
            changed_dirs
            changed_workspaces
            start_timeout_sec)
      >>= fun ids ->
      CCList.iter
        (fun id -> Logs.info (fun m -> m "%s : ABORTED_WORK_MANIFEST : %a" request_id Uuidm.pp id))
        ids;
      Metrics.Psql_query_time.time
        (Metrics.psql_query_time "select_conflicting_work_manifests_in_repo_for_context")
        (fun () ->
          Pgsql_io.Prepared_stmt.fetch
            db
            (Sql.select_conflicting_work_manifests_in_repo_for_context ())
            ~f:(fun id maybe_stale -> (id, maybe_stale))
            context
            run_type
            dirs
            workspaces
            parallel_dirs
            parallel_workspaces
            job_id
            start_timeout_sec)
      >>= fun ids ->
      match
        CCList.partition_filter_map
          (function
            | id, true -> `Right id
            | id, false -> `Left id)
          ids
      with
      | (_ :: _ as conflicting), _ ->
          Abbs_fc.List_result.map ~f:(query_work_manifest ~request_id db) conflicting
          >>| fun wms ->
          Some
            (Terrat_vcs_provider2.Conflicting_work_manifests.Conflicting
               (CCList.filter_map CCFun.id wms))
      | _, (_ :: _ as maybe_stale) ->
          Abbs_fc.List_result.map ~f:(query_work_manifest ~request_id db) maybe_stale
          >>| fun wms ->
          Some
            (Terrat_vcs_provider2.Conflicting_work_manifests.Maybe_stale
               (CCList.filter_map CCFun.id wms))
      | _, _ -> Abbs_fc.return_ok None
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok wms -> Abbs_fc.return_ok wms
    | Error `Error -> Abbs_fc.return_err `Error
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err err

  let query_blocking_work_manifests_in_repo_for_context
      ~request_id
      ~job_id
      db
      context
      dirspaces
      ~stategraph_parallel_apply_dirspaces =
    let dirs = CCList.map (fun Terrat_change.Dirspace.{ dir; _ } -> dir) dirspaces in
    let workspaces =
      CCList.map (fun Terrat_change.Dirspace.{ workspace; _ } -> workspace) dirspaces
    in
    let parallel_dirs =
      CCList.map (fun Terrat_change.Dirspace.{ dir; _ } -> dir) stategraph_parallel_apply_dirspaces
    in
    let parallel_workspaces =
      CCList.map
        (fun Terrat_change.Dirspace.{ workspace; _ } -> workspace)
        stategraph_parallel_apply_dirspaces
    in
    let run =
      let open Abbs_fc.Infix_result_monad in
      Metrics.Psql_query_time.time
        (Metrics.psql_query_time "select_blocking_work_manifests_in_repo_for_context")
        (fun () ->
          Pgsql_io.Prepared_stmt.fetch
            db
            (Sql.select_blocking_work_manifests_in_repo_for_context ())
            ~f:CCFun.id
            context
            dirs
            workspaces
            parallel_dirs
            parallel_workspaces
            job_id)
      >>= fun ids ->
      Abbs_fc.List_result.map ~f:(query_work_manifest ~request_id db) ids
      >>| fun wms -> CCList.filter_map CCFun.id wms
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok wms -> Abbs_fc.return_ok wms
    | Error `Error -> Abbs_fc.return_err `Error
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_dirspaces_owned_by_other_pull_requests
      ~request_id
      db
      pull_request
      dirspaces
      ~stategraph_parallel_apply_dirspaces =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "select_dirspaces_owned_by_other_pull_requests")
      (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          (Sql.select_dirspaces_owned_by_other_pull_requests ())
          ~f:(fun
              dir
              workspace
              base_branch
              branch
              base_hash
              hash
              merged_hash
              merged_at
              pull_number
              state
              title
              user
            ->
            ( Terrat_change.Dirspace.{ dir; workspace },
              Api.Pull_request.make
                ~base_branch_name:(Api.Ref.of_string base_branch)
                ~base_ref:(Api.Ref.of_string base_hash)
                ~branch_name:(Api.Ref.of_string branch)
                ~branch_ref:(Api.Ref.of_string hash)
                ~diff:()
                ~draft:false
                ~id:(CCInt64.to_int pull_number)
                ~provisional_merge_ref:None
                ~repo:(Api.Pull_request.repo pull_request)
                ~state:
                  (match (state, merged_hash, merged_at) with
                  | "open", _, _ -> Terrat_pull_request.State.Open
                  | "closed", _, _ -> Terrat_pull_request.State.Closed
                  | "merged", Some merged_hash, Some merged_at ->
                      Terrat_pull_request.State.(Merged Merged.{ merged_hash; merged_at })
                  | _ -> assert false)
                ~title
                ~user
                () ))
          (CCInt64.of_int @@ Api.Repo.id @@ Api.Pull_request.repo pull_request)
          (CCInt64.of_int @@ Api.Pull_request.id pull_request)
          (CCList.map (fun { Terrat_change.Dirspace.dir; _ } -> dir) dirspaces)
          (CCList.map (fun { Terrat_change.Dirspace.workspace; _ } -> workspace) dirspaces)
          (CCList.map
             (fun { Terrat_change.Dirspace.dir; _ } -> dir)
             stategraph_parallel_apply_dirspaces)
          (CCList.map
             (fun { Terrat_change.Dirspace.workspace; _ } -> workspace)
             stategraph_parallel_apply_dirspaces))
    >>= function
    | Ok _ as res -> Abb.Future.return res
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_parallel_apply_transactions ~request_id db pull_request dirspaces =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "select_parallel_apply_transactions")
      (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          (Sql.select_parallel_apply_transactions ())
          ~f:(fun
              dir
              workspace
              installation
              plan
              other_pull_number
              other_work_manifest
              other_plan
              other_applied
            ->
            let module Pat = Terrat_vcs_provider2.Parallel_apply_tx in
            let module Sp = Terrat_vcs_provider2.Stategraph_plan in
            (* The transactions are read out of the stored plans; a plan that names none is as a
               plan that is gone. *)
            CCOption.map
              (fun tx ->
                {
                  Pat.dirspace = Terrat_change.Dirspace.{ dir; workspace };
                  installation;
                  tx;
                  other =
                    (match
                       ( other_pull_number,
                         other_work_manifest,
                         CCOption.flat_map Sp.tx_id other_plan,
                         other_applied )
                     with
                    | Some pull_number, Some work_manifest, Some tx, Some applied ->
                        Some
                          {
                            Pat.Other.pull_number = CCInt64.to_int pull_number;
                            work_manifest;
                            tx;
                            state =
                              (if applied then Pat.Other.State.Applied else Pat.Other.State.Applying);
                          }
                    | _ -> None);
                })
              (Sp.tx_id plan))
          (CCInt64.of_int @@ Api.Repo.id @@ Api.Pull_request.repo pull_request)
          (CCInt64.of_int @@ Api.Pull_request.id pull_request)
          (CCList.map (fun { Terrat_change.Dirspace.dir; _ } -> dir) dirspaces)
          (CCList.map (fun { Terrat_change.Dirspace.workspace; _ } -> workspace) dirspaces))
    >>= function
    | Ok rows -> Abbs_fc.return_ok (CCList.filter_map CCFun.id rows)
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_pull_request_core_id ~request_id db repo pull_request_id =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "select_pull_request_core_id") (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          (Sql.select_pull_request_core_id ())
          ~f:CCFun.id
          (CCInt64.of_int @@ Api.Repo.id repo)
          (CCInt64.of_int pull_request_id))
    >>= function
    | Ok rows -> Abbs_fc.return_ok (CCList.head_opt rows)
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_releasable_stategraph_hold ~request_id db work_manifest_id =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "select_releasable_stategraph_hold")
      (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          (Sql.select_releasable_stategraph_hold ())
          ~f:CCFun.id
          work_manifest_id)
    >>= function
    | Ok rows -> Abbs_fc.return_ok (CCList.head_opt rows)
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_missing_drift_scheduled_runs ~request_id db =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "select_missing_drift_scheduled_runs")
      (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          (Sql.select_missing_drift_scheduled_runs ())
          ~f:(fun
              drift_name
              installation_id
              repository_id
              owner
              name
              reconcile
              restart_on_change
              tag_query
              window_start
              window_end
              branch
            ->
            ( drift_name,
              Api.Account.make @@ CCInt64.to_int installation_id,
              Api.Repo.make ~id:(CCInt64.to_int repository_id) ~owner ~name (),
              reconcile,
              restart_on_change,
              CCOption.get_or ~default:Terrat_tag_query.any tag_query,
              CCOption.map2
                (fun window_start window_end -> (window_start, window_end))
                window_start
                window_end,
              branch )))
    >>= function
    | Ok _ as ret -> Abb.Future.return ret
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : DRIFT : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let cleanup_repo_configs ~request_id db =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "cleanup_repo_configs") (fun () ->
        Pgsql_io.Prepared_stmt.execute db Sql.cleanup_repo_configs)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let cleanup_flow_states ~request_id db =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "delete_stale_flow_states") (fun () ->
        Pgsql_io.Prepared_stmt.execute db (Sql.delete_stale_flow_states ()))
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s: ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let cleanup_plans ~request_id db =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "delete_old_plans") (fun () ->
        Pgsql_io.Prepared_stmt.fetch db Sql.delete_old_plans ~f:CCFun.id)
    >>= function
    | Ok [] -> assert false
    | Ok (count :: _) ->
        Logs.info (fun m -> m "%s : PLAN_CLEANUP : %d" request_id (Int32.to_int count));
        Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let cleanup_stale_work_manifests ~request_id db =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "abort_stale_work_manifests") (fun () ->
        Pgsql_io.Prepared_stmt.fetch db Sql.abort_stale_work_manifests ~f:CCFun.id)
    >>= function
    | Ok ids ->
        CCList.iter
          (fun id ->
            Logs.info (fun m -> m "%s : ABORTED_WORK_MANIFEST : %a" request_id Uuidm.pp id))
          ids;
        Logs.info (fun m ->
            m "%s : STALE_WORK_MANIFEST_CLEANUP : %d" request_id (CCList.length ids));
        Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let unlock' db repo = function
    | Unlock_id.Pull_request pull_request_id ->
        Metrics.Psql_query_time.time
          (Metrics.psql_query_time "insert_pull_request_unlock")
          (fun () ->
            Pgsql_io.Prepared_stmt.execute
              db
              (Sql.insert_pull_request_unlock ())
              (CCInt64.of_int @@ Api.Repo.id repo)
              (CCInt64.of_int pull_request_id))
    | Unlock_id.Drift ->
        Metrics.Psql_query_time.time (Metrics.psql_query_time "insert_drift_unlock") (fun () ->
            Pgsql_io.Prepared_stmt.execute
              db
              (Sql.insert_drift_unlock ())
              (CCInt64.of_int @@ Api.Repo.id repo))

  let unlock ~request_id db repo unlock_id =
    let open Abb.Future.Infix_monad in
    unlock' db repo unlock_id
    >>= function
    | Ok _ as ret -> Abb.Future.return ret
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s: ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
    | Error (#Pgsql_pool.err as err) ->
        Logs.err (fun m -> m "%s: ERROR : %a" request_id Pgsql_pool.pp_err err);
        Abbs_fc.return_err `Error

  let query_plan ~request_id db work_manifest_id dirspace =
    let run =
      let open Abbs_fc.Infix_result_monad in
      Metrics.Psql_query_time.time (Metrics.psql_query_time "select_recent_plan") (fun () ->
          Pgsql_io.Prepared_stmt.fetch
            db
            Sql.select_recent_plan
            ~f:CCFun.id
            work_manifest_id
            dirspace.Terrat_dirspace.dir
            dirspace.Terrat_dirspace.workspace)
      >>= function
      | [] -> Abbs_fc.return_ok None
      | data :: _ when CCOption.is_some (Terrat_vcs_provider2.Stategraph_plan.tx_id data) ->
          (* A plan of the Stategraph engine stays stored once applied: it names the transaction
             the apply commits, which the checks of later applies of other pull requests ask
             Stategraph about (select_parallel_apply_transactions.sql).  The cleanup of old plans
             deletes it in its time. *)
          Abbs_fc.return_ok (Some data)
      | data :: _ ->
          Metrics.Psql_query_time.time (Metrics.psql_query_time "delete_plan") (fun () ->
              Pgsql_io.Prepared_stmt.execute
                db
                (Sql.delete_plan ())
                work_manifest_id
                dirspace.Terrat_dirspace.dir
                dirspace.Terrat_dirspace.workspace)
          >>| fun () -> Some data
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok _ as ret -> Abb.Future.return ret
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let store_plan ~request_id db work_manifest_id dirspace data has_changes =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "upsert_plan") (fun () ->
        Pgsql_io.Prepared_stmt.execute
          db
          Sql.upsert_plan
          work_manifest_id
          dirspace.Terrat_dirspace.dir
          dirspace.Terrat_dirspace.workspace
          data
          has_changes)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let store_branch_hash ~request_id ~branch_name ~branch_ref repo db =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "store_branch_hash") (fun () ->
        Pgsql_io.Prepared_stmt.execute db Sql.upsert_branch_hash repo branch_name branch_ref)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_repo_by_id ~request_id db installation_id repo_id =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "select_repo_by_id") (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          (Sql.select_repo_by_id ())
          ~f:(fun id owner name -> Api.Repo.make ~id:(Int64.to_int id) ~owner ~name ())
          (CCInt64.of_int repo_id)
          (CCInt64.of_int installation_id))
    >>= function
    | Ok (repo :: _) -> Abbs_fc.return_ok (Some repo)
    | Ok [] -> Abbs_fc.return_ok None
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let delete_repo ~request_id db installation_id repo_id =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "delete_repo") (fun () ->
        Pgsql_io.Prepared_stmt.execute db (Sql.delete_repo ()) repo_id installation_id)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
end

module Apply_requirements = struct
  module Result = struct
    type result = {
      apply_after_merge : bool option;
      approved : bool option;
      approved_reviews : Terrat_pull_request_review.t list;
      missing_reviews : Terrat_base_repo_config_v1.Access_control.Match.t list;
      missing_any_of_count : int;
      any_of_count : int;
      any_of : Terrat_base_repo_config_v1.Access_control.Match.t list;
      match_ : Terrat_change_match3.Dirspace_config.t;
      merge_conflicts : bool option;
      passed : bool option;
      ready_for_review : bool option;
      status_checks : bool option;
      status_checks_failed : Terrat_commit_check.t list;
    }

    type t = result list

    let passed t = CCList.for_all (fun { passed; _ } -> CCOption.get_or ~default:false passed) t

    let approved_reviews t =
      CCList.flatten (CCList.map (fun { approved_reviews; _ } -> approved_reviews) t)
  end

  (* Order matters here.  Roles closer to the beginning of the search are more
         powerful than those closer to the end *)
  let repo_permission_levels =
    [
      ("admin", "admin");
      ("maintain", "maintain");
      ("write", "write");
      ("triage", "triage");
      ("read", "read");
    ]

  let match_query ~request_id client repo user =
    let module M = Terrat_base_repo_config_v1.Access_control.Match in
    function
    | M.User value -> Abbs_fc.return_ok (CCString.equal value @@ Api.User.to_string user)
    | M.Team value -> (
        let open Abb.Future.Infix_monad in
        Api.is_member_of_team ~request_id ~team:value ~user repo client
        >>= function
        | Ok res -> Abbs_fc.return_ok res
        | Error _ -> Abbs_fc.return_err `Error)
    | M.Role value -> (
        let open Abb.Future.Infix_monad in
        match CCList.find_idx CCFun.(fst %> CCString.equal value) repo_permission_levels with
        | Some (idx, _) -> (
            Api.get_repo_role ~request_id repo user client
            >>= function
            | Ok (Some role) -> (
                match CCList.find_idx CCFun.(snd %> CCString.equal role) repo_permission_levels with
                | Some (idx_role, _) ->
                    (* Test if their actual role has an index less than or
                           equal to the index of the role in the query. *)
                    Abbs_fc.return_ok (idx_role <= idx)
                | None -> Abbs_fc.return_ok false)
            | Ok None -> Abbs_fc.return_ok false
            | Error _ -> Abbs_fc.return_err `Error)
        (* The role named in the access control query is not one this VCS
           defines, which is a mistake in the repo config.  It used to raise,
           turning a config typo into a 500 with a backtrace.  Report it as an
           error instead, and name the offending role so it is diagnosable.

           This should really surface as `Invalid_query so the user is told
           which role is wrong, and the renderers already handle that message.
           Doing so means widening Terrat_access_control2.query_err and
           Terrat_vcs_provider2.access_control_query_err past [`Error], which
           ripples into the evaluator and every provider; each of those sites
           needs a deliberate decision about how an unevaluatable policy should
           behave, so it is left as follow-up rather than done here. *)
        | None ->
            Logs.err (fun m -> m "%s : ACCESS_CONTROL : UNKNOWN_ROLE : role=%s" request_id value);
            Abbs_fc.return_err `Error)
    | M.Any -> Abbs_fc.return_ok true

  let compute_approved
      ~request_id
      client
      repo
      approved
      approved_reviews
      requested_reviews
      review_decision =
    let module Match_set = CCSet.Make (Terrat_base_repo_config_v1.Access_control.Match) in
    let module Match_map = CCMap.Make (Terrat_base_repo_config_v1.Access_control.Match) in
    let open Abbs_fc.Infix_result_monad in
    let module Tprr = Terrat_pull_request_review in
    let module Ac = Terrat_base_repo_config_v1.Apply_requirements.Approved in
    let { Ac.all_of; any_of; any_of_count; enabled = _; require_completed_reviews } = approved in
    let combined_queries = Match_set.(to_list (of_list (all_of @ any_of))) in
    Abbs_fc.List_result.fold_left
      ~init:Match_map.empty
      ~f:(fun acc query ->
        Abbs_fc.List_result.filter_map
          ~f:(function
            | { Tprr.user = Some user; _ } -> (
                let user = Api.User.make user in
                match_query ~request_id client repo user query
                >>| function
                | true -> Some user
                | false -> None)
            | _ -> Abbs_fc.return_ok None)
          approved_reviews
        >>| fun matching_reviews ->
        (* [query] is something like "user:foo" or "team:bar" and
           [approved_reviews] are the list of reviews for this PR.
           [matching_reviews] are the users that match this query. *)
        CCList.fold_left (fun acc user -> Match_map.add_to_list query user acc) acc matching_reviews)
      combined_queries
    >>| fun matching_reviews ->
    (* [matching_reviews] is a map from a query to those users that approved and
       match that query. *)
    let all_of_results, all_of_missing =
      CCList.partition (CCFun.flip Match_map.mem matching_reviews) all_of
    in
    let any_of_results =
      CCList.flatten (CCList.filter_map (CCFun.flip Match_map.find_opt matching_reviews) any_of)
    in
    let all_of_passed = CCList.length all_of_results = CCList.length all_of in
    let missing_any_of =
      CCInt.max
        0
        (if CCList.is_empty any_of then any_of_count - CCList.length approved_reviews
         else any_of_count - CCList.length any_of_results)
    in
    let any_of_passed = missing_any_of = 0 in
    (* GitHub's [reviewDecision] already accounts for CODEOWNERS, including that
       an approval from any one owner of a path satisfies that path.  Prefer it
       over the requested reviewers, which only say who has an outstanding
       request and so keep reporting a second owner as missing long after
       GitHub considers the pull request approved.  [reviewDecision] is [None]
       when the target branch requires no reviews at all, in which case there is
       no verdict to defer to and the requested reviewers are all we have. *)
    let required_reviews_passed =
      let module D = Terrat_pull_request_review.Decision in
      (not require_completed_reviews)
      ||
      match review_decision with
      | Some D.Approved -> true
      | Some (D.Changes_requested | D.Review_required) -> false
      | None -> CCList.is_empty requested_reviews
    in
    let missing_reviews =
      all_of_missing
      @ if require_completed_reviews && not required_reviews_passed then requested_reviews else []
    in
    let matches_to_string matches =
      CCString.concat
        ","
        (CCList.map Terrat_base_repo_config_v1.Access_control.Match.to_string matches)
    in
    Logs.info (fun m ->
        m
          "%s : COMPUTE_APPROVED : all_of_passed=%s : any_of_passed=%s : \
           require_completed_reviews=%s : review_decision=%s : required_reviews_passed=%s : \
           approvers=%s : requested_reviews=%s : missing_reviews=%s"
          request_id
          (Bool.to_string all_of_passed)
          (Bool.to_string any_of_passed)
          (Bool.to_string require_completed_reviews)
          (CCOption.map_or ~default:"none" Terrat_pull_request_review.Decision.show review_decision)
          (Bool.to_string required_reviews_passed)
          (CCString.concat "," (CCList.filter_map (fun { Tprr.user; _ } -> user) approved_reviews))
          (matches_to_string requested_reviews)
          (matches_to_string missing_reviews));
    (* Considered approved if all "all_of" passes and any "any_of" passes OR
         "all of" and "any of" are empty and the approvals is more than count *)
    ( all_of_passed && any_of_passed && required_reviews_passed,
      missing_reviews,
      missing_any_of,
      any_of_count )

  let eval ~request_id _config _user client repo_config pull_request dirspace_configs =
    let max_parallel = 20 in
    let module R = Terrat_base_repo_config_v1 in
    let module Ar = R.Apply_requirements in
    let module Abc = Ar.Check in
    let module Afm = Ar.Apply_after_merge in
    let module Mc = Ar.Merge_conflicts in
    let module Sc = Ar.Status_checks in
    let open Abbs_fc.Infix_result_monad in
    let log_time ?m request_id name t =
      Logs.info (fun m -> m "%s : %s : %f" request_id name t);
      match m with
      | Some m -> Metrics.Time_histogram.observe m t
      | None -> ()
    in
    (* Terrateam's own checks are not what the status_checks apply requirement waits on -- it would
       wait on itself.  The two hook checks are no longer created, but a pull request opened before
       they went away can still carry one, and it would sit queued for ever, so they stay in the
       list. *)
    let filter_relevant_commit_checks ignore_matching_pats ignore_matching commit_checks =
      CCList.filter
        (fun Terrat_commit_check.{ title; _ } ->
          not
            (CCString.equal "terrateam apply" title
            || CCString.prefix ~pre:"terrateam apply:" title
            || CCString.prefix ~pre:"terrateam plan:" title
            || CCList.mem
                 ~eq:CCString.equal
                 title
                 [
                   "terrateam apply post-hooks";
                   "terrateam apply pre-hooks";
                   "terrateam plan post-hooks";
                   "terrateam plan pre-hooks";
                 ]
            || CCList.exists CCFun.(Lua_pattern.find title %> CCOption.is_some) ignore_matching_pats
            || CCList.exists (CCString.equal title) ignore_matching))
        commit_checks
    in
    let { Ar.checks; _ } = R.apply_requirements repo_config in
    (* Only worth an extra API call if some check actually asks for it.  A closed or merged pull
       request has no verdict to give -- the VCS answers "unknown" for ever -- and [passed] does
       not use one, so do not ask. *)
    let requires_merge_result =
      (match Api.Pull_request.state pull_request with
        | Terrat_pull_request.State.Open -> true
        | Terrat_pull_request.State.Closed | Terrat_pull_request.State.Merged _ -> false)
      && CCList.exists (fun { Abc.merge_conflicts = { Mc.enabled; _ }; _ } -> enabled) checks
    in
    let requires_review_decision =
      CCList.exists
        (fun { Abc.approved = { Ar.Approved.enabled; require_completed_reviews; _ }; _ } ->
          enabled && require_completed_reviews)
        checks
    in
    Abbs_fc.Infix_result_app.(
      (fun reviews commit_checks requested_reviews review_decision mergeable ->
        (reviews, commit_checks, requested_reviews, review_decision, mergeable))
      <$> Abbs_time_it.run (log_time request_id "FETCH_APPROVED_TIME") (fun () ->
          Api.fetch_pull_request_reviews
            ~request_id
            (Api.Pull_request.repo pull_request)
            (Api.Pull_request.id pull_request)
            client)
      <*> Abbs_time_it.run (log_time request_id "FETCH_COMMIT_CHECKS_TIME") (fun () ->
          Api.fetch_commit_checks
            ~request_id
            client
            (Api.Pull_request.repo pull_request)
            (Api.Pull_request.branch_ref pull_request))
      <*> Abbs_time_it.run (log_time request_id "FETCH_REQUESTED_REVIEWS") (fun () ->
          Api.fetch_pull_request_requested_reviews
            ~request_id
            (Api.Pull_request.repo pull_request)
            (Api.Pull_request.id pull_request)
            client)
      <*> Abbs_time_it.run (log_time request_id "FETCH_REVIEW_DECISION") (fun () ->
          if requires_review_decision then
            Api.fetch_pull_request_review_decision
              ~request_id
              (Api.Pull_request.repo pull_request)
              (Api.Pull_request.id pull_request)
              client
          else Abbs_fc.return_ok None)
      <*> Abbs_time_it.run (log_time request_id "FETCH_MERGEABLE_TIME") (fun () ->
          if requires_merge_result then
            Api.fetch_pull_request_mergeable
              ~request_id
              (Api.Pull_request.repo pull_request)
              (Api.Pull_request.id pull_request)
              client
          else Abbs_fc.return_ok None))
    >>= fun (reviews, commit_checks, requested_reviews, review_decision, mergeable) ->
    let approved_reviews =
      CCList.filter
        (function
          | Terrat_pull_request_review.{ status = Status.Approved; _ } -> true
          | _ -> false)
        reviews
    in
    let merge_result = CCOption.get_or ~default:false mergeable in
    if requires_merge_result && CCOption.is_none mergeable then
      Logs.info (fun m -> m "%s : MERGEABLE_NONE" request_id);
    let open Abb.Future.Infix_monad in
    Abbs_fc.List_result.map
      ~f:(fun chunk ->
        Abbs_fc.List_result.map
          ~f:(fun ({ Terrat_change_match3.Dirspace_config.tags; dirspace; _ } as match_) ->
            let open Abbs_fc.Infix_result_monad in
            Logs.info (fun m ->
                m
                  "%s : CHECK_APPLY_REQUIREMENTS : dir=%s : workspace=%s"
                  request_id
                  dirspace.Terrat_dirspace.dir
                  dirspace.Terrat_dirspace.workspace);
            match
              CCList.find_opt
                (fun { Abc.tag_query; _ } ->
                  let ctx = Terrat_tag_query.Ctx.make ~dirspace () in
                  Terrat_tag_query.match_ ~ctx ~tag_set:tags tag_query)
                checks
            with
            | Some
                {
                  Abc.tag_query;
                  apply_after_merge;
                  merge_conflicts;
                  status_checks;
                  approved;
                  require_ready_for_review_pr;
                } ->
                compute_approved
                  ~request_id
                  client
                  (Api.Pull_request.repo pull_request)
                  approved
                  approved_reviews
                  requested_reviews
                  review_decision
                >>| fun (approved_result, missing_reviews, missing_any_of_count, any_of_count) ->
                let module Ac = Terrat_base_repo_config_v1.Apply_requirements.Approved in
                let { Ac.any_of; _ } = approved in
                let ignore_matching = status_checks.Sc.ignore_matching in
                (* Convert all patterns and ignore those that don't compile.  This eats
                     errors.

                     TODO: Improve handling errors here *)
                let ignore_matching_pats =
                  CCList.filter_map Lua_pattern.of_string ignore_matching
                in
                (* Relevant checks exclude our terrateam checks, and also exclude any
                     ignored patterns.  We check both if a pattern matches OR if there is an
                     exact match with the string.  This is because someone might put in an
                     invalid pattern (because secretly we are using Lua patterns underneath
                     which have a slightly different syntax) *)
                let relevant_commit_checks =
                  filter_relevant_commit_checks ignore_matching_pats ignore_matching commit_checks
                in
                let failed_commit_checks =
                  CCList.filter
                    (function
                      | Terrat_commit_check.{ status = Status.Completed; _ } -> false
                      | _ -> true)
                    relevant_commit_checks
                in
                CCList.iter
                  (fun { Terrat_commit_check.title; status; _ } ->
                    Logs.debug (fun m ->
                        m
                          "%s : COMMIT_CHECK : %s : %a"
                          request_id
                          title
                          Terrat_commit_check.Status.pp
                          status))
                  relevant_commit_checks;
                let all_commit_check_success = CCList.is_empty failed_commit_checks in
                let merged =
                  let module St = Terrat_pull_request.State in
                  match Api.Pull_request.state pull_request with
                  | St.Merged _ -> true
                  | St.Open | St.Closed -> false
                in
                let ready_for_review =
                  (not require_ready_for_review_pr)
                  || not (Api.Pull_request.is_draft_pr pull_request)
                in
                let passed =
                  merged
                  || ((not approved.Ac.enabled) || approved_result)
                     && ((not merge_conflicts.Mc.enabled) || merge_result)
                     && ((not status_checks.Sc.enabled) || all_commit_check_success)
                     && (not apply_after_merge.Afm.enabled)
                     && ready_for_review
                in
                let apply_requirements =
                  {
                    Result.passed = Some passed;
                    match_;
                    apply_after_merge =
                      (if apply_after_merge.Afm.enabled then Some merged else None);
                    approved = (if approved.Ac.enabled then Some approved_result else None);
                    merge_conflicts =
                      (if merge_conflicts.Mc.enabled then Some merge_result else None);
                    ready_for_review =
                      (if require_ready_for_review_pr then Some ready_for_review else None);
                    status_checks =
                      (if status_checks.Sc.enabled then Some all_commit_check_success else None);
                    status_checks_failed = failed_commit_checks;
                    approved_reviews;
                    missing_reviews;
                    missing_any_of_count;
                    any_of_count;
                    any_of;
                  }
                in
                Logs.info (fun m ->
                    m
                      "%s : APPLY_REQUIREMENTS_CHECKS : tag_query=%s approved=%s \
                       merge_conflicts=%s status_checks=%s require_ready_for_review=%s"
                      request_id
                      (Terrat_tag_query.to_string tag_query)
                      (Bool.to_string approved.Ac.enabled)
                      (Bool.to_string merge_conflicts.Mc.enabled)
                      (Bool.to_string status_checks.Sc.enabled)
                      (Bool.to_string require_ready_for_review_pr));
                Logs.info (fun m ->
                    m
                      "%s : APPLY_REQUIREMENTS_RESULT : tag_query=%s approved=%s merge_check=%s \
                       commit_check=%s merged=%s ready_for_review=%s passed=%s"
                      request_id
                      (Terrat_tag_query.to_string tag_query)
                      (Bool.to_string approved_result)
                      (Bool.to_string merge_result)
                      (Bool.to_string all_commit_check_success)
                      (Bool.to_string merged)
                      (Bool.to_string ready_for_review)
                      (Bool.to_string passed));
                apply_requirements
            | None ->
                Logs.info (fun m -> m "%s : NO_APPLY_REQUIREMENTS_MATCHED" request_id);
                Abbs_fc.return_ok
                  {
                    Result.passed = None;
                    match_;
                    apply_after_merge = None;
                    approved = None;
                    merge_conflicts = None;
                    ready_for_review = None;
                    status_checks = None;
                    status_checks_failed = [];
                    approved_reviews = [];
                    missing_reviews = [];
                    missing_any_of_count = 0;
                    any_of_count = 0;
                    any_of = [];
                  })
          chunk)
      (CCList.chunks (CCInt.max 1 (CCList.length dirspace_configs / max_parallel)) dirspace_configs)
    >>= function
    | Ok ret -> Abbs_fc.return_ok (CCList.flatten ret)
    | Error (`Error as ret) -> Abbs_fc.return_err ret
end

(* Functor over optional feature caps: [Tier] (no caps) keeps today's behavior
   for the ee binaries; [Tier_capped] clamps whatever tier the installation row
   carries down to the OSS limits and is what the oss binaries link. *)
module Tier_impl (Caps : sig
  val caps : Terrat_tier.t option
end) =
struct
  module Sql = struct
    let tier = CCFun.(Terrat_tier.of_yojson %> CCResult.to_opt)
    let select_tier_sql = Mql_sql.read [%blob "sql/select_tier.sql"]

    let select_tier =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.text
        //
        (* name *)
        Ret.text
        //
        (* tier *)
        Ret.(u json tier)
        /^ select_tier_sql
        /% Var.bigint "installation_id")

    let select_users_this_month_sql = Mql_sql.read [%blob "sql/select_users_this_month.sql"]

    let select_users_this_month =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* user *)
        Ret.text
        //
        (* created_at *)
        Ret.text
        /^ select_users_this_month_sql
        /% Var.bigint "installation_id")

    let select_runs_this_month_sql = Mql_sql.read [%blob "sql/select_runs_this_month.sql"]

    let select_runs_this_month =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* count *)
        Ret.bigint
        /^ select_runs_this_month_sql
        /% Var.bigint "installation_id")
  end

  let check_users_per_month ~request_id user account limit db =
    let open Abbs_fc.Infix_result_monad in
    Pgsql_io.Prepared_stmt.fetch
      db
      Sql.select_users_this_month
      ~f:(fun user created_at -> (user, created_at))
      (CCInt64.of_int @@ Api.Account.id account)
    >>| function
    | [] -> None
    | users -> (
        let user = Api.User.to_string user in
        let all_users = Sln_set.String.dedup_list (user :: CCList.map fst users) in
        (* Allow users that have used the product with-in the existing tier to use it. *)
        let allowed_users = Sln_set.String.of_list @@ CCList.take limit @@ CCList.map fst users in
        Logs.info (fun m ->
            m
              "%s : TIER_CHECK : NUM_USERS_PER_MONTH : all_users=%d : limit=%d"
              request_id
              (CCList.length all_users)
              limit);
        match CCList.length all_users with
        | n when n > limit && not (Sln_set.String.mem user allowed_users) ->
            CCList.iter
              (fun (user, first_run) ->
                Logs.info (fun m ->
                    m "%s : TIER_CHECK : user=%s : first_run=%s" request_id user first_run))
              users;
            Some { Terrat_tier.Check.users = all_users; limit }
        | _ -> None)

  let runs_usage' ~request_id account limit db =
    if limit = CCInt.max_int then Abbs_fc.return_ok None
    else
      let open Abbs_fc.Infix_result_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        Sql.select_runs_this_month
        ~f:CCFun.id
        (CCInt64.of_int @@ Api.Account.id account)
      >>= function
      | [] -> assert false
      | used :: _ ->
          let used = CCInt64.to_int used in
          Logs.info (fun m ->
              m "%s : TIER_CHECK : RUNS_PER_MONTH : used=%d : limit=%d" request_id used limit);
          Abbs_fc.return_ok (Some { Terrat_tier.Check.used; limit })

  let check_runs_per_month ~request_id account limit db =
    let open Abbs_fc.Infix_result_monad in
    runs_usage' ~request_id account limit db
    >>| function
    | Some { Terrat_tier.Check.used; limit } when used >= limit ->
        Some { Terrat_tier.Check.used; limit }
    | Some _ | None -> None

  let runs_usage ~request_id account db =
    let run =
      let open Abbs_fc.Infix_result_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        Sql.select_tier
        ~f:(fun id name tier -> (id, name, tier))
        (CCInt64.of_int @@ Api.Account.id account)
      >>= function
      | [] -> assert false
      | (_, _, tier) :: _ ->
          let tier =
            match Caps.caps with
            | Some caps -> Terrat_tier.clamp ~caps tier
            | None -> tier
          in
          let { Terrat_tier.runs_per_month; _ } = tier in
          runs_usage' ~request_id account runs_per_month db
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok _ as res -> Abb.Future.return res
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let check ~request_id user account db =
    let run =
      let open Abbs_fc.Infix_result_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        Sql.select_tier
        ~f:(fun id name tier -> (id, name, tier))
        (CCInt64.of_int @@ Api.Account.id account)
      >>= function
      | [] -> assert false
      | (tier_id, tier_name, tier) :: _ -> (
          let tier, tier_name =
            match Caps.caps with
            | Some caps -> (Terrat_tier.clamp ~caps tier, "Open Source")
            | None -> (tier, tier_name)
          in
          let { Terrat_tier.num_users_per_month; runs_per_month; _ } = tier in
          Logs.info (fun m -> m "%s : TIER : id=%s : name=%s" request_id tier_id tier_name);
          check_users_per_month ~request_id user account num_users_per_month db
          >>= fun users_check ->
          check_runs_per_month ~request_id account runs_per_month db
          >>| fun runs_check ->
          match (users_check, runs_check) with
          | None, None -> None
          | users_per_month, runs_per_month ->
              Some { Terrat_tier.Check.tier_name; users_per_month; runs_per_month })
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok _ as res -> Abb.Future.return res
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
end

module Tier = Tier_impl (struct
  let caps = None
end)

module Tier_capped = Tier_impl (struct
  let caps = Some Terrat_tier.oss
end)

module Gate = struct
  let add_approval ~request_id:_ ~token:_ ~approver:_ _pull_request _db =
    Abbs_fc.return_err (`Premium_feature_err `Gatekeeping)

  let eval ~request_id:_ _ _ _ _ = Abbs_fc.return_ok []
end

module Comment = struct
  module Result = struct
    module Publisher3 = struct
      module Tcm = Terrat_vcs_github_comment
      module Gcm = Terrat_vcs_comment.Make (Tcm.S)

      (* The state the render read and the plan to publish.  [apply] rebinds the connection, so the
         prepare runs before the publish takes the rows of the result. *)
      type prepared = Tcm.S.t * Gcm.plan

      let prepare
          ~fail_if_set
          request_id
          brand
          account_status
          config
          client
          db
          is_layered_run
          num_remaining_layers
          repo_config
          result
          stale
          pull_request
          synthesized_config
          work_manifest =
        let module R2 = Terrat_api_components.Work_manifest_tf_operation_result2 in
        let open Abb.Future.Infix_monad in
        (* The comment is best effort: if we cannot load the tier's runs usage,
           still publish it, just without the usage warning. *)
        Tier.runs_usage ~request_id work_manifest.Terrat_work_manifest3.account db
        >>= fun tier_runs ->
        let tier_runs = CCResult.get_or ~default:None tier_runs in
        Terrat_broadcast.active ~request_id ~vcs:`Github db
        >>= fun broadcasts ->
        let broadcasts = CCResult.get_or ~default:[] broadcasts in
        let pull_request = Api.Pull_request.set_diff () pull_request in
        let work_manifest = { work_manifest with Terrat_work_manifest3.target = () } in
        let by_scope = By_scope.group result.R2.steps in
        let hooks =
          CCList.filter_map
            (function
              | (Scope.Run _, _) as run -> Some run
              | _ -> None)
            by_scope
        in
        let t =
          {
            Tcm.S.request_id;
            brand;
            account_status;
            tier_runs;
            config;
            client;
            db;
            hooks;
            is_layered_run;
            pull_request;
            num_remaining_layers;
            repo_config;
            result;
            stale;
            broadcasts;
            synthesized_config;
            work_manifest;
            fail_if_set;
          }
        in
        let work_manifest_id = work_manifest.Terrat_work_manifest3.id in
        let els =
          CCList.filter_map
            (function
              | Scope.Dirspace dirspace, steps -> Tcm.S.create_el t ~work_manifest_id dirspace steps
              | Scope.Run _, _ -> None)
            by_scope
        in
        Gcm.prepare t els
        >>= function
        | Ok plan -> Abbs_fc.return_ok (t, plan)
        | Error _ -> Abbs_fc.return_err `Error

      let apply ~db ((t, plan) : prepared) = Gcm.apply { t with Tcm.S.db } plan
    end
  end

  let repo_config_failure ~request_id ~brand ~client ~pull_request ~title err =
    let module Gcm_api = Terrat_vcs_github_comment_publishers.Comment_api in
    (* A bit of a cheap trick here to make it look like a code section in this
         context *)
    let err = "```\n" ^ err ^ "\n```" in
    let kv = Snabela.Kv.(Map.of_list [ ("title", string title); ("msg", string err) ]) in
    Abbs_fc.Result.ignore
    @@ Gcm_api.apply_template_and_publish
         ~request_id
         client
         pull_request
         "REPO_CONFIG_GENERIC_FAILURE"
         (Tmpl.repo_config_generic_failure brand)
         kv

  let repo_config_err ~request_id ~brand ~client ~pull_request ~title:_ err =
    let module Gcm_api = Terrat_vcs_github_comment_publishers.Comment_api in
    match err with
    | `Access_control_ci_config_update_match_parse_err m ->
        let kv = Snabela.Kv.(Map.of_list [ ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_CI_CONFIG_UPDATE_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_access_control_ci_config_update_match_parse_err brand)
             kv
    | `Access_control_file_match_parse_err (path, m) ->
        let kv = Snabela.Kv.(Map.of_list [ ("path", string path); ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_FILE_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_access_control_file_match_parse_err brand)
             kv
    | `Access_control_policy_apply_autoapprove_match_parse_err m ->
        let kv = Snabela.Kv.(Map.of_list [ ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_POLICY_APPLY_AUTOAPPROVE_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_access_control_policy_apply_autoapprove_match_parse_err brand)
             kv
    | `Access_control_policy_apply_force_match_parse_err m ->
        let kv = Snabela.Kv.(Map.of_list [ ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_POLICY_APPLY_FORCE_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_access_control_policy_apply_force_match_parse_err brand)
             kv
    | `Access_control_policy_apply_match_parse_err m ->
        let kv = Snabela.Kv.(Map.of_list [ ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_POLICY_APPLY_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_access_control_policy_apply_match_parse_err brand)
             kv
    | `Access_control_policy_apply_with_superapproval_match_parse_err m ->
        let kv = Snabela.Kv.(Map.of_list [ ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_POLICY_APPLY_WITH_SUPERAPPROVAL_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_access_control_policy_apply_with_superapproval_match_parse_err
                brand)
             kv
    | `Access_control_policy_plan_match_parse_err m ->
        let kv = Snabela.Kv.(Map.of_list [ ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_POLICY_PLAN_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_access_control_policy_plan_match_parse_err brand)
             kv
    | `Access_control_policy_superapproval_match_parse_err m ->
        let kv = Snabela.Kv.(Map.of_list [ ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_POLICY_SUPERAPPROVAL_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_access_control_policy_superapproval_match_parse_err brand)
             kv
    | `Access_control_policy_tag_query_err (q, err) ->
        let kv = Snabela.Kv.(Map.of_list [ ("query", string q); ("error", string err) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_POLICY_TAG_QUERY_ERR"
             (Tmpl.repo_config_err_access_control_policy_tag_query_err brand)
             kv
    | `Access_control_terrateam_config_update_match_parse_err m ->
        let kv = Snabela.Kv.(Map.of_list [ ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_TERRATEAM_CONFIG_UPDATE_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_access_control_terrateam_config_update_match_parse_err brand)
             kv
    | `Access_control_unlock_match_parse_err m ->
        let kv = Snabela.Kv.(Map.of_list [ ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_UNLOCK_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_access_control_unlock_match_parse_err brand)
             kv
    | `Apply_requirements_approved_all_of_match_parse_err m ->
        let kv = Snabela.Kv.(Map.of_list [ ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "APPLY_REQUIREMENTS_APPROVED_ALL_OF_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_apply_requirements_approved_all_of_match_parse_err brand)
             kv
    | `Apply_requirements_approved_any_of_match_parse_err m ->
        let kv = Snabela.Kv.(Map.of_list [ ("match", string m) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "APPLY_REQUIREMENTS_APPROVED_ANY_OF_MATCH_PARSE_ERR"
             (Tmpl.repo_config_err_apply_requirements_approved_any_of_match_parse_err brand)
             kv
    | `Apply_requirements_check_tag_query_err (q, err) ->
        let kv = Snabela.Kv.(Map.of_list [ ("query", string q); ("error", string err) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "APPLY_REQUIREMENTS_CHECK_TAG_QUERY_ERR"
             (Tmpl.repo_config_err_apply_requirements_check_tag_query_err brand)
             kv
    | `Bad_glob_err { Terrat_base_repo_config_v1.Bad_glob.location; pattern; glob; err } ->
        let kv =
          `Assoc
            [
              ("location", `String location);
              ("pattern", `String pattern);
              ("glob", `String glob);
              ("error", `String err);
            ]
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "BAD_GLOB_ERR"
             (Tmpl.repo_config_err_bad_glob_err brand)
             kv
    | `Depends_on_err (q, err) ->
        let kv = Snabela.Kv.(Map.of_list [ ("query", string q); ("error", string err) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "DRIFT_TAG_QUERY_ERR"
             (Tmpl.repo_config_err_depends_on_err brand)
             kv
    | `Drift_tag_query_err (q, err) ->
        let kv = Snabela.Kv.(Map.of_list [ ("query", string q); ("error", string err) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "DRIFT_TAG_QUERY_ERR"
             (Tmpl.repo_config_err_drift_tag_query_err brand)
             kv
    | `Glob_parse_err (s, err) ->
        let kv = Snabela.Kv.(Map.of_list [ ("glob", string s); ("error", string err) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "GLOB_PARSE_ERR"
             (Tmpl.repo_config_err_glob_parse_err brand)
             kv
    | `Parameters_alias_shadows_verb_err alias ->
        let kv = `Assoc [ ("alias", `String alias) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "PARAMETERS_ALIAS_SHADOWS_VERB_ERR"
             (Tmpl.repo_config_err_parameters_alias_shadows_verb_err brand)
             kv
    | `Parameters_alias_unknown_parameter_err (alias, name) ->
        let kv = `Assoc [ ("alias", `String alias); ("name", `String name) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "PARAMETERS_ALIAS_UNKNOWN_PARAMETER_ERR"
             (Tmpl.repo_config_err_parameters_alias_unknown_parameter_err brand)
             kv
    | `Parameters_alias_value_not_allowed_err (alias, name, value) ->
        let kv =
          `Assoc [ ("alias", `String alias); ("name", `String name); ("value", `String value) ]
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "PARAMETERS_ALIAS_VALUE_NOT_ALLOWED_ERR"
             (Tmpl.repo_config_err_parameters_alias_value_not_allowed_err brand)
             kv
    | `Pattern_parse_err s ->
        let kv = Snabela.Kv.(Map.of_list [ ("pattern", string s) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "PATTERN_PARSE_ERR"
             (Tmpl.repo_config_err_pattern_parse_err brand)
             kv
    | `Window_parse_timezone_err tz ->
        let kv = Snabela.Kv.(Map.of_list [ ("tz", string tz) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "WINDOW_PARSE_TIMEZONE_ERR"
             (Tmpl.repo_config_err_window_parse_timezone_err brand)
             kv
    | `Workflows_missing_apply_step_err (idx, tag_query) ->
        let kv = `Assoc [ ("idx", `Int idx); ("tag_query", `String tag_query) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "WORKFLOWS_MISSING_APPLY_STEP_ERR"
             (Tmpl.repo_config_err_workflows_missing_apply_step_err brand)
             kv
    | `Workflows_missing_plan_step_err (idx, tag_query) ->
        let kv = `Assoc [ ("idx", `Int idx); ("tag_query", `String tag_query) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "WORKFLOWS_MISSING_PLAN_STEP_ERR"
             (Tmpl.repo_config_err_workflows_missing_plan_step_err brand)
             kv
    | `Workflows_tag_query_parse_err (q, err) ->
        let kv = Snabela.Kv.(Map.of_list [ ("query", string q); ("error", string err) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "WORKFLOWS_TAG_QUERY_PARSE_ERR"
             (Tmpl.repo_config_err_workflows_tag_query_parse_err brand)
             kv
    | `Repo_config_schema_err errs ->
        let errors =
          CCList.map
            (fun { Jsonschema_check.Validation_err.msg; path } ->
              Snabela.Kv.(Map.of_list [ ("msg", string msg); ("path", string path) ]))
            errs
        in
        let kv =
          Snabela.Kv.(Map.of_list [ ("fname", string "repo_config"); ("errors", list errors) ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "REPO_CONFIG_SCHEMA_ERR"
             (Tmpl.repo_config_schema_err brand)
             kv
    | `Notification_policy_tag_query_err (query, err) ->
        let kv = `Assoc [ ("query", `String query); ("error", `String err) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "NOTIFICATION_POLICY_TAG_QUERY_ERR"
             (Tmpl.notification_policy_tag_query_err brand)
             kv
    | `Stack_config_tag_query_err _err -> raise (Failure "nyi")

  (* Every message that lists work manifests renders the same table, so they all
     build their [work_manifests] key here.  [name] only names the caller in the
     exception a work manifest with no steps would raise. *)
  let work_manifests_kv ~name wms =
    let module Wm = Terrat_work_manifest3 in
    Snabela.Kv.(
      list
        (CCList.map
           (fun { Wm.created_at; steps; state; target; _ } ->
             let id, is_pr =
               Terrat_vcs_provider2.target_unlock_id ~pull_request_id:Api.Pull_request.id target
             in
             Map.of_list
               [
                 ("id", string id);
                 ("is_pr", bool is_pr);
                 ( "run_type",
                   string
                     (CCString.capitalize_ascii
                        (Wm.Step.to_string (CCOption.get_exn_or name (CCList.last_opt steps)))) );
                 ("state", string (CCString.capitalize_ascii (Wm.State.to_string state)));
                 ( "created_at",
                   string
                     (let Unix.{ tm_year; tm_mon; tm_mday; tm_hour; tm_min; _ } =
                        Unix.gmtime (ISO8601.Permissive.datetime created_at)
                      in
                      Printf.sprintf
                        "%d-%d-%d %d:%d"
                        (1900 + tm_year)
                        (tm_mon + 1)
                        tm_mday
                        tm_hour
                        tm_min) );
               ])
           wms))

  (* One row per target, so a pull request with several work manifests against
     these dirspaces is named one time. *)
  let uniq_work_manifests_by_target wms =
    let module Wm = Terrat_work_manifest3 in
    let module Key = struct
      type t = string * bool [@@deriving ord]
    end in
    CCList.map
      (fun ({ Wm.target; _ } as wm) ->
        let id, is_pr =
          Terrat_vcs_provider2.target_unlock_id ~pull_request_id:Api.Pull_request.id target
        in
        ((id, is_pr), wm))
      wms
    |> CCList.sort_uniq ~cmp:(fun (a, _) (b, _) -> Key.compare a b)
    |> CCList.map snd

  (* The [unlock_ids] key every unlock command template renders. *)
  let unlock_ids_kv unlock_ids =
    Snabela.Kv.(list (CCList.map (fun id -> Map.of_list [ ("id", string id) ]) unlock_ids))

  let publish_comment' ~request_id ~brand client user pull_request =
    let module Gcm_api = Terrat_vcs_github_comment_publishers.Comment_api in
    let module Msg = Terrat_vcs_provider2.Msg in
    let publish_stale stale =
      let kv = Terrat_vcs_provider2.Work_manifest_stale.to_yojson stale in
      Abbs_fc.Result.ignore
      @@ Gcm_api.apply_template_and_publish_jinja
           ~request_id
           client
           pull_request
           "WORK_MANIFEST_STALE"
           (Tmpl.work_manifest_stale brand)
           kv
    in
    function
    | Msg.Access_control_denied (default_branch, `All_dirspaces denies) ->
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ("user", string user);
                ("default_branch", string default_branch);
                ( "denies",
                  list
                    (CCList.map
                       (fun {
                              Terrat_access_control2.R.Deny.change_match =
                                {
                                  Terrat_change_match3.Dirspace_config.dirspace =
                                    { Terrat_dirspace.dir; workspace };
                                  _;
                                };
                              policy;
                            }
                          ->
                         Map.of_list
                           (CCList.flatten
                              [
                                [ ("dir", string dir); ("workspace", string workspace) ];
                                CCOption.map_or
                                  ~default:[]
                                  (fun policy ->
                                    [
                                      ( "match_list",
                                        list
                                          (CCList.map
                                             (fun s ->
                                               Map.of_list
                                                 [
                                                   ( "item",
                                                     string
                                                       (Terrat_base_repo_config_v1.Access_control
                                                        .Match
                                                        .to_string
                                                          s) );
                                                 ])
                                             policy) );
                                    ])
                                  policy;
                              ]))
                       denies) );
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_ALL_DIRSPACES_DENIED"
             (Tmpl.access_control_all_dirspaces_denied brand)
             kv
    | Msg.Access_control_denied (default_branch, `Ci_config_update match_list) ->
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ("user", string user);
                ("default_branch", string default_branch);
                ( "match_list",
                  list
                    (CCList.map
                       (fun s ->
                         Map.of_list
                           [
                             ( "item",
                               string (Terrat_base_repo_config_v1.Access_control.Match.to_string s)
                             );
                           ])
                       match_list) );
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_CI_CONFIG_UPDATE_DENIED"
             (Tmpl.access_control_ci_config_update_denied brand)
             kv
    | Msg.Access_control_denied (default_branch, `Dirspaces denies) ->
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ("user", string user);
                ("default_branch", string default_branch);
                ( "denies",
                  list
                    (CCList.map
                       (fun {
                              Terrat_access_control2.R.Deny.change_match =
                                {
                                  Terrat_change_match3.Dirspace_config.dirspace =
                                    { Terrat_dirspace.dir; workspace };
                                  _;
                                };
                              policy;
                            }
                          ->
                         Map.of_list
                           (CCList.flatten
                              [
                                [ ("dir", string dir); ("workspace", string workspace) ];
                                CCOption.map_or
                                  ~default:[]
                                  (fun policy ->
                                    [
                                      ( "match_list",
                                        list
                                          (CCList.map
                                             (fun s ->
                                               Map.of_list
                                                 [
                                                   ( "item",
                                                     string
                                                       (Terrat_base_repo_config_v1.Access_control
                                                        .Match
                                                        .to_string
                                                          s) );
                                                 ])
                                             policy) );
                                    ])
                                  policy;
                              ]))
                       denies) );
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_DIRSPACES_DENIED"
             (Tmpl.access_control_dirspaces_denied brand)
             kv
    | Msg.Access_control_denied (default_branch, `Files (fname, match_list)) ->
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ("user", string user);
                ("default_branch", string default_branch);
                ("filename", string fname);
                ( "match_list",
                  list
                    (CCList.map
                       (fun s ->
                         Map.of_list
                           [
                             ( "item",
                               string (Terrat_base_repo_config_v1.Access_control.Match.to_string s)
                             );
                           ])
                       match_list) );
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_FILES"
             (Tmpl.access_control_files_denied brand)
             kv
    | Msg.Access_control_denied (default_branch, `Terrateam_config_update match_list) ->
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ("user", string user);
                ("default_branch", string default_branch);
                ( "match_list",
                  list
                    (CCList.map
                       (fun s ->
                         Map.of_list
                           [
                             ( "item",
                               string (Terrat_base_repo_config_v1.Access_control.Match.to_string s)
                             );
                           ])
                       match_list) );
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_TERRATEAM_CONFIG_UPDATE_DENIED"
             (Tmpl.access_control_terrateam_config_update_denied brand)
             kv
    | Msg.Access_control_denied (default_branch, `Lookup_err) ->
        let kv =
          Snabela.Kv.(
            Map.of_list [ ("user", string user); ("default_branch", string default_branch) ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_LOOKUP_ERR"
             (Tmpl.access_control_lookup_err brand)
             kv
    | Msg.Access_control_denied (default_branch, `Unlock match_list) ->
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ("user", string user);
                ("default_branch", string default_branch);
                ( "match_list",
                  list
                    (CCList.map
                       (fun s ->
                         Map.of_list
                           [
                             ( "item",
                               string (Terrat_base_repo_config_v1.Access_control.Match.to_string s)
                             );
                           ])
                       match_list) );
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCESS_CONTROL_UNLOCK_DENIED"
             (Tmpl.access_control_unlock_denied brand)
             kv
    | Msg.Account_expired ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "ACCOUNT_EXPIRED"
             (Tmpl.account_expired_err brand)
             kv
    | Msg.Apply_no_matching_dirspaces tag_query ->
        let kv = Msg.no_matching_dirspaces_kv tag_query in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "APPLY_NO_MATCHING_DIRSPACES"
             (Tmpl.apply_no_matching_dirspaces brand)
             kv
    | Msg.Apply_requirements_config_err (`Tag_query_error (query, err)) ->
        let kv = Snabela.Kv.(Map.of_list [ ("query", string query); ("error", string err) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "APPLY_REQUIREMENTS_CONFIG_ERR_TAG_QUERY"
             (Tmpl.apply_requirements_config_err_tag_query brand)
             kv
    | Msg.Apply_requirements_config_err (`Invalid_query query) ->
        let kv = Snabela.Kv.(Map.of_list [ ("query", string query) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "APPLY_REQUIREMENTS_CONFIG_ERR_INVALID_QUERY"
             (Tmpl.apply_requirements_config_err_invalid_query brand)
             kv
    | Msg.Apply_requirements_validation_err ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "APPLY_REQUIREMENTS_VALIDATION_ERR"
             (Tmpl.apply_requirements_validation_err brand)
             kv
    | Msg.Apply_queued_behind_work_manifests wms ->
        let unlock_ids =
          Terrat_vcs_provider2.work_manifest_unlock_ids ~pull_request_id:Api.Pull_request.id wms
        in
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ( "work_manifests",
                  work_manifests_kv
                    ~name:"Apply_queued_behind_work_manifests"
                    (uniq_work_manifests_by_target wms) );
                ("unlock_ids", unlock_ids_kv unlock_ids);
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "APPLY_QUEUED_BEHIND_WORK_MANIFESTS"
             (Tmpl.apply_queued_behind_work_manifests brand)
             kv
    | Msg.Work_manifest_stale stale -> publish_stale stale
    | Msg.Autoapply_running ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "AUTO_APPLY_RUNNING"
             (Tmpl.auto_apply_running brand)
             kv
    | Msg.Automerge_failure (_pr, msg) ->
        let kv = Snabela.Kv.(Map.of_list [ ("msg", string msg) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "AUTOMERGE_FAILURE"
             (Tmpl.automerge_failure brand)
             kv
    | Msg.Bad_custom_branch_tag_pattern (tag, pat) ->
        let kv = Snabela.Kv.(Map.of_list [ ("tag", string tag); ("pattern", string pat) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "BAD_CUSTOM_BRANCH_TAG_PATTERN"
             (Tmpl.bad_custom_branch_tag_pattern brand)
             kv
    | Msg.Bad_glob s ->
        let kv = Snabela.Kv.(Map.of_list [ ("glob", string s) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "BAD_GLOB"
             (Tmpl.bad_glob brand)
             kv
    | Msg.Build_config_err err ->
        repo_config_err ~request_id ~brand ~client ~pull_request ~title:"" err
    | Msg.Build_config_failure err ->
        repo_config_failure ~request_id ~brand ~client ~pull_request ~title:"built" err
    | Msg.Build_tree_failure msg ->
        let kv = Snabela.Kv.(Map.of_list [ ("msg", string msg) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "BUILD_TREE_FAILURE"
             (Tmpl.build_tree_failure brand)
             kv
    | Msg.Conflicting_work_manifests wms ->
        let unlock_ids =
          Terrat_vcs_provider2.work_manifest_unlock_ids ~pull_request_id:Api.Pull_request.id wms
        in
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ( "work_manifests",
                  work_manifests_kv
                    ~name:"Conflicting_work_manifests"
                    (uniq_work_manifests_by_target wms) );
                ("unlock_ids", unlock_ids_kv unlock_ids);
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "CONFLICTING_WORK_MANIFESTS"
             (Tmpl.conflicting_work_manifests brand)
             kv
    | Msg.Synthesize_config_err (`Stack_cycle_err cycle) ->
        let kv = `Assoc [ ("cycle", `List (CCList.map (fun stack -> `String stack) cycle)) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "STACK_CYCLE"
             (Tmpl.synthesize_config_err_stack_cycle brand)
             kv
    | Msg.Synthesize_config_err (`Depends_on_cycle_err cycle) ->
        let dirspace { Terrat_dirspace.dir; workspace } = (`String dir, `String workspace) in
        let kv =
          `Assoc
            [
              ( "cycle",
                `List
                  (CCList.map
                     (fun { Terrat_change_match3.Dependency_edge.dependent; dependency; rule } ->
                       let dependent_dir, dependent_workspace = dirspace dependent in
                       let dependency_dir, dependency_workspace = dirspace dependency in
                       `Assoc
                         [
                           ("dependent_dir", dependent_dir);
                           ("dependent_workspace", dependent_workspace);
                           ("dependency_dir", dependency_dir);
                           ("dependency_workspace", dependency_workspace);
                           ("rule", `String rule);
                         ])
                     cycle) );
            ]
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "DEPENDS_ON_CYCLE"
             (Tmpl.synthesize_config_err_cycle brand)
             kv
    | Msg.Synthesize_config_err
        (`Depends_on_crosses_stack_err
           {
             Terrat_change_match3.Stack_boundary.dependent = { Terrat_dirspace.dir; workspace };
             dependent_stack;
             dependency = { Terrat_dirspace.dir = dependency_dir; workspace = dependency_workspace };
             dependency_stack;
           }) ->
        let kv =
          `Assoc
            [
              ("dir", `String dir);
              ("workspace", `String workspace);
              ("stack", `String dependent_stack);
              ("depends_on_dir", `String dependency_dir);
              ("depends_on_workspace", `String dependency_workspace);
              ("depends_on_stack", `String dependency_stack);
            ]
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "DEPENDS_ON_CROSSES_STACK"
             (Tmpl.synthesize_config_err_depends_on_crosses_stack brand)
             kv
    | Msg.Synthesize_config_err
        (`Workspace_in_multiple_stacks_err { Terrat_dirspace.dir; workspace }) ->
        let kv = `Assoc [ ("dir", `String dir); ("workspace", `String workspace) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "WORKSPACE_IN_MULTIPLE_STACKS"
             (Tmpl.synthesize_config_err_workspace_in_multiple_stacks brand)
             kv
    | Msg.Synthesize_config_err
        (`Workspace_matches_no_stacks_err { Terrat_dirspace.dir; workspace }) ->
        let kv = `Assoc [ ("dir", `String dir); ("workspace", `String workspace) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "WORKSPACE_MATCHES_NO_STACKS"
             (Tmpl.synthesize_config_err_workspace_matches_no_stacks brand)
             kv
    | Msg.Synthesize_config_err (`Stack_not_found_err stack) ->
        let kv = `Assoc [ ("stack", `String stack) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "STACK_NOT_FOUND"
             (Tmpl.synthesize_config_err_stack_not_found brand)
             kv
    | Msg.Str_template_err (`Missing_var_err name) ->
        let kv = `Assoc [ ("var_name", `String name) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "STR_TEMPLATE"
             (Tmpl.str_template_err_missing_var brand)
             kv
    | Msg.Dest_branch_no_match pull_request ->
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ( "source_branch",
                  string
                    (CCString.lowercase_ascii
                    @@ Api.Ref.to_string
                    @@ Api.Pull_request.branch_name pull_request) );
                ( "dest_branch",
                  string
                    (CCString.lowercase_ascii
                    @@ Api.Ref.to_string
                    @@ Api.Pull_request.base_branch_name pull_request) );
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "DEST_BRANCH_NO_MATCH"
             (Tmpl.base_branch_not_default_branch brand)
             kv
    | Msg.Dirspaces_owned_by_other_pull_request prs ->
        let unique_pull_request_ids =
          prs
          |> CCList.map (fun (_, pr) -> Api.Pull_request.id pr)
          |> CCList.sort_uniq ~cmp:CCInt.compare
        in
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ( "dirspaces",
                  list
                    (CCList.map
                       (fun ({ Terrat_change.Dirspace.dir; workspace }, pr) ->
                         let id = Api.Pull_request.id pr in
                         Map.of_list
                           [
                             ("dir", string dir);
                             ("workspace", string workspace);
                             ("pull_request_id", int id);
                           ])
                       prs) );
                ( "unique_pull_request_ids",
                  list
                    (CCList.map (fun id -> Map.of_list [ ("id", int id) ]) unique_pull_request_ids)
                );
              ])
        in
        CCList.iter
          (fun (Terrat_change.Dirspace.{ dir; workspace }, pr) ->
            let id = Api.Pull_request.id pr in
            Logs.info (fun m ->
                m
                  "%s : DIRSPACES_OWNED_BY_OTHER_PR : dir=%s : workspace=%s : pull_number=%d"
                  request_id
                  dir
                  workspace
                  id))
          prs;
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "DIRSPACES_OWNED_BY_OTHER_PRS"
             (Tmpl.dirspaces_owned_by_other_pull_requests brand)
             kv
    | Msg.Stategraph_overlapping_applies overlaps ->
        let module So = Terrat_vcs_provider2.Stategraph_overlap in
        let module State = Terrat_vcs_provider2.Parallel_apply_tx.Other.State in
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ( "overlaps",
                  list
                    (CCList.map
                       (fun {
                              So.dirspace = Terrat_change.Dirspace.{ dir; workspace };
                              pull_number;
                              state;
                              addresses;
                            }
                          ->
                         Map.of_list
                           [
                             ("dir", string dir);
                             ("workspace", string workspace);
                             ("pull_number", int pull_number);
                             ( "applied",
                               bool
                                 (match state with
                                 | State.Applied -> true
                                 | State.Applying -> false) );
                             ( "addresses",
                               list
                                 (CCList.map
                                    (fun address -> Map.of_list [ ("address", string address) ])
                                    addresses) );
                           ])
                       overlaps) );
              ])
        in
        CCList.iter
          (fun {
                 So.dirspace = Terrat_change.Dirspace.{ dir; workspace };
                 pull_number;
                 addresses;
                 _;
               }
             ->
            Logs.info (fun m ->
                m
                  "%s : STATEGRAPH_OVERLAPPING_APPLIES : dir=%s : workspace=%s : pull_number=%d : \
                   addresses=%s"
                  request_id
                  dir
                  workspace
                  pull_number
                  (CCString.concat "," addresses)))
          overlaps;
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "STATEGRAPH_OVERLAPPING_APPLIES"
             (Tmpl.stategraph_overlapping_applies brand)
             kv
    | Msg.Gate_check_failure denied ->
        let module G = Terrat_vcs_provider2.Gate_eval in
        let kv =
          `Assoc
            [
              ( "denied",
                `List
                  (CCList.map (fun { G.dirspace; token; name; result } ->
                       let { Terrat_gate.all_of; any_of; any_of_count } = result in
                       let { Terrat_dirspace.dir; workspace } =
                         CCOption.get_or
                           ~default:{ Terrat_dirspace.dir = ""; workspace = "" }
                           dirspace
                       in
                       `Assoc
                         [
                           ( "token",
                             CCOption.map_or ~default:`Null (fun token -> `String token) token );
                           ("name", CCOption.map_or ~default:`Null (fun name -> `String name) name);
                           ("dir", `String dir);
                           ("workspace", `String workspace);
                           ( "all_of",
                             `List
                               (CCList.map
                                  (fun q -> `String (Terrat_gate.Match.to_string q))
                                  all_of) );
                           ( "any_of",
                             `List
                               (CCList.map
                                  (fun q -> `String (Terrat_gate.Match.to_string q))
                                  (if any_of_count = 0 then [] else any_of)) );
                           ("any_of_count", `Int any_of_count);
                         ])
                  @@ CCList.sort
                       (fun { G.token = t1; name = n1; _ } { G.token = t2; name = n2; _ } ->
                         let module Cmp = struct
                           type t = string option * string option [@@deriving ord]
                         end in
                         Cmp.compare (t1, n1) (t2, n2))
                       denied) );
            ]
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "GATE_CHECK_FAILURE"
             (Tmpl.gate_check_failure brand)
             kv
    | Msg.Help ->
        let kv = `Assoc [] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "HELP"
             (Tmpl.terrateam_comment_help brand)
             kv
    | Msg.Index_complete (success, failures) ->
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ("success", bool success);
                ( "failures",
                  list
                    (CCList.map
                       (fun (path, lnum, msg) ->
                         Map.of_list
                           (CCList.flatten
                              [
                                [ ("path", string path); ("failure", string msg) ];
                                CCOption.map_or
                                  ~default:[]
                                  (fun lnum -> [ ("line", int lnum) ])
                                  lnum;
                              ]))
                       failures) );
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "INDEX_COMPLETE"
             (Tmpl.index_complete brand)
             kv
    | Msg.Invalid_unlock_id unlock_id ->
        let kv = Snabela.Kv.(Map.of_list [ ("unlock_id", string unlock_id) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "INVALID_UNLOCK_ID"
             (Tmpl.invalid_lock_id brand)
             kv
    | Msg.Maybe_stale_work_manifests wms ->
        let unlock_ids =
          Terrat_vcs_provider2.work_manifest_unlock_ids ~pull_request_id:Api.Pull_request.id wms
        in
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ("work_manifests", work_manifests_kv ~name:"Maybe_stale_work_manifests" wms);
                ("unlock_ids", unlock_ids_kv unlock_ids);
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "MAYBE_STALE_WORK_MANIFESTS"
             (Tmpl.maybe_stale_work_manifests brand)
             kv
    | Msg.Mismatched_refs ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "MISMATCHED_REFS"
             (Tmpl.mismatched_refs brand)
             kv
    | Msg.Missing_plans dirspaces ->
        let module Mp = Terrat_vcs_provider2.Missing_plan in
        (* One reason string per row and the template pivots it into the reason
           text.  The match stays exhaustive with no wildcard so a new reason
           fails to compile here: Minijinja renders an unknown string as a
           silent blank, so this match is the only thing standing between a
           missed arm and an empty table cell.  [invalidated_by] is carried on
           every row and is null unless the reason names the pull request that
           superseded the plan. *)
        let row reason =
          match reason with
          | Mp.Never_planned -> ("never_planned", `Null)
          | Mp.Invalidated_by_pull_request pull_number -> ("invalidated", `Int pull_number)
          | Mp.Last_run_failed -> ("last_run_failed", `Null)
          | Mp.Stale -> ("stale", `Null)
          | Mp.Out_of_dependency_order -> ("out_of_order", `Null)
          | Mp.Plan_in_progress -> ("plan_in_progress", `Null)
        in
        let kv =
          `Assoc
            [
              ( "dirspaces",
                `List
                  (CCList.map
                     (fun { Mp.dirspace = Terrat_change.Dirspace.{ dir; workspace }; reason } ->
                       let reason, invalidated_by = row reason in
                       `Assoc
                         [
                           ("dir", `String dir);
                           ("workspace", `String workspace);
                           ("reason", `String reason);
                           ("invalidated_by", invalidated_by);
                         ])
                     dirspaces) );
              ( "any_invalidated",
                `Bool
                  (CCList.exists
                     (fun { Mp.reason; _ } ->
                       match reason with
                       | Mp.Invalidated_by_pull_request _ -> true
                       | Mp.Never_planned
                       | Mp.Last_run_failed
                       | Mp.Stale
                       | Mp.Plan_in_progress
                       | Mp.Out_of_dependency_order -> false)
                     dirspaces) );
              ( "any_plan_in_progress",
                `Bool
                  (CCList.exists
                     (fun { Mp.reason; _ } ->
                       match reason with
                       | Mp.Plan_in_progress -> true
                       | Mp.Never_planned
                       | Mp.Invalidated_by_pull_request _
                       | Mp.Last_run_failed
                       | Mp.Stale
                       | Mp.Out_of_dependency_order -> false)
                     dirspaces) );
              ( "any_plan_needed",
                `Bool
                  (CCList.exists
                     (fun { Mp.reason; _ } ->
                       match reason with
                       | Mp.Plan_in_progress -> false
                       | Mp.Never_planned
                       | Mp.Invalidated_by_pull_request _
                       | Mp.Last_run_failed
                       | Mp.Stale
                       | Mp.Out_of_dependency_order -> true)
                     dirspaces) );
            ]
        in
        CCList.iter
          (fun { Mp.dirspace = Terrat_change.Dirspace.{ dir; workspace }; reason } ->
            Logs.info (fun m ->
                m
                  "%s : MISSING_PLANS : %s : %s : %s"
                  request_id
                  dir
                  workspace
                  (Mp.show_reason reason)))
          dirspaces;
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "MISSING_PLANS"
             (Tmpl.missing_plans brand)
             kv
    | Msg.Operation_failed reason ->
        let msg_type, tmpl, extra =
          match reason with
          | `Branch_not_found_err branch ->
              ( "OPERATION_FAILED_BRANCH_NOT_FOUND",
                Tmpl.operation_failed_branch_not_found brand,
                [ ("branch", `String branch) ] )
          | `Compute_aborted_err num_aborts ->
              ( "OPERATION_FAILED_COMPUTE_ABORTED",
                Tmpl.operation_failed_compute_aborted brand,
                [ ("num_aborts", `Int num_aborts) ] )
          | `Db_err -> ("OPERATION_FAILED_DB_ERR", Tmpl.operation_failed_db_err brand, [])
          | `Internal_err tag ->
              ( "OPERATION_FAILED_INTERNAL_ERR",
                Tmpl.operation_failed_internal_err brand,
                [ ("tag", `String tag) ] )
          | `Vcs_api_err operation ->
              ( "OPERATION_FAILED_VCS_API_ERR",
                Tmpl.operation_failed_vcs_api_err brand,
                [ ("operation", `String operation) ] )
          | `Vcs_api_rate_limit_err operation ->
              ( "OPERATION_FAILED_VCS_API_RATE_LIMIT_ERR",
                Tmpl.operation_failed_vcs_api_rate_limit_err brand,
                [ ("operation", `String operation) ] )
          | `Vcs_api_timeout_err operation ->
              ( "OPERATION_FAILED_VCS_API_TIMEOUT_ERR",
                Tmpl.operation_failed_vcs_api_timeout_err brand,
                [ ("operation", `String operation) ] )
          | `Work_manifest_start_err ->
              ( "OPERATION_FAILED_WORK_MANIFEST_START_ERR",
                Tmpl.operation_failed_work_manifest_start_err brand,
                [] )
        in
        Logs.info (fun m ->
            m
              "%s : OPERATION_FAILED : %a"
              request_id
              Terrat_vcs_provider2.Msg.pp_operation_failed_reason
              reason);
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             msg_type
             tmpl
             (`Assoc (("request_id", `String request_id) :: extra))
    | Msg.Parameter_err err ->
        (* The reply names the parameter the comment wrote, so the person who wrote the
           comment fixes the comment instead of the configuration. *)
        let msg_type, tmpl, kv =
          match err with
          | `Duplicate name ->
              ( "PARAMETER_DUPLICATE",
                Tmpl.parameter_err_duplicate brand,
                `Assoc [ ("name", `String name) ] )
          | `Undeclared name ->
              ( "PARAMETER_UNDECLARED",
                Tmpl.parameter_err_undeclared brand,
                `Assoc [ ("name", `String name) ] )
          | `Value_not_allowed (name, value, allowed) ->
              ( "PARAMETER_VALUE_NOT_ALLOWED",
                Tmpl.parameter_err_value_not_allowed brand,
                `Assoc
                  [
                    ("name", `String name);
                    ("value", `String value);
                    ("has_allowed", `Bool (allowed <> []));
                    ( "allowed",
                      `List (CCList.map (fun value -> `Assoc [ ("value", `String value) ]) allowed)
                    );
                  ] )
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja ~request_id client pull_request msg_type tmpl kv
    | Msg.Plan_all_changes_applied ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "PLAN_ALL_CHANGES_APPLIED"
             (Tmpl.plan_all_changes_applied brand)
             kv
    | Msg.Tag_query_dropped_dirspaces { command; suggestion; dirspaces } ->
        let kv =
          `Assoc
            [
              ("command", `String command);
              ("suggestion", `String suggestion);
              ( "dirspaces",
                `List
                  (CCList.map
                     (fun { Terrat_dirspace.dir; workspace } ->
                       `Assoc [ ("dir", `String dir); ("workspace", `String workspace) ])
                     dirspaces) );
            ]
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "TAG_QUERY_DROPPED_DIRSPACES"
             (Tmpl.tag_query_dropped_dirspaces brand)
             kv
    | Msg.Matches_in_later_layer (dirspaces, next_step) ->
        let kv =
          `Assoc
            [
              ( "dirspaces",
                `List
                  (CCList.map
                     (fun { Terrat_dirspace.dir; workspace } ->
                       `Assoc [ ("dir", `String dir); ("workspace", `String workspace) ])
                     dirspaces) );
              ( "apply_next",
                `Bool
                  (match next_step with
                  | `Apply -> true
                  | `Plan -> false) );
            ]
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "MATCHES_IN_LATER_LAYER"
             (Tmpl.matches_in_later_layer brand)
             kv
    | Msg.Apply_blocked_by_apply_after blocked ->
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "APPLY_BLOCKED_BY_APPLY_AFTER"
             (Tmpl.apply_blocked_by_apply_after brand)
             (Msg.apply_blocked_by_apply_after_kv blocked)
    | Msg.Plan_already_planned dirspaces ->
        let module Pn = Terrat_vcs_provider2.Plan_noop in
        (* One reason string per row and the template pivots it into the reason text.  The match
           stays exhaustive with no wildcard so a new reason fails to compile here: Minijinja
           renders an unknown string as a silent blank, so this match is the only thing standing
           between a missed arm and an empty table cell. *)
        let row reason =
          match reason with
          | Pn.Already_planned -> "already_planned"
          | Pn.Plan_in_progress -> "plan_in_progress"
        in
        let kv =
          `Assoc
            [
              ( "dirspaces",
                `List
                  (CCList.map
                     (fun { Pn.dirspace = Terrat_dirspace.{ dir; workspace }; reason } ->
                       `Assoc
                         [
                           ("dir", `String dir);
                           ("workspace", `String workspace);
                           ("reason", `String (row reason));
                         ])
                     dirspaces) );
              ( "any_already_planned",
                `Bool
                  (CCList.exists
                     (fun { Pn.reason; _ } ->
                       match reason with
                       | Pn.Already_planned -> true
                       | Pn.Plan_in_progress -> false)
                     dirspaces) );
            ]
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "PLAN_ALREADY_PLANNED"
             (Tmpl.plan_already_planned brand)
             kv
    | Msg.Plan_no_matching_dirspaces tag_query ->
        let kv = Msg.no_matching_dirspaces_kv tag_query in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "PLAN_NO_MATCHING_DIRSPACES"
             (Tmpl.plan_no_matching_dirspaces brand)
             kv
    | Msg.Premium_feature_err `Access_control ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "PREMIUM_FEATURE_ACCESS_CONTROL"
             (Tmpl.premium_feature_err_access_control brand)
             kv
    | Msg.Premium_feature_err `Multiple_drift_schedules ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "PREMIUM_FEATURE_MULTIPLE_DRIFT_SCHEDULES"
             (Tmpl.premium_feature_err_multiple_drift_schedules brand)
             kv
    | Msg.Premium_feature_err `Gatekeeping ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "PREMIUM_FEATURE_GATEKEEPING"
             (Tmpl.premium_feature_err_gatekeeping brand)
             kv
    | Msg.Premium_feature_err `Require_completed_reviews ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "PREMIUM_FEATURE_REQUIRE_COMPLETED_REVIEWS"
             (Tmpl.premium_feature_err_require_completed_reviews brand)
             kv
    | Msg.Premium_feature_err `Notifications_summary ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "PREMIUM_FEATURE_NOTIFICATIONS_SUMMARY"
             (Tmpl.premium_feature_err_notifications_summary brand)
             kv
    | Msg.Pull_request_not_appliable (_, apply_requirements) ->
        let module Dc = Terrat_change_match3.Dirspace_config in
        let module Ds = Terrat_dirspace in
        let module Ar = Apply_requirements.Result in
        let kv =
          `Assoc
            [
              ( "checks",
                `List
                  (CCList.map (fun ar ->
                       `Assoc
                         [
                           ("dir", `String ar.Ar.match_.Dc.dirspace.Ds.dir);
                           ("workspace", `String ar.Ar.match_.Dc.dirspace.Ds.workspace);
                           ("matched_apply_requirement", `Bool (CCOption.is_some ar.Ar.passed));
                           ("passed", `Bool (CCOption.get_or ~default:false ar.Ar.passed));
                           ( "apply_after_merge_enabled",
                             `Bool (CCOption.is_some ar.Ar.apply_after_merge) );
                           ( "apply_after_merge_check",
                             `Bool (CCOption.get_or ~default:false ar.Ar.apply_after_merge) );
                           ("approved_enabled", `Bool (CCOption.is_some ar.Ar.approved));
                           ("approved_check", `Bool (CCOption.get_or ~default:false ar.Ar.approved));
                           ( "missing_reviews",
                             `List
                               (CCList.map
                                  (fun m ->
                                    `String
                                      (Terrat_base_repo_config_v1.Access_control.Match.to_string m))
                                  ar.Ar.missing_reviews) );
                           ("missing_any_of_count", `Int ar.Ar.missing_any_of_count);
                           ("any_of_count", `Int ar.Ar.any_of_count);
                           ( "any_of",
                             `List
                               (CCList.map
                                  (fun m ->
                                    `String
                                      (Terrat_base_repo_config_v1.Access_control.Match.to_string m))
                                  ar.Ar.any_of) );
                           ( "merge_conflicts_enabled",
                             `Bool (CCOption.is_some ar.Ar.merge_conflicts) );
                           ( "merge_conflicts_check",
                             `Bool (CCOption.get_or ~default:false ar.Ar.merge_conflicts) );
                           ( "ready_for_review_enabled",
                             `Bool (CCOption.is_some ar.Ar.ready_for_review) );
                           ( "ready_for_review_check",
                             `Bool (CCOption.get_or ~default:false ar.Ar.ready_for_review) );
                           ("status_checks_enabled", `Bool (CCOption.is_some ar.Ar.status_checks));
                           ( "status_checks_check",
                             `Bool (CCOption.get_or ~default:false ar.Ar.status_checks) );
                           ( "status_checks_failed",
                             `List
                               (CCList.map
                                  (fun Terrat_commit_check.{ title; _ } ->
                                    `Assoc [ ("title", `String title) ])
                                  ar.Ar.status_checks_failed) );
                         ])
                  @@ CCList.sort
                       (fun { Ar.passed = passed1; _ } { Ar.passed = passed2; _ } ->
                         Bool.compare
                           (CCOption.get_or ~default:false passed1)
                           (CCOption.get_or ~default:false passed2))
                       apply_requirements) );
            ]
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "PULL_REQUEST_NOT_APPLIABLE"
             (Tmpl.pull_request_not_appliable brand)
             kv
    | Msg.Pull_request_not_mergeable ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "PULL_REQUEST_NOT_MERGEABLE"
             (Tmpl.pull_request_not_mergeable brand)
             kv
    | Msg.Repo_config (provenance, repo_config) ->
        let repo_config_json =
          Terrat_repo_config.Version_1.to_yojson
            (Terrat_base_repo_config_v1.to_version_1 repo_config)
        in
        let repo_config_yaml = Jsonu.to_yaml_string repo_config_json in
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ("repo_config", string repo_config_yaml);
                ( "provenance",
                  list (CCList.map (fun src -> Map.of_list [ ("src", string src) ]) provenance) );
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "REPO_CONFIG"
             (Tmpl.repo_config brand)
             kv
    | Msg.Repo_config_err err ->
        repo_config_err ~request_id ~brand ~client ~pull_request ~title:"" err
    | Msg.Repo_config_failure err ->
        repo_config_failure ~request_id ~brand ~client ~pull_request ~title:"repository" err
    | Msg.Repo_config_merge_err ((base, src), (key, base_value, src_value)) ->
        let base_value = Jsonu.to_yaml_string base_value in
        let src_value = Jsonu.to_yaml_string src_value in
        let bases = CCList.filter (( <> ) "") @@ CCString.split ~by:"," base in
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ("base", list (CCList.map (fun name -> Map.of_list [ ("name", string name) ]) bases));
                ("src", string src);
                ("key", string (CCOption.get_or ~default:"<unknown>" key));
                ("base_value", string base_value);
                ("src_value", string src_value);
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "REPO_CONFIG_MERGE_ERR"
             (Tmpl.repo_config_merge_err brand)
             kv
    | Msg.Repo_config_parse_failure (fname, err) ->
        let kv = Snabela.Kv.(Map.of_list [ ("fname", string fname); ("msg", string err) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "REPO_CONFIG_PARSE_FAILURE"
             (Tmpl.repo_config_parse_failure brand)
             kv
    | Msg.Repo_config_schema_err (fname, errs) ->
        let errors =
          CCList.map
            (fun { Jsonschema_check.Validation_err.msg; path } ->
              Snabela.Kv.(Map.of_list [ ("msg", string msg); ("path", string path) ]))
            errs
        in
        let kv = Snabela.Kv.(Map.of_list [ ("fname", string fname); ("errors", list errors) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "REPO_CONFIG_SCHEMA_ERR"
             (Tmpl.repo_config_schema_err brand)
             kv
    | Msg.Run_work_manifest_err (`Failed_to_start_with_msg_err msg) ->
        let kv = `Assoc [ ("msg", `String msg) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "RUN_WORK_MANIFEST_ERR_FAILED_TO_START_WITH_MSG"
             (Tmpl.failed_to_start_workflow_with_msg brand)
             kv
    | Msg.Run_work_manifest_err `Failed_to_start ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "RUN_WORK_MANIFEST_ERR_FAILED_TO_START"
             (Tmpl.failed_to_start_workflow brand)
             kv
    | Msg.Run_work_manifest_err `Missing_workflow ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "RUN_WORK_MANIFEST_ERR_MISSING_WORKFLOW"
             (Tmpl.failed_to_find_workflow brand)
             kv
    | Msg.Tag_query_err (`Tag_query_error (s, err)) ->
        let kv = Snabela.Kv.(Map.of_list [ ("query", string s); ("err", string err) ]) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "TAG_QUERY_ERR"
             (Tmpl.tag_query_error brand)
             kv
    | Msg.Tf_op_result2 (payload, classic) -> (
        let open Abb.Future.Infix_monad in
        let {
          Msg.Tf_op_result2.account_status;
          db;
          config;
          is_layered_run;
          num_remaining_layers;
          repo_config;
          result;
          stale;
          synthesized_config;
          work_manifest;
        } =
          payload
        in
        let module V1 = Terrat_base_repo_config_v1 in
        let module N = V1.Notifications in
        let notifications = V1.notifications repo_config in
        let { N.summary; policies = _; plan = _; apply = _ } = notifications in
        let { N.Summary.enabled = _; mode; output_details } = summary in
        let unified =
          N.Summary.enabled summary
          &&
          match mode with
          | N.Summary.Mode.Pull_request -> true
          | N.Summary.Mode.Header -> false
        in
        let post_classic () =
          let module Wm = Terrat_work_manifest3 in
          Result.Publisher3.prepare
            ~fail_if_set:
              (Terrat_vcs_event_evaluator2.Force_fail.fail_if_set
                 (V1.parameters repo_config)
                 work_manifest.Wm.params)
            request_id
            brand
            account_status
            config
            client
            db
            is_layered_run
            num_remaining_layers
            repo_config
            result
            stale
            pull_request
            synthesized_config
            work_manifest
          >>= function
          | Ok prepared -> Result.Publisher3.apply ~db prepared
          | Error _ -> Abbs_fc.return_err `Error
        in
        (* A run whose configuration shows no classic comment leaves the stale warning as its only
           output. *)
        let post_carried () =
          match classic with
          | Terrat_vcs_provider2.Classic_comment.Prepared apply -> (
              apply db
              >>= function
              | Ok () -> Abbs_fc.return_ok ()
              | Error `Error -> Abbs_fc.return_err `Error)
          | Terrat_vcs_provider2.Classic_comment.Hidden ->
              Abbs_fc.Infix_result_monad.when_some stale publish_stale
        in
        if not unified then post_carried ()
        else
          Terrat_vcs_github_comment_unified.mark_dirty
            ~request_id
            ~output_details:output_details.N.Summary.Output_details.enabled
            db
            work_manifest.Terrat_work_manifest3.id
          >>= function
          | Ok () -> post_carried ()
          | Error `Error ->
              (* If the refresh cannot be tracked, fall back to the classic
                 comment rather than losing the output entirely. *)
              post_classic ())
    | Msg.Tier_check checks ->
        let module C = Terrat_tier.Check in
        let { C.tier_name; users_per_month; runs_per_month } = checks in
        let kv =
          Snabela.Kv.(
            Map.of_list
              [
                ("tier_name", string tier_name);
                ( "num_users_per_month",
                  list
                    (CCOption.map_or
                       ~default:[]
                       (fun { C.users; limit } ->
                         [
                           Map.of_list
                             [
                               ( "all_users",
                                 list
                                 @@ CCList.map
                                      (fun user -> Map.of_list [ ("name", string user) ])
                                      users );
                               ("limit", int limit);
                               ("num_users", int @@ CCList.length users);
                             ];
                         ])
                       users_per_month) );
                ( "runs_per_month",
                  list
                    (CCOption.map_or
                       ~default:[]
                       (fun { C.used; limit } ->
                         [ Map.of_list [ ("used", int used); ("limit", int limit) ] ])
                       runs_per_month) );
              ])
        in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "TIER_CHECK"
             (Tmpl.tier_check brand)
             kv
    | Msg.Unlock_success ->
        let kv = Snabela.Kv.(Map.of_list []) in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish
             ~request_id
             client
             pull_request
             "UNLOCK_SUCCESS"
             (Tmpl.unlock_success brand)
             kv
    | Msg.Unknown_command ->
        let kv = `Assoc [] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "UNKNOWN_COMMAND"
             (Tmpl.terrateam_comment_unknown_action brand)
             kv
    | Msg.Not_a_run ->
        let kv = `Assoc [] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "NOT_A_RUN"
             (Tmpl.terrateam_comment_not_a_run brand)
             kv
    | Msg.Work_manifest_run_failed { run_id } ->
        let kv = `Assoc [ ("run_id", `String run_id) ] in
        Abbs_fc.Result.ignore
        @@ Gcm_api.apply_template_and_publish_jinja
             ~request_id
             client
             pull_request
             "WORK_MANIFEST_RUN_FAILED"
             (Tmpl.work_manifest_run_failed brand)
             kv

  (* A comment the VCS refused because we are rate limited is not a failed
     operation.  Being throttled is exactly the state in which the comment
     reporting it is most likely to be refused too, so treating that refusal as a
     failure turns one throttled call into a failed run and sends the error
     handler off to publish yet another comment.  Every other publish failure is
     still a failure. *)
  let publish_comment ~request_id ~brand client user pull_request msg =
    let open Abb.Future.Infix_monad in
    publish_comment' ~request_id ~brand client user pull_request msg
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (`Vcs_api_rate_limit_err operation) ->
        Logs.info (fun m -> m "%s : PUBLISH_COMMENT : RATE_LIMITED : %s" request_id operation);
        Abbs_fc.return_ok ()
    | Error `Error -> Abbs_fc.return_err `Error

  (* The classic comment of a result: the visibility gate and the render of its bodies.  Neither
     writes nor calls out, so a caller may run them before the publish holds the rows of the
     result. *)
  let prepare_classic ~request_id ~brand client pull_request payload =
    let module V1 = Terrat_base_repo_config_v1 in
    let module N = V1.Notifications in
    let module R2 = Terrat_api_components.Work_manifest_tf_operation_result2 in
    let module Wm = Terrat_work_manifest3 in
    let {
      Terrat_vcs_provider2.Msg.Tf_op_result2.account_status;
      config;
      db;
      is_layered_run;
      num_remaining_layers;
      repo_config;
      result;
      stale;
      synthesized_config;
      work_manifest;
    } =
      payload
    in
    let notifications = V1.notifications repo_config in
    (* The names the comment reports, and the verdict the visibility gate reads, come from one
       derivation: a run whose parameter set forces it to fail shows the comment a failed run
       shows. *)
    let fail_if_set =
      Terrat_vcs_event_evaluator2.Force_fail.fail_if_set
        (V1.parameters repo_config)
        work_manifest.Wm.params
    in
    (* The run's [visible_on] setting decides whether the classic comment posts, whatever the
       summary is set to: the two are configured independently, so a repository with no summary at
       all can hide a comment.  Gates and access control denials have no other surface, so results
       carrying them always post the classic comment. *)
    let run =
      match CCList.last_opt work_manifest.Wm.steps with
      | Some (Wm.Step.Apply | Wm.Step.Unsafe_apply) -> `Apply
      | None | Some (Wm.Step.Build_config | Wm.Step.Build_tree | Wm.Step.Index | Wm.Step.Plan) ->
          `Plan
    in
    (* Overall success of the result's steps, the same rule the comment renderers use: a step
       succeeds unless it failed and was not marked ignore_errors. *)
    let success = CCList.is_empty fail_if_set && Scope.steps_success result.R2.steps in
    (* A plan step whose payload carries no [has_changes] counts as having changes. *)
    let module O = Terrat_api_components.Workflow_step_output in
    let has_changes =
      CCList.exists
        (fun { O.step; payload; success = _; ignore_errors = _; scope = _ } ->
          match step with
          | "tf/plan" | "pulumi/plan" | "custom/plan" | "fly/plan" | "stategraph/plan" -> (
              match O.Payload.to_yojson payload with
              | `Assoc fields -> (
                  match Sln_list.String.assoc_opt "has_changes" fields with
                  | Some (`Bool has_changes) -> has_changes
                  | _ -> true)
              | _ -> true)
          | _ -> false)
        result.R2.steps
    in
    let gates_or_denials =
      (match result.R2.gates with
        | Some (_ :: _) -> true
        | None | Some [] -> false)
      || not (CCList.is_empty work_manifest.Wm.denied_dirspaces)
    in
    if not (N.classic_comment_visible notifications ~run ~success ~has_changes ~gates_or_denials)
    then Abbs_fc.return_ok Terrat_vcs_provider2.Classic_comment.Hidden
    else
      let open Abb.Future.Infix_monad in
      Result.Publisher3.prepare
        ~fail_if_set
        request_id
        brand
        account_status
        config
        client
        db
        is_layered_run
        num_remaining_layers
        repo_config
        result
        stale
        pull_request
        synthesized_config
        work_manifest
      >>= function
      | Ok prepared ->
          Abbs_fc.return_ok
            (Terrat_vcs_provider2.Classic_comment.Prepared
               (fun db -> Result.Publisher3.apply ~db prepared))
      | Error _ -> Abbs_fc.return_err `Error

  let drain_unified_comment ~request_id ~fetch_brand config storage work_manifest_id =
    Terrat_vcs_github_comment_unified.drain ~request_id ~fetch_brand config storage work_manifest_id

  let drain_unified_comment_for_pull_request
      ~request_id
      ~fetch_brand
      config
      storage
      repo
      pull_request_id =
    Terrat_vcs_github_comment_unified.drain_pull_request
      ~request_id
      ~fetch_brand
      config
      storage
      ~repository:(Api.Repo.id repo)
      ~pull_number:pull_request_id

  let mark_unified_comment_dirty ~request_id db work_manifest_id =
    Terrat_vcs_github_comment_unified.mark_dirty_if_tracked ~request_id db work_manifest_id

  let publish_unified_comment_at_start
      ~request_id
      ~fetch_brand
      ~repo_config
      config
      db
      work_manifest_id =
    let module V1 = Terrat_base_repo_config_v1 in
    let module N = V1.Notifications in
    let { N.summary; policies = _; plan = _; apply = _ } = V1.notifications repo_config in
    let unified =
      match summary.N.Summary.mode with
      | N.Summary.Mode.Pull_request -> N.Summary.enabled summary
      | N.Summary.Mode.Header -> false
    in
    if not unified then Abbs_fc.return_ok ()
    else
      let open Abb.Future.Infix_monad in
      let output_details = summary.N.Summary.output_details.N.Summary.Output_details.enabled in
      Terrat_vcs_github_comment_unified.publish_at_start
        ~request_id
        ~fetch_brand
        ~config
        ~output_details
        db
        work_manifest_id
      >>= function
      | Ok () -> Abbs_fc.return_ok ()
      | Error `Error ->
          (* Best effort: the result drain still creates or refreshes the
             comment. *)
          Logs.err (fun m -> m "%s : PUBLISH_UNIFIED_COMMENT_AT_START : ERROR" request_id);
          Abbs_fc.return_ok ()
end

module Repo_config = struct
  let repo_config_system_defaults system_defaults =
    (* Access control should be disabled for OSS *)
    let module V1 = Terrat_base_repo_config_v1 in
    let system_defaults = CCOption.get_or ~default:V1.default system_defaults in
    V1.of_view
      {
        (V1.to_view system_defaults) with
        V1.View.access_control = V1.Access_control.make ~enabled:false ();
      }

  (* The summary comment is an Enterprise feature, so the Open Source Edition turns it off in the
     configuration it hands back.  [enabled] has no default of its own, so this is the only place
     that decides the answer for this edition, and it runs after the premium-feature gate below:
     the gate still sees the [Some true] that only a repository can write, and stays quiet for a
     repository that never named the summary.  The system defaults are not the place for this,
     because a whole notifications section there would join the policy list of every repository. *)
  let disable_summary repo_config =
    let module V1 = Terrat_base_repo_config_v1 in
    let module N = V1.Notifications in
    let view = V1.to_view repo_config in
    let notifications = view.V1.View.notifications in
    V1.of_view
      {
        view with
        V1.View.notifications =
          {
            notifications with
            N.summary = { notifications.N.summary with N.Summary.enabled = Some false };
          };
      }

  module Brand =
    Terrat_vcs_provider2.Brand.Make
      (Api)
      (struct
        let provider = "github"
      end)

  let fetch_brand ~request_id client repo =
    Abbs_time_it.run
      (fun time -> Logs.info (fun m -> m "%s : BRAND_FETCH : time=%f" request_id time))
      (fun () ->
        Brand.fetch
          ~request_id
          ~fetch_branch_sha:(Api.fetch_branch_sha_cached ~request_id)
          ~config_brand:(Terrat_vcs_service_github_repo_config.fetch_config_brand ~request_id)
          ~centralized:Brand.no_centralized
          client
          repo)

  let fetch_with_provenance ?system_defaults ?built_config request_id client repo ref_ =
    let module V1 = Terrat_base_repo_config_v1 in
    let open Abbs_fc.Infix_result_monad in
    let system_defaults = repo_config_system_defaults system_defaults in
    Api.fetch_remote_repo ~request_id client repo
    >>= fun remote_repo ->
    Api.fetch_branch_sha_cached
      ~request_id
      client
      (Api.Remote_repo.to_repo remote_repo)
      (Api.Remote_repo.default_branch remote_repo)
    >>= fun default_branch_sha ->
    let default_branch_ref =
      CCOption.get_or ~default:(Api.Remote_repo.default_branch remote_repo) default_branch_sha
    in
    Abbs_fc.Result.all2
      (Terrat_vcs_service_github_repo_config.fetch ~request_id client repo default_branch_ref)
      (Terrat_vcs_service_github_repo_config.fetch ~request_id client repo ref_)
    >>= fun (default_repo_config, repo_config) ->
    let wrap_err fname =
      Abbs_fc.Result.map_err ~f:(function
        | `Repo_config_schema_err err -> `Repo_config_schema_err (fname, err)
        | #Terrat_base_repo_config_v1.of_version_1_err as err -> err)
    in
    let validate_configs =
      Abbs_fc.List_result.iter ~f:(function
        | Some (fname, json) ->
            wrap_err fname (Abb.Future.return (V1.of_version_1_json json)) >>| fun _ -> ()
        | None -> Abbs_fc.return_ok ())
    in
    let get_json = function
      | None -> `Assoc []
      | Some (_, json) -> json
    in
    let get_fname = CCOption.map (fun (fname, _) -> fname) in
    let collect_provenance =
      CCList.filter_map (function
        | Some (fname, _) -> Some fname
        | None -> None)
    in
    (* Merge one configuration layer on top of another. Lists are joined with
       [`Prepend_dedup]: an entry the override already carries is not taken from the base as
       well, so a hook or a workflow declared both in the repository configuration and in the
       output of the config builder is kept once. *)
    let merge ~base v =
      CCResult.map_err
        (fun (`Type_mismatch_err err) ->
          `Config_merge_err
            ( ( CCOption.get_or ~default:"" (get_fname base),
                CCOption.get_or ~default:"" (get_fname v) ),
              err ))
        (CCResult.map
           (fun r ->
             Some
               ( Printf.sprintf
                   "%s,%s"
                   (CCOption.get_or ~default:"" (get_fname base))
                   (CCOption.get_or ~default:"" (get_fname v)),
                 r ))
           (Jsonu.merge ~list:`Prepend_dedup ~base:(get_json base) (get_json v)))
    in
    let system_defaults =
      Some
        ( "system_defaults",
          Terrat_repo_config.Version_1.to_yojson
            (Terrat_base_repo_config_v1.to_version_1 system_defaults) )
    in
    let built_config = CCOption.map (fun config -> ("config_builder", config)) built_config in
    let provenance =
      collect_provenance [ system_defaults; default_repo_config; built_config; repo_config ]
    in
    validate_configs [ system_defaults; default_repo_config; built_config; repo_config ]
    >>= fun () ->
    Abb.Future.return (merge ~base:system_defaults default_repo_config)
    >>= fun default_repo_config ->
    Abb.Future.return (merge ~base:system_defaults built_config)
    >>= fun base_repo_config ->
    Abb.Future.return (merge ~base:base_repo_config repo_config)
    >>= fun repo_config ->
    Abbs_fc.Infix_result_app.(
      (fun default_repo_config repo_config -> (default_repo_config, repo_config))
      <$> wrap_err
            "default"
            (Abb.Future.return (V1.of_version_1_json (get_json default_repo_config)))
      <*> wrap_err "repo" (Abb.Future.return (V1.of_version_1_json (get_json repo_config))))
    >>? fun (default_repo_config, repo_config) ->
    let final_repo_config =
      Terrat_base_repo_config_v1.merge_with_default_branch_config
        ~default:default_repo_config
        repo_config
    in
    (* Warn OSS users about enabled functionality that only is part of the EE
       edition.  This is to make sure someone doesn't enable functionality and
       is surprised when it doesn't work. *)
    match V1.to_view final_repo_config with
    | { V1.View.access_control = { V1.Access_control.enabled = true; _ }; _ } ->
        Error (`Premium_feature_err `Access_control)
    | { V1.View.drift = { V1.Drift.enabled = true; schedules }; _ }
      when Sln_map.String.cardinal schedules > 1 ->
        Error (`Premium_feature_err `Multiple_drift_schedules)
    | { V1.View.apply_requirements = { V1.Apply_requirements.checks; _ }; _ }
      when CCList.exists
             (fun {
                    V1.Apply_requirements.Check.approved =
                      { V1.Apply_requirements.Approved.require_completed_reviews; _ };
                    _;
                  }
                -> require_completed_reviews)
             checks -> Error (`Premium_feature_err `Require_completed_reviews)
    | {
     V1.View.notifications =
       {
         V1.Notifications.summary =
           { V1.Notifications.Summary.enabled = Some true; mode = _; output_details = _ };
         _;
       };
     _;
    } -> Error (`Premium_feature_err `Notifications_summary)
    | _ -> Ok (provenance, disable_summary final_repo_config)
end

module Access_control = struct
  (* Access control is an enterprise feature, so always return success on
       any requests. *)

  let query ~request_id:_ _ _ _ _ = Abbs_fc.return_ok true
  let is_ci_changed ~request_id:_ _ _ _ = Abbs_fc.return_ok false
end

module Commit_check = struct
  let commit_status_check_title_limit = 200
  let short_hash_length = 6

  let make_dirspace_title ~run_type { Terrat_dirspace.dir; workspace } =
    let title = Printf.sprintf "terrateam %s: %s %s" run_type dir workspace in
    if CCString.length title > commit_status_check_title_limit then
      let short_hash =
        CCString.sub Sha256.(to_hex (string (dir ^ ":" ^ workspace))) 0 short_hash_length
      in
      (* Heuristic guessing that the end of a dir path is probably more unique *)
      let short_dir =
        CCString.rev @@ CCString.sub (CCString.rev dir) 0 (CCInt.min 40 (CCString.length dir))
      in
      let short_workspace = CCString.sub workspace 0 (CCInt.min 20 (CCString.length workspace)) in
      Printf.sprintf "terrateam %s: ...%s %s... %s" run_type short_dir short_workspace short_hash
    else title

  let make ?work_manifest ?work_manifest_id ~config ~description ~title ~status ~repo:_ account =
    let module Wm = Terrat_work_manifest3 in
    let details_url =
      match
        CCOption.or_
          ~else_:work_manifest_id
          (CCOption.map (fun work_manifest -> work_manifest.Wm.id) work_manifest)
      with
      | Some work_manifest_id ->
          Printf.sprintf
            "%s/i/%d/runs/%s"
            (Uri.to_string @@ Terrat_config.terrateam_web_base_url @@ Api.Config.config config)
            (Api.Account.id account)
            (Uuidm.to_string work_manifest_id)
      | None -> Uri.to_string @@ Terrat_config.terrateam_web_base_url @@ Api.Config.config config
    in
    Terrat_commit_check.make ~details_url ~description ~title ~status

  let make_str ?work_manifest ~config ~description ~status ~repo ~account s =
    make ?work_manifest ~config ~description ~title:s ~status ~repo account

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
    make
      ?work_manifest
      ?work_manifest_id
      ~config
      ~description:
        (Terrat_vcs_provider2.Resource_summary.describe ?resource_summary ~description ())
      ~title:(make_dirspace_title ~run_type dirspace)
      ~status
      ~repo
      account
end

module Work_manifest = struct
  module Sql = struct
    let insert_work_manifest_query = Mql_sql.read [%blob "sql/insert_work_manifest.sql"]

    let insert_work_manifest () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* state *)
        Ret.u Ret.text Terrat_work_manifest3.State.of_string
        //
        (* created_at *)
        Ret.text
        /^ insert_work_manifest_query
        /% Var.text "base_sha"
        /% Var.(option @@ bigint "pull_number")
        /% Var.bigint "repository"
        /% Var.text "run_type"
        /% Var.text "sha"
        /% Var.text "tag_query"
        /% Var.(option @@ text "username")
        /% Var.json "dirspaces"
        /% Var.text "run_kind"
        /% Var.(option @@ text "environment")
        /% Var.(option @@ json "runs_on")
        /% Var.(option @@ text "branch"))

    let insert_work_manifest_access_control_denied_dirspace_sql =
      Mql_sql.read [%blob "sql/insert_work_manifest_access_control_denied_dirspace.sql"]

    let insert_work_manifest_access_control_denied_dirspace =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_work_manifest_access_control_denied_dirspace_sql
        /% Var.(str_array (text "path"))
        /% Var.(str_array (text "workspace"))
        /% Var.(str_array (option (json "policy")))
        /% Var.(str_array (uuid "work_manifest")))

    let insert_work_manifest_dirspaceflow_query =
      Mql_sql.read [%blob "sql/insert_work_manifest_dirspaceflow.sql"]

    let insert_work_manifest_dirspaceflow () =
      Pgsql_io.Typed_sql.(
        sql
        /^ insert_work_manifest_dirspaceflow_query
        /% Var.(str_array (uuid "work_manifest"))
        /% Var.(str_array (text "path"))
        /% Var.(str_array (text "workspace"))
        /% Var.(array (option (smallint "workflow_idx"))))

    let insert_drift_work_manifest_query = Mql_sql.read [%blob "sql/insert_drift_work_manifest.sql"]

    let insert_drift_work_manifest () =
      Pgsql_io.Typed_sql.(
        sql /^ insert_drift_work_manifest_query /% Var.uuid "work_manifest" /% Var.text "branch")

    let update_work_manifest_state_running_query =
      Mql_sql.read [%blob "sql/update_work_manifest_state_running.sql"]

    let update_work_manifest_state_running () =
      Pgsql_io.Typed_sql.(sql /^ update_work_manifest_state_running_query /% Var.uuid "id")

    let update_work_manifest_state_completed_query =
      Mql_sql.read [%blob "sql/update_work_manifest_state_completed.sql"]

    let update_work_manifest_state_completed () =
      Pgsql_io.Typed_sql.(sql /^ update_work_manifest_state_completed_query /% Var.uuid "id")

    let update_work_manifest_state_aborted_query =
      Mql_sql.read [%blob "sql/update_work_manifest_state_aborted.sql"]

    let update_work_manifest_state_aborted () =
      Pgsql_io.Typed_sql.(sql /^ update_work_manifest_state_aborted_query /% Var.uuid "id")

    let update_work_manifest_run_id_query =
      Mql_sql.read [%blob "sql/update_work_manifest_run_id.sql"]

    let update_work_manifest_run_id () =
      Pgsql_io.Typed_sql.(
        sql /^ update_work_manifest_run_id_query /% Var.uuid "id" /% Var.(option (text "run_id")))

    let update_run_type_sql = Mql_sql.read [%blob "sql/update_run_type.sql"]

    let update_run_type =
      Pgsql_io.Typed_sql.(sql /^ update_run_type_sql /% Var.uuid "id" /% Var.text "run_type")

    let update_work_manifest_start_refs_sql =
      Mql_sql.read [%blob "sql/update_work_manifest_start_refs.sql"]

    let update_work_manifest_start_refs =
      Pgsql_io.Typed_sql.(
        sql
        /^ update_work_manifest_start_refs_sql
        /% Var.uuid "id"
        /% Var.(option (text "start_sha"))
        /% Var.(option (text "start_dest_sha")))

    let select_work_manifest_start_refs_sql =
      Mql_sql.read [%blob "sql/select_work_manifest_start_refs.sql"]

    let select_work_manifest_start_refs =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* start_sha *)
        Ret.(option text)
        //
        (* start_dest_sha *)
        Ret.(option text)
        /^ select_work_manifest_start_refs_sql
        /% Var.uuid "id")

    let update_work_manifest_result_refs_sql =
      Mql_sql.read [%blob "sql/update_work_manifest_result_refs.sql"]

    let update_work_manifest_result_refs =
      Pgsql_io.Typed_sql.(
        sql
        /^ update_work_manifest_result_refs_sql
        /% Var.uuid "id"
        /% Var.(option (text "result_sha"))
        /% Var.(option (text "result_dest_sha")))

    let select_work_manifest_by_run_id_sql =
      Mql_sql.read
        "select id from github_work_manifests where run_id = $run_id and installation_id = \
         $installation_id order by state in ('queued', 'running') desc, created_at desc limit 1"

    (* Scoped to the installation.  [run_id] comes from a webhook payload and
       [work_manifests] is shared by every installation and both VCS providers,
       so an unscoped lookup lets any sender who can guess a run id reach
       another installation's work manifest. *)
    let select_work_manifest_by_run_id () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        (* One run can operate several work manifests of a node.  The one the run
           operated when it failed is the live one, thus it comes first. *)
        /^ select_work_manifest_by_run_id_sql
        /% Var.text "run_id"
        /% Var.bigint "installation_id")
  end

  let make_run_telemetry config step repo =
    Terrat_telemetry.Event.Run
      {
        app_type = "github";
        app_id = Terrat_config.Github.app_id @@ Api.Config.vcs_config config;
        step;
        owner = Api.Repo.owner repo;
        repo = Api.Repo.name repo;
      }

  (* The title inputs the workflow file declares on the branch the dispatch runs.  A file that
     cannot be read or parsed declares none, so the dispatch carries no title input. *)
  let declared_dispatch_inputs ~request_id client repo branch path =
    let open Abb.Future.Infix_monad in
    Api.fetch_file ~request_id client repo (Api.Ref.of_string branch) path
    >>| function
    | Ok (Some content) -> (
        match Jsonu.of_yaml_string content with
        | Ok json -> Terrat_github.Dispatch_inputs.declared json
        | Error (`Yaml_decode_err err) ->
            Logs.info (fun m ->
                m "%s : DISPATCH_INPUTS : YAML_DECODE_ERR : path=%s : %s" request_id path err);
            [])
    | Ok None -> []
    | Error _ ->
        Logs.info (fun m -> m "%s : DISPATCH_INPUTS : FETCH_ERR : path=%s" request_id path);
        []

  let run ~request_id ~compute_node_id config client work_manifest =
    let module Wm = Terrat_work_manifest3 in
    let get_repo = function
      | { Wm.target = Terrat_vcs_provider2.Target.Pr pr; _ } -> Api.Pull_request.repo pr
      | { Wm.target = Terrat_vcs_provider2.Target.Drift { repo; _ }; _ } -> repo
    in
    let get_branch = function
      | { Wm.branch = Some branch; _ } -> branch
      | { Wm.target = Terrat_vcs_provider2.Target.Pr pr; _ } -> (
          match Api.Pull_request.state pr with
          | Terrat_pull_request.State.(Open | Closed) ->
              Api.Ref.to_string @@ Terrat_pull_request.branch_name pr
          | Terrat_pull_request.State.Merged _ ->
              Api.Ref.to_string @@ Terrat_pull_request.base_branch_name pr)
      | { Wm.target = Terrat_vcs_provider2.Target.Drift { branch; _ }; _ } -> branch
    in
    let run =
      let open Abbs_fc.Infix_result_monad in
      let repo = get_repo work_manifest in
      let branch = get_branch work_manifest in
      let github_config = Api.Config.vcs_config config in
      let override_path = Terrat_config.Github.workflow_path_override github_config in
      Terrat_github.load_workflow
        ?override_path
        ~owner:(Api.Repo.owner repo)
        ~repo:(Api.Repo.name repo)
        (Api.Client.to_native client)
      >>= function
      | Some (workflow_id, workflow_path) -> (
          let open Abb.Future.Infix_monad in
          declared_dispatch_inputs ~request_id client repo branch workflow_path
          >>= fun dispatch_inputs ->
          let dispatch () =
            Terrat_github.call
              (Api.Client.to_native client)
              Githubc2_actions.Create_workflow_dispatch.(
                make
                  ~body:
                    Request_body.
                      {
                        primary =
                          Primary.
                            {
                              ref_ = branch;
                              (* Terrateam does not read the run this starts. *)
                              return_run_details = None;
                              inputs =
                                Some
                                  (let dynamic_inputs =
                                     CCList.filter_map
                                       (function
                                         | `Dirspaces ->
                                             Some
                                               ( "dirspaces",
                                                 `String
                                                   (Terrat_github.Dispatch_inputs.dirspaces
                                                      (CCList.map
                                                         Terrat_change.Dirspaceflow.to_dirspace
                                                         work_manifest.Wm.changes)) )
                                         | `Run_kind ->
                                             let kind =
                                               match work_manifest.Wm.target with
                                               | Terrat_vcs_provider2.Target.Pr _ -> "pr"
                                               | Terrat_vcs_provider2.Target.Drift _ -> "drift"
                                             in
                                             Some ("run-kind", `String kind)
                                         | `Run_type -> (
                                             match CCList.last_opt work_manifest.Wm.steps with
                                             | Some step ->
                                                 Some ("run-type", `String (Wm.Step.to_string step))
                                             | None -> assert false)
                                         | `Pr_title -> (
                                             match work_manifest.Wm.target with
                                             | Terrat_vcs_provider2.Target.Pr pr -> (
                                                 match Api.Pull_request.title pr with
                                                 | Some title -> Some ("pr-title", `String title)
                                                 | None -> None)
                                             | Terrat_vcs_provider2.Target.Drift _ -> None)
                                         | `Pr_number -> (
                                             match work_manifest.Wm.target with
                                             | Terrat_vcs_provider2.Target.Pr pr ->
                                                 Some
                                                   ( "pr-number",
                                                     `String
                                                       (Int.to_string (Api.Pull_request.id pr)) )
                                             | Terrat_vcs_provider2.Target.Drift _ -> None))
                                       dispatch_inputs
                                   in
                                   Inputs.
                                     {
                                       primary = Json_schema.Empty_obj.t;
                                       additional =
                                         Sln_map.String.of_list
                                           ([
                                              (* The action asks its compute node
                                                 for work, and a node can perform
                                                 more than one work manifest.  The
                                                 response of each poll names the
                                                 work manifest of that step. *)
                                              ( "work-token",
                                                `String (Ouuid.to_string compute_node_id) );
                                              ( "api-base-url",
                                                `String
                                                  (Terrat_config.api_base (Api.Config.config config)
                                                  ^ "/github") );
                                            ]
                                           @ dynamic_inputs
                                           @ (match work_manifest.Wm.environment with
                                             | Some env -> [ ("environment", `String env) ]
                                             | None -> [])
                                           @
                                           match work_manifest.Wm.runs_on with
                                           | Some runs_on ->
                                               [
                                                 ("runs_on", `String (Yojson.Safe.to_string runs_on));
                                               ]
                                           | None -> []);
                                     });
                            };
                        additional = Sln_map.String.empty;
                      }
                  Parameters.(
                    make
                      ~owner:(Api.Repo.owner repo)
                      ~repo:(Api.Repo.name repo)
                      ~workflow_id:(Workflow_id.V0 workflow_id)))
          in
          (* A [Missing_response] is a transport fault of the forge, not a verdict on the work:
             the dispatch reached it and the answer did not come back.  Retry it with a doubling
             delay before the job fails, because a failed dispatch stops the layered flow until
             the user comments [plan] again.  The ref-deleted answer below is a verdict and is
             not retried. *)
          Abbs_fc.retry
            ~f:dispatch
            ~while_:(Abbs_fc.finite_tries dispatch_tries Api.retryable_missing_response)
            ~betwixt:
              (Abbs_fc.series ~start:2.0 ~step:(( *. ) 1.5) (fun n _ ->
                   Logs.info (fun m -> m "%s : DISPATCH_RETRY : delay=%f" request_id n);
                   Abb.Sys.sleep (CCFloat.min n 8.0)))
          >>= function
          | Ok _ -> (
              match CCList.last_opt work_manifest.Wm.steps with
              | Some step ->
                  Terrat_telemetry.send
                    (Terrat_config.telemetry @@ Api.Config.config config)
                    (make_run_telemetry config step repo)
                  >>= fun () -> Abbs_fc.return_ok ()
              | None -> Abbs_fc.return_ok ())
          | Error (`Missing_response resp as err) when Api.ref_not_found resp ->
              (* The ref was deleted, for example by a merge, after the work
                 manifest was queued.  The run can never start, so the
                 dispatcher must abort the work manifest: one left running
                 blocks the applies of every other pull request on its
                 dirspaces. *)
              Logs.info (fun m ->
                  m
                    "%s : REF_NOT_FOUND : %s : %s : %s : %a"
                    request_id
                    (Api.Repo.owner repo)
                    (Api.Repo.name repo)
                    branch
                    Githubc2_abb.pp_call_err
                    err);
              Abbs_fc.return_err `Ref_not_found
          | Error (`Missing_response resp as err) -> (
              let module P = struct
                type t = { message : string } [@@deriving yojson { strict = false }]
              end in
              Logs.info (fun m ->
                  m
                    "%s : FAILED_TO_START : %s : %s : %s : %a"
                    request_id
                    (Api.Repo.owner repo)
                    (Api.Repo.name repo)
                    branch
                    Githubc2_abb.pp_call_err
                    err);
              match
                CCOption.wrap Yojson.Safe.from_string (Openapi.Response.value resp)
                |> CCResult.opt_map P.of_yojson
              with
              | Ok (Some { P.message }) ->
                  Abbs_fc.return_err (`Failed_to_start_with_msg_err message)
              | _ -> Abbs_fc.return_err `Failed_to_start)
          | Error (#Githubc2_abb.call_err as err) ->
              Logs.info (fun m ->
                  m
                    "%s : FAILED_TO_START : %s : %s : %s : %a"
                    request_id
                    (Api.Repo.owner repo)
                    (Api.Repo.name repo)
                    branch
                    Githubc2_abb.pp_call_err
                    err);
              Abbs_fc.return_err `Failed_to_start)
      | None ->
          Terrat_github.list_workflows
            ~owner:(Api.Repo.owner repo)
            ~repo:(Api.Repo.name repo)
            (Api.Client.to_native client)
          >>? fun workflows ->
          Logs.err (fun m ->
              m "%s : WORKFLOW_NOT_FOUND : repo=%s : %s" request_id (Api.Repo.to_string repo) branch);
          CCList.iter
            (fun (id, name, path) ->
              Logs.info (fun m ->
                  m "%s : WORKFLOWS : id=%d : name=%s : path=%s" request_id id name path))
            workflows;
          Error `Missing_workflow
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok _ as ret -> Abb.Future.return ret
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s: ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
    | Error (#Terrat_github.publish_comment_err as err) ->
        Logs.err (fun m -> m "%s: ERROR : %a" request_id Terrat_github.pp_publish_comment_err err);
        Abbs_fc.return_err `Error
    | Error (#Terrat_github.get_installation_access_token_err as err) ->
        Logs.err (fun m ->
            m "%s: ERROR : %a" request_id Terrat_github.pp_get_installation_access_token_err err);
        Abbs_fc.return_err `Error
    | Error
        ((`Missing_workflow | `Failed_to_start | `Failed_to_start_with_msg_err _ | `Ref_not_found)
         as err) -> Abbs_fc.return_err err
    | Error `Error -> Abbs_fc.return_err `Error

  let update_work_manifest_changes ~request_id db work_manifest_id changes =
    let module Tc = Terrat_change in
    let module Dsf = Tc.Dirspaceflow in
    let module Ds = Tc.Dirspace in
    let open Abb.Future.Infix_monad in
    Abbs_fc.List_result.iter
      ~f:(fun changes ->
        Metrics.Psql_query_time.time
          (Metrics.psql_query_time "insert_work_manifest_dirspaceflow")
          (fun () ->
            Pgsql_io.Prepared_stmt.execute
              db
              (Sql.insert_work_manifest_dirspaceflow ())
              (CCList.replicate (CCList.length changes) work_manifest_id)
              (CCList.map (fun { Dsf.dirspace = { Ds.dir; _ }; _ } -> dir) changes)
              (CCList.map (fun { Dsf.dirspace = { Ds.workspace; _ }; _ } -> workspace) changes)
              (CCList.map (fun { Dsf.workflow; _ } -> workflow) changes)))
      (CCList.chunks not_a_bad_chunk_size changes)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let update_work_manifest_denied_dirspaces ~request_id db work_manifest_id denied_dirspaces =
    let module Ch = Terrat_change in
    let module Wm = Terrat_work_manifest3 in
    let open Abb.Future.Infix_monad in
    let module Policy = struct
      type t = Terrat_base_repo_config_v1.Access_control.Match_list.t [@@deriving yojson]
    end in
    Abbs_fc.List_result.iter
      ~f:(fun denied_dirspaces ->
        Metrics.Psql_query_time.time
          (Metrics.psql_query_time "insert_work_manifest_access_control_denied_dirspace")
          (fun () ->
            Pgsql_io.Prepared_stmt.execute
              db
              Sql.insert_work_manifest_access_control_denied_dirspace
              (CCList.map
                 (fun { Wm.Deny.dirspace = { Ch.Dirspace.dir; _ }; _ } -> dir)
                 denied_dirspaces)
              (CCList.map
                 (fun { Wm.Deny.dirspace = { Ch.Dirspace.workspace; _ }; _ } -> workspace)
                 denied_dirspaces)
              (CCList.map
                 (fun { Wm.Deny.policy; _ } ->
                   (* This has a very awkward JSON conversion because we are
                    performing this insert by passing in a bunch of arrays
                    of values.  However policy is already an array and SQL
                    does not support multidimensional arrays where the
                    inner arrays can have different dimensions.  So we need
                    to convert the policy to a string so that we can pass
                    in an array of strings, and it needs to be in a format
                    postgresql can turn back into an array.  So we use JSON
                    as the intermediate representation. *)
                   CCOption.map (fun policy -> Policy.to_yojson policy) policy)
                 denied_dirspaces)
              (CCList.replicate (CCList.length denied_dirspaces) work_manifest_id)))
      (CCList.chunks not_a_bad_chunk_size denied_dirspaces)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let create ~request_id db work_manifest =
    let run =
      let module Wm = Terrat_work_manifest3 in
      let module Tc = Terrat_change in
      let module Dsf = Tc.Dirspaceflow in
      let module Ds = Tc.Dirspace in
      let open Abbs_fc.Infix_result_monad in
      let dirspaces_json =
        `List
          (CCList.map
             (fun dsf ->
               let ds = Dsf.to_dirspace dsf in
               `Assoc [ ("dir", `String ds.Ds.dir); ("workspace", `String ds.Ds.workspace) ])
             work_manifest.Wm.changes)
      in
      let dirspaces = dirspaces_json in
      let pull_number_opt =
        match work_manifest.Wm.target with
        | Terrat_vcs_provider2.Target.Pr pr -> Some (Api.Pull_request.id pr)
        | Terrat_vcs_provider2.Target.Drift _ -> None
      in
      let repo_id =
        match work_manifest.Wm.target with
        | Terrat_vcs_provider2.Target.Pr pr -> Api.Repo.id @@ Api.Pull_request.repo pr
        | Terrat_vcs_provider2.Target.Drift { repo; _ } -> Api.Repo.id repo
      in
      let run_kind =
        match work_manifest.Wm.target with
        | Terrat_vcs_provider2.Target.Pr _ -> "pr"
        | Terrat_vcs_provider2.Target.Drift _ -> "drift"
      in
      let run_type =
        CCOption.map_or
          ~default:""
          Terrat_work_manifest3.Step.to_string
          (CCList.last_opt work_manifest.Wm.steps)
      in
      let user =
        match work_manifest.Wm.initiator with
        | Wm.Initiator.User user -> Some user
        | Wm.Initiator.System -> None
      in
      Metrics.Psql_query_time.time (Metrics.psql_query_time "insert_work_manifest") (fun () ->
          Pgsql_io.Prepared_stmt.fetch
            db
            (Sql.insert_work_manifest ())
            ~f:(fun id state created_at -> (id, state, created_at))
            work_manifest.Wm.base_ref
            (CCOption.map CCInt64.of_int pull_number_opt)
            (CCInt64.of_int repo_id)
            run_type
            work_manifest.Wm.branch_ref
            (Terrat_tag_query.to_string work_manifest.Wm.tag_query)
            user
            dirspaces
            run_kind
            work_manifest.Wm.environment
            work_manifest.Wm.runs_on
            work_manifest.Wm.branch)
      >>= function
      | [] -> assert false
      | (id, state, created_at) :: _ -> (
          update_work_manifest_changes ~request_id db id work_manifest.Wm.changes
          >>= fun () ->
          update_work_manifest_denied_dirspaces ~request_id db id work_manifest.Wm.denied_dirspaces
          >>= fun () ->
          let work_manifest = { work_manifest with Wm.id; state; created_at; run_id = None } in
          match work_manifest.Wm.target with
          | Terrat_vcs_provider2.Target.Pr pr ->
              Abbs_fc.return_ok
                {
                  work_manifest with
                  Wm.target = Terrat_vcs_provider2.Target.Pr (Terrat_pull_request.set_diff () pr);
                }
          | Terrat_vcs_provider2.Target.Drift { repo = _; branch } ->
              Pgsql_io.Prepared_stmt.execute db (Sql.insert_drift_work_manifest ()) id branch
              >>| fun () -> work_manifest)
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok _ as ret -> Abb.Future.return ret
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
    | Error `Error -> Abbs_fc.return_err `Error

  let query' = Db.query_work_manifests
  let query = Db.query_work_manifest

  let query_by_run_id ~request_id db account run_id =
    let run =
      let open Abbs_fc.Infix_result_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        (Sql.select_work_manifest_by_run_id ())
        ~f:CCFun.id
        run_id
        (CCInt64.of_int (Api.Account.id account))
      >>= function
      | [] -> Abbs_fc.return_ok None
      | id :: _ -> query ~request_id db id
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok _ as r -> Abb.Future.return r
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error
    | Error `Error -> Abbs_fc.return_err `Error

  let update_state ~request_id db work_manifest_id state =
    let module Wm = Terrat_work_manifest3 in
    let sql =
      match state with
      | Wm.State.Running -> Sql.update_work_manifest_state_running
      | Wm.State.Completed -> Sql.update_work_manifest_state_completed
      | Wm.State.Aborted -> Sql.update_work_manifest_state_aborted
      | Wm.State.Queued -> assert false
    in
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "update_work_manifest_state") (fun () ->
        Pgsql_io.Prepared_stmt.execute db (sql ()) work_manifest_id)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let update_run_id ~request_id db work_manifest_id run_id =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time (Metrics.psql_query_time "update_work_manifest_run_id") (fun () ->
        Pgsql_io.Prepared_stmt.execute
          db
          (Sql.update_work_manifest_run_id ())
          work_manifest_id
          (Some run_id))
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let update_start_refs ~request_id db work_manifest_id ~start_sha ~start_dest_sha =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "update_work_manifest_start_refs")
      (fun () ->
        Pgsql_io.Prepared_stmt.execute
          db
          Sql.update_work_manifest_start_refs
          work_manifest_id
          (CCOption.map Api.Ref.to_string start_sha)
          (CCOption.map Api.Ref.to_string start_dest_sha))
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query_start_refs ~request_id db work_manifest_id =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "select_work_manifest_start_refs")
      (fun () ->
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_work_manifest_start_refs
          ~f:(fun start_sha start_dest_sha ->
            (CCOption.map Api.Ref.of_string start_sha, CCOption.map Api.Ref.of_string start_dest_sha))
          work_manifest_id)
    >>= function
    | Ok (refs :: _) -> Abbs_fc.return_ok refs
    | Ok [] -> Abbs_fc.return_ok (None, None)
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let update_result_refs ~request_id db work_manifest_id ~result_sha ~result_dest_sha =
    let open Abb.Future.Infix_monad in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "update_work_manifest_result_refs")
      (fun () ->
        Pgsql_io.Prepared_stmt.execute
          db
          Sql.update_work_manifest_result_refs
          work_manifest_id
          (CCOption.map Api.Ref.to_string result_sha)
          (CCOption.map Api.Ref.to_string result_dest_sha))
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let update_changes ~request_id db work_manifest_id dirspaceflows =
    let module Tc = Terrat_change in
    let module Dsf = Tc.Dirspaceflow in
    let module Ds = Tc.Dirspace in
    let open Abb.Future.Infix_monad in
    Abbs_fc.List_result.iter
      ~f:(fun changes ->
        Metrics.Psql_query_time.time
          (Metrics.psql_query_time "insert_work_manifest_dirspaceflow")
          (fun () ->
            Pgsql_io.Prepared_stmt.execute
              db
              (Sql.insert_work_manifest_dirspaceflow ())
              (CCList.replicate (CCList.length changes) work_manifest_id)
              (CCList.map (fun { Dsf.dirspace = { Ds.dir; _ }; _ } -> dir) changes)
              (CCList.map (fun { Dsf.dirspace = { Ds.workspace; _ }; _ } -> workspace) changes)
              (CCList.map (fun { Dsf.workflow; _ } -> workflow) changes)))
      (CCList.chunks not_a_bad_chunk_size dirspaceflows)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let update_denied_dirspaces ~request_id db work_manifest_id denied_dirspaces =
    let module Ch = Terrat_change in
    let module Wm = Terrat_work_manifest3 in
    let open Abb.Future.Infix_monad in
    let module Policy = struct
      type t = Terrat_base_repo_config_v1.Access_control.Match_list.t [@@deriving yojson]
    end in
    Abbs_fc.List_result.iter
      ~f:(fun denied_dirspaces ->
        Metrics.Psql_query_time.time
          (Metrics.psql_query_time "insert_work_manifest_access_control_denied_dirspace")
          (fun () ->
            Pgsql_io.Prepared_stmt.execute
              db
              Sql.insert_work_manifest_access_control_denied_dirspace
              (CCList.map
                 (fun { Wm.Deny.dirspace = { Ch.Dirspace.dir; _ }; _ } -> dir)
                 denied_dirspaces)
              (CCList.map
                 (fun { Wm.Deny.dirspace = { Ch.Dirspace.workspace; _ }; _ } -> workspace)
                 denied_dirspaces)
              (CCList.map
                 (fun { Wm.Deny.policy; _ } ->
                   (* This has a very awkward JSON conversion because we are
                    performing this insert by passing in a bunch of arrays
                    of values.  However policy is already an array and SQL
                    does not support multidimensional arrays where the
                    inner arrays can have different dimensions.  So we need
                    to convert the policy to a string so that we can pass
                    in an array of strings, and it needs to be in a format
                    postgresql can turn back into an array.  So we use JSON
                    as the intermediate representation. *)
                   CCOption.map (fun policy -> Policy.to_yojson policy) policy)
                 denied_dirspaces)
              (CCList.replicate (CCList.length denied_dirspaces) work_manifest_id)))
      (CCList.chunks not_a_bad_chunk_size denied_dirspaces)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let update_steps ~request_id db work_manifest_id steps =
    let open Abb.Future.Infix_monad in
    let run_type =
      CCOption.map_or ~default:"" Terrat_work_manifest3.Step.to_string (CCList.last_opt steps)
    in
    Metrics.Psql_query_time.time
      (Metrics.psql_query_time "update_run_type work_manifest_id")
      (fun () -> Pgsql_io.Prepared_stmt.execute db Sql.update_run_type work_manifest_id run_type)
    >>= function
    | Ok () -> Abbs_fc.return_ok ()
    | Error (#Pgsql_io.err as err) ->
        Prmths.Counter.inc_one Metrics.pgsql_errors_total;
        Logs.err (fun m -> m "%s : ERROR : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let result result =
    let module Wmr = Terrat_api_components.Work_manifest_dirspace_result in
    let module R = Terrat_api_components_work_manifest_tf_operation_result in
    let module Hooks_output = Terrat_api_components.Hook_outputs in
    let success = result.R.overall.R.Overall.success in
    let pre_hooks_status =
      let module Run = Terrat_api_components.Workflow_output_run in
      let module Env = Terrat_api_components.Workflow_output_env in
      let module Checkout = Terrat_api_components.Workflow_output_checkout in
      let module Ce = Terrat_api_components.Workflow_output_cost_estimation in
      let module Oidc = Terrat_api_components.Workflow_output_oidc in
      let module Drift_create_issue = Terrat_api_components.Workflow_output_drift_create_issue in
      result.R.overall.R.Overall.outputs.Hooks_output.pre
      |> CCList.for_all
           Hooks_output.Pre.Items.(
             function
             | Workflow_output_run Run.{ success; _ }
             | Workflow_output_env Env.{ success; _ }
             | Workflow_output_checkout Checkout.{ success; _ }
             | Workflow_output_cost_estimation Ce.{ success; _ }
             | Workflow_output_oidc Oidc.{ success; _ }
             | Workflow_output_drift_create_issue Drift_create_issue.{ success; _ } -> success)
    in
    let post_hooks_status =
      let module Run = Terrat_api_components.Workflow_output_run in
      let module Env = Terrat_api_components.Workflow_output_env in
      let module Oidc = Terrat_api_components.Workflow_output_oidc in
      let module Drift_create_issue = Terrat_api_components.Workflow_output_drift_create_issue in
      result.R.overall.R.Overall.outputs.Hooks_output.post
      |> CCList.for_all
           Hooks_output.Post.Items.(
             function
             | Workflow_output_run Run.{ success; _ }
             | Workflow_output_env Env.{ success; _ }
             | Workflow_output_oidc Oidc.{ success; _ }
             | Workflow_output_drift_create_issue Drift_create_issue.{ success; _ } -> success)
    in
    let dirspaces_success =
      CCList.map
        (fun Wmr.{ path; workspace; success; _ } ->
          ({ Terrat_change.Dirspace.dir = path; workspace }, success))
        result.R.dirspaces
    in
    {
      Terrat_vcs_provider2.Work_manifest_result.overall_success = success;
      pre_hooks_success = pre_hooks_status;
      post_hooks_success = post_hooks_status;
      dirspaces_success;
      (* Legacy runner results do not carry per-step resource summaries. *)
      dirspaces_resource_summary = [];
    }

  let result2 result =
    let module R2 = Terrat_api_components.Work_manifest_tf_operation_result2 in
    let by_scope = By_scope.group result.R2.steps in

    let hooks_pre =
      CCList.Assoc.get ~eq:Scope.equal (Scope.Run { flow = "hooks"; subflow = "pre" }) by_scope
    in
    let hooks_post =
      CCList.Assoc.get ~eq:Scope.equal (Scope.Run { flow = "hooks"; subflow = "post" }) by_scope
    in
    let dirspaces =
      CCList.filter_map
        (function
          | Scope.Dirspace dirspace, steps -> Some (dirspace, steps)
          | _ -> None)
        by_scope
    in
    let pre_hooks_success = Scope.steps_success (CCOption.get_or ~default:[] hooks_pre) in
    let post_hooks_success = Scope.steps_success (CCOption.get_or ~default:[] hooks_post) in
    let dirspaces_resource_summary =
      CCList.filter_map
        (fun (dirspace, steps) ->
          CCOption.map (fun resource_summary -> (dirspace, resource_summary))
          @@ Terrat_vcs_provider2.Resource_summary.of_steps steps)
        dirspaces
    in
    let dirspaces_success =
      CCList.map (fun (dirspace, steps) -> (dirspace, Scope.steps_success steps)) dirspaces
    in
    let overall_success = CCList.for_all (fun (_, steps) -> Scope.steps_success steps) by_scope in
    {
      Terrat_vcs_provider2.Work_manifest_result.overall_success;
      pre_hooks_success;
      post_hooks_success;
      dirspaces_success;
      dirspaces_resource_summary;
    }
end

module Stacks = struct
  include Terrat_vcs_stacks.Make (struct
    module Installation_id = Api.Account.Id
    module Repo_id = Api.Repo.Id
    module Pull_request_id = Api.Pull_request.Id
    module Config = Api.Config

    type db = Db.t

    let vcs = name
    let route_root () = Brtl_rtng.Route.(rel / "api" / "v1")

    module Sql = struct
      let select_stacks_sql = Mql_sql.read [%blob "sql/select_stacks.sql"]

      let select_stacks () =
        Pgsql_io.Typed_sql.(
          sql
          //
          (* stacks *)
          Ret.u Ret.json CCFun.(Terrat_api_components.Stacks.of_yojson %> CCOption.of_result)
          /^ select_stacks_sql
          /% Var.bigint "repo_id"
          /% Var.bigint "pull_number")

      let upsert_stacks_sql = Mql_sql.read [%blob "sql/upsert_stacks.sql"]

      let upsert_stacks () =
        Pgsql_io.Typed_sql.(
          sql
          /^ upsert_stacks_sql
          /% Var.bigint "repo_id"
          /% Var.bigint "pull_number"
          /% Var.json "stacks")

      let select_dirspace_states_sql = Mql_sql.read [%blob "sql/select_dirspace_stack_states.sql"]

      let select_dirspace_states () =
        Pgsql_io.Typed_sql.(
          sql
          //
          (* dir *)
          Ret.text
          //
          (* workspace *)
          Ret.text
          //
          (* state *)
          Ret.text
          /^ select_dirspace_states_sql
          /% Var.bigint "repo_id"
          /% Var.bigint "pull_number")
    end

    let store_stacks ~request_id ~installation_id:_ ~repo_id ~pull_request_id stacks db =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.execute
        db
        (Sql.upsert_stacks ())
        (CCInt64.of_int repo_id)
        (CCInt64.of_int pull_request_id)
        (Terrat_api_components.Stacks.to_yojson stacks)
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query_stacks ~request_id ~installation_id:_ ~repo_id ~pull_request_id db =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        (Sql.select_stacks ())
        ~f:CCFun.id
        (CCInt64.of_int repo_id)
        (CCInt64.of_int pull_request_id)
      >>= function
      | Ok r -> Abbs_fc.return_ok (CCOption.of_list r)
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query_dirspace_states ~request_id ~installation_id:_ ~repo_id ~pull_request_id db =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        (Sql.select_dirspace_states ())
        ~f:(fun dir workspace state ->
          let state =
            CCResult.get_or_failwith @@ Terrat_api_components_stack_state.of_yojson (`String state)
          in
          { Terrat_vcs_stacks.Dirspace_state.dirspace = { Terrat_dirspace.dir; workspace }; state })
        (CCInt64.of_int repo_id)
        (CCInt64.of_int pull_request_id)
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let enforce_installation_access = enforce_installation_access
  end)
end

module Job_context = struct
  module Tjc = Terrat_job_context

  module Sql = struct
    let select_or_insert_pull_request_context_sql =
      Mql_sql.read [%blob "sql/select_or_insert_pull_request_context.sql"]

    let select_or_insert_pull_request_context =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* created_at *)
        Ret.text
        //
        (* updated_at *)
        Ret.text
        /^ select_or_insert_pull_request_context_sql
        /% Var.bigint "repo_id"
        /% Var.bigint "pull_number")

    let select_or_insert_branch_context_sql =
      Mql_sql.read [%blob "sql/select_or_insert_branch_context.sql"]

    let select_or_insert_branch_context =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* created_at *)
        Ret.text
        //
        (* updated_at *)
        Ret.text
        /^ select_or_insert_branch_context_sql
        /% Var.bigint "repo_id"
        /% Var.text "branch")

    let scope_of_json =
      let module C = Terrat_job_context_param_context in
      let module P = Terrat_job_context_param_pull_request in
      let module B = Terrat_job_context_param_branch in
      let module Bb = Terrat_job_context_param_branch_dest_branch in
      let module S = Terrat_job_context.Context.Scope in
      CCFun.(
        C.of_yojson
        %> CCResult.to_opt
        %> CCOption.map (function
          | C.Pull_request { P.pull_request } -> S.Pull_request pull_request
          | C.Branch { B.branch } -> S.Branch (Api.Ref.of_string branch, None)
          | C.Branch_dest_branch { Bb.branch; dest_branch } ->
              S.Branch (Api.Ref.of_string branch, Some (Api.Ref.of_string dest_branch))))

    let select_context_by_id_sql = Mql_sql.read [%blob "sql/select_context_by_id.sql"]

    let select_context_by_id =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* created_at *)
        Ret.text
        //
        (* scope *)
        Ret.(u json scope_of_json)
        //
        (* updated_at *)
        Ret.text
        /^ select_context_by_id_sql
        /% Var.uuid "id")

    let string_of_state = function
      | Tjc.Job.State.Running -> "running"
      | Tjc.Job.State.Completed -> "completed"
      | Tjc.Job.State.Failed -> "failed"

    let state_of_string = function
      | "running" -> Some Tjc.Job.State.Running
      | "completed" -> Some Tjc.Job.State.Completed
      | "failed" -> Some Tjc.Job.State.Failed
      | _ -> None

    module Type_ = struct
      let kind_to_json =
        let module K = Terrat_job_context.Job.Type_.Kind in
        let module O = Terrat_job_type_kind in
        let module Kd = Terrat_job_type_kind_drift in
        CCOption.map (function K.Drift { reconcile; restart_on_change } ->
            O.Kind_drift { Kd.reconcile; restart_on_change; type_ = `Drift })

      let json_to_kind =
        let module K = Terrat_job_context.Job.Type_.Kind in
        let module O = Terrat_job_type_kind in
        let module Kd = Terrat_job_type_kind_drift in
        CCOption.map (function O.Kind_drift { Kd.reconcile; restart_on_change; type_ = _ } ->
            K.Drift { reconcile; restart_on_change })

      (* An empty map writes no object, so the JSON of a run with no parameters
         stays byte-identical to what a build before the field wrote.  The read
         side answers the empty map for an absent field for the same reason:
         every row written before the field existed must still decode. *)
      let run_params_to_json =
        let module P = Terrat_job_type_run_params in
        let module T = Terrat_job_context.Job.Type_.Params in
        fun map ->
          if T.equal map Sln_map.String.empty then None
          else Some (P.make ~additional:map Json_schema.Empty_obj.t)

      let run_params_of_json =
        let module P = Terrat_job_type_run_params in
        CCOption.map_or ~default:Sln_map.String.empty (fun p -> p.P.additional)

      (* [force_fail] is written by [update_job_force_fail] after the job is inserted, and it is
         read by [select_job_force_fail], so the domain type does not carry it: this codec writes
         it as absent, so the bytes of a new job are unchanged, and drops it on the way back in.
         The schema declares it so the strict decode of a row that holds it does not fail. *)
      let to_json =
        let module T = Terrat_job_context.Job.Type_ in
        let module Jt = Terrat_job_type in
        CCFun.(
          (function
          | T.Apply { tag_query; kind; force; parameters } ->
              Jt.Type.Apply
                {
                  Jt.Apply.type_ = `Apply;
                  tag_query = Some (Terrat_tag_query.to_string tag_query);
                  kind = kind_to_json kind;
                  force;
                  force_fail = None;
                  run_params = run_params_to_json parameters;
                }
          | T.Autoapply ->
              Jt.Type.Apply
                {
                  Jt.Apply.type_ = `Apply;
                  tag_query = None;
                  kind = None;
                  force = false;
                  force_fail = None;
                  run_params = None;
                }
          | T.Autoplan ->
              Jt.Type.Plan
                {
                  Jt.Plan.type_ = `Plan;
                  tag_query = None;
                  kind = None;
                  force_fail = None;
                  run_params = None;
                }
          | T.Plan { tag_query; kind; parameters } ->
              Jt.Type.Plan
                {
                  Jt.Plan.type_ = `Plan;
                  tag_query = Some (Terrat_tag_query.to_string tag_query);
                  kind = kind_to_json kind;
                  force_fail = None;
                  run_params = run_params_to_json parameters;
                }
          | T.Gate_approval { tokens } ->
              Jt.Type.Gate_approval { Jt.Gate_approval.type_ = `Gate_approval; tokens }
          | T.Help -> Jt.Type.Help { Jt.Help.type_ = `Help }
          | T.Index -> Jt.Type.Index { Jt.Index.type_ = `Index }
          | T.Repo_config -> Jt.Type.Repo_config { Jt.Repo_config.type_ = `Repo_config }
          | T.Unlock unlocks -> Jt.Type.Unlock { Jt.Unlock.type_ = `Unlock; ids = unlocks }
          | T.Push -> Jt.Type.Push { Jt.Push.type_ = `Push })
          %> Jt.Type.to_yojson)

      let of_json =
        let module T = Terrat_job_context.Job.Type_ in
        let module Jt = Terrat_job_type in
        CCFun.(
          Jt.Type.of_yojson
          %> CCResult.to_opt
          %> CCOption.flat_map (function
            | Jt.Type.Apply
                {
                  Jt.Apply.type_ = _;
                  tag_query = Some tag_query;
                  kind;
                  force;
                  force_fail = _;
                  run_params;
                } ->
                Some
                  (T.Apply
                     {
                       tag_query = CCResult.get_exn @@ Terrat_tag_query.of_string tag_query;
                       kind = json_to_kind kind;
                       force;
                       parameters = run_params_of_json run_params;
                     })
            | Jt.Type.Apply
                {
                  Jt.Apply.type_ = _;
                  tag_query = None;
                  kind = _;
                  force = _;
                  force_fail = _;
                  run_params = _;
                } -> Some T.Autoapply
            | Jt.Type.Plan
                { Jt.Plan.type_ = _; tag_query = Some tag_query; kind; force_fail = _; run_params }
              ->
                Some
                  (T.Plan
                     {
                       tag_query = CCResult.get_exn @@ Terrat_tag_query.of_string tag_query;
                       kind = json_to_kind kind;
                       parameters = run_params_of_json run_params;
                     })
            | Jt.Type.Plan
                { Jt.Plan.type_ = _; tag_query = None; kind = _; force_fail = _; run_params = _ } ->
                Some T.Autoplan
            | Jt.Type.Repo_config { Jt.Repo_config.type_ = _ } -> Some T.Repo_config
            | Jt.Type.Unlock { Jt.Unlock.type_ = _; ids } -> Some (T.Unlock ids)
            | Jt.Type.Gate_approval { Jt.Gate_approval.type_ = _; tokens } ->
                Some (T.Gate_approval { tokens })
            | Jt.Type.Help { Jt.Help.type_ = _ } -> Some T.Help
            | Jt.Type.Index { Jt.Index.type_ = _ } -> Some T.Index
            | Jt.Type.Push { Jt.Push.type_ = _ } -> Some T.Push))
    end

    let string_of_initiator = Api.User.to_string
    let initiator_of_string = CCFun.(Api.User.make %> CCOption.return)
    let insert_job_sql = Mql_sql.read [%blob "sql/insert_job.sql"]

    let insert_job =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* created_at *)
        Ret.text
        //
        (* updated_at *)
        Ret.text
        /^ insert_job_sql
        /% Var.uuid "context_id"
        /% Var.ud (Var.text "state") string_of_state
        /% Var.ud (Var.json "params") Type_.to_json
        /% Var.ud (Var.option (Var.text "initiator")) (CCOption.map string_of_initiator)
        /% Var.option (Var.uuid "continuation_of"))

    let lock_job_sql = Mql_sql.read [%blob "sql/lock_job.sql"]

    let lock_job =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        /^ lock_job_sql
        /% Var.uuid "job_id")

    let select_job_origin_sql = Mql_sql.read [%blob "sql/select_job_origin.sql"]

    let select_job_origin =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* context_id *)
        Ret.uuid
        //
        (* type *)
        Ret.(u json Type_.of_json)
        //
        (* state *)
        Ret.(u text state_of_string)
        //
        (* initiator *)
        Ret.(option (u text initiator_of_string))
        //
        (* created_at *)
        Ret.text
        //
        (* updated_at *)
        Ret.text
        //
        (* completed_at *)
        Ret.(option text)
        /^ select_job_origin_sql
        /% Var.uuid "id")

    let select_job_by_id_sql = Mql_sql.read [%blob "sql/select_job_by_id.sql"]

    let select_job_by_id =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* context_id *)
        Ret.uuid
        //
        (* type *)
        Ret.(u json Type_.of_json)
        //
        (* state *)
        Ret.(u text state_of_string)
        //
        (* initiator *)
        Ret.(option (u text initiator_of_string))
        //
        (* created_at *)
        Ret.text
        //
        (* updated_at *)
        Ret.text
        //
        (* completed_at *)
        Ret.(option text)
        /^ select_job_by_id_sql
        /% Var.uuid "id")

    let select_explicit_plan_job_sql = Mql_sql.read [%blob "sql/select_explicit_plan_job.sql"]

    let select_explicit_plan_job =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        /^ select_explicit_plan_job_sql
        /% Var.uuid "context_id")

    let select_jobs_with_queued_work_manifests_sql =
      Mql_sql.read [%blob "sql/select_jobs_with_queued_work_manifests.sql"]

    let select_jobs_with_queued_work_manifests =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        /^ select_jobs_with_queued_work_manifests_sql
        /% Var.uuid "context_id")

    let select_job_by_work_manifest_id_sql =
      Mql_sql.read [%blob "sql/select_job_by_work_manifest_id.sql"]

    let select_job_by_work_manifest_id =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* context_id *)
        Ret.uuid
        //
        (* type *)
        Ret.(u json Type_.of_json)
        //
        (* state *)
        Ret.(u text state_of_string)
        //
        (* initiator *)
        Ret.(option (u text initiator_of_string))
        //
        (* created_at *)
        Ret.text
        //
        (* updated_at *)
        Ret.text
        //
        (* completed_at *)
        Ret.(option text)
        /^ select_job_by_work_manifest_id_sql
        /% Var.uuid "work_manifest")

    let update_job_state_sql = Mql_sql.read [%blob "sql/update_job_state.sql"]

    let update_job_state =
      Pgsql_io.Typed_sql.(
        sql /^ update_job_state_sql /% Var.uuid "job" /% Var.ud (Var.text "state") string_of_state)

    let update_job_force_fail_sql = Mql_sql.read [%blob "sql/update_job_force_fail.sql"]

    let update_job_force_fail =
      Pgsql_io.Typed_sql.(
        sql /^ update_job_force_fail_sql /% Var.uuid "job" /% Var.boolean "force_fail")

    let select_job_force_fail_sql = Mql_sql.read [%blob "sql/select_job_force_fail.sql"]

    let select_job_force_fail =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* force_fail *)
        Ret.boolean
        /^ select_job_force_fail_sql
        /% Var.uuid "job")

    let abort_live_work_manifests_for_job_sql =
      Mql_sql.read [%blob "sql/abort_live_work_manifests_for_job.sql"]

    let abort_live_work_manifests_for_job =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* work manifest id *)
        Ret.uuid
        /^ abort_live_work_manifests_for_job_sql
        /% Var.uuid "job")

    let upsert_job_work_manifest_sql = Mql_sql.read [%blob "sql/upsert_job_work_manifest.sql"]

    let upsert_job_work_manifest =
      Pgsql_io.Typed_sql.(
        sql /^ upsert_job_work_manifest_sql /% Var.uuid "job" /% Var.uuid "work_manifest")

    let select_job_work_manifests_sql = Mql_sql.read [%blob "sql/select_job_work_manifests.sql"]

    let select_job_work_manifests =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* work_manifest_id *)
        Ret.uuid
        /^ select_job_work_manifests_sql
        /% Var.uuid "job")

    let to_compute_node_state =
      Tjc.Compute_node.State.(
        function
        | "queued" -> Some Queued
        | "starting" -> Some Starting
        | "running" -> Some Running
        | "terminated" -> Some Terminated
        | _ -> None)

    let to_capabilities = CCFun.(Tjc.Compute_node.Capabilities.of_yojson %> CCOption.of_result)
    let insert_compute_node_sql = Mql_sql.read [%blob "sql/insert_compute_node.sql"]

    let insert_compute_node () =
      Pgsql_io.Typed_sql.(
        sql
        (* id *)
        // Ret.uuid
        (* state *)
        // Ret.u Ret.text to_compute_node_state
        (* created_at *)
        // Ret.text
        (* updated_at *)
        // Ret.text
        /^ insert_compute_node_sql
        /% Var.(ud (json "capabilities") Tjc.Compute_node.Capabilities.to_yojson))

    let select_compute_node_sql = Mql_sql.read [%blob "sql/select_compute_node.sql"]

    let select_compute_node () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* state *)
        Ret.u Ret.text to_compute_node_state
        //
        (* capabilities *)
        Ret.u Ret.json to_capabilities
        //
        (* created_at *)
        Ret.text
        //
        (* updated_at *)
        Ret.text
        /^ select_compute_node_sql
        /% Var.uuid "id")

    let state_of_string =
      let module S = Tjc.Compute_node_work.State in
      function
      | "created" -> Some S.Created
      | "completed" -> Some S.Completed
      | "aborted" -> Some S.Aborted
      | _ -> None

    let work_of_json = CCFun.(Terrat_api_components.Work_manifest.of_yojson %> CCResult.to_opt)

    let select_compute_node_by_work_manifest_sql =
      Mql_sql.read [%blob "sql/select_compute_node_by_work_manifest.sql"]

    let select_compute_node_by_work_manifest () =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* id *)
        Ret.uuid
        //
        (* state *)
        Ret.u Ret.text to_compute_node_state
        //
        (* capabilities *)
        Ret.u Ret.json to_capabilities
        //
        (* created_at *)
        Ret.text
        //
        (* updated_at *)
        Ret.text
        /^ select_compute_node_by_work_manifest_sql
        /% Var.uuid "work_manifest_id")

    let select_compute_node_work_sql = Mql_sql.read [%blob "sql/select_compute_node_work.sql"]

    let select_compute_node_work =
      Pgsql_io.Typed_sql.(
        sql
        //
        (* created_at *)
        Ret.text
        //
        (* state *)
        Ret.(u text state_of_string)
        //
        (* work *)
        Ret.(option (u json work_of_json))
        //
        (* work_manifest *)
        Ret.uuid
        /^ select_compute_node_work_sql
        /% Var.uuid "compute_node_id")

    let string_of_state =
      let module S = Tjc.Compute_node.State in
      function
      | S.Queued -> "queued"
      | S.Starting -> "starting"
      | S.Running -> "running"
      | S.Terminated -> "terminated"

    let update_compute_node_state_sql = Mql_sql.read [%blob "sql/update_compute_node_state.sql"]

    let update_compute_node_state =
      Pgsql_io.Typed_sql.(
        sql
        /^ update_compute_node_state_sql
        /% Var.uuid "compute_node_id"
        /% Var.(ud (text "state") string_of_state))

    let move_compute_node_work_sql = Mql_sql.read [%blob "sql/move_compute_node_work.sql"]

    let move_compute_node_work =
      Pgsql_io.Typed_sql.(
        sql /^ move_compute_node_work_sql /% Var.uuid "compute_node_id" /% Var.uuid "work_manifest")

    let update_compute_node_capabilities_sql =
      Mql_sql.read [%blob "sql/update_compute_node_capabilities.sql"]

    let update_compute_node_capabilities =
      Pgsql_io.Typed_sql.(
        sql
        /^ update_compute_node_capabilities_sql
        /% Var.uuid "compute_node_id"
        /% Var.(ud (json "capabilities") Tjc.Compute_node.Capabilities.to_yojson))

    let upsert_compute_node_work_sql = Mql_sql.read [%blob "sql/upsert_compute_node_work.sql"]

    let upsert_compute_node_work =
      Pgsql_io.Typed_sql.(
        sql
        /^ upsert_compute_node_work_sql
        /% Var.uuid "compute_node_id"
        /% Var.uuid "work_manifest"
        /% Var.(option (ud (json "work") Terrat_api_components.Work_manifest.to_yojson)))
  end

  let create_or_get_for_pull_request ~request_id db _account repo pull_request_id =
    let run =
      let open Abbs_fc.Infix_result_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        Sql.select_or_insert_pull_request_context
        ~f:(fun id created_at updated_at -> (id, created_at, updated_at))
        (CCInt64.of_int @@ Api.Repo.id repo)
        (CCInt64.of_int @@ pull_request_id)
      >>= function
      | [] -> assert false
      | (id, created_at, updated_at) :: _ ->
          Abbs_fc.return_ok
            {
              Tjc.Context.created_at;
              id;
              scope = Tjc.Context.Scope.Pull_request pull_request_id;
              updated_at;
            }
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok _ as ret -> Abb.Future.return ret
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m ->
            m
              "%s : JOB_CONTEXT : CREATE_OR_GET_FOR_PULL_REQUEST : %a"
              request_id
              Pgsql_io.pp_err
              err);
        Abbs_fc.return_err `Error

  let create_or_get_for_branch ~request_id db _account repo branch =
    let run =
      let open Abbs_fc.Infix_result_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        Sql.select_or_insert_branch_context
        ~f:(fun id created_at updated_at -> (id, created_at, updated_at))
        (CCInt64.of_int @@ Api.Repo.id repo)
        (Api.Ref.to_string branch)
      >>= function
      | [] -> assert false
      | (id, created_at, updated_at) :: _ ->
          Abbs_fc.return_ok
            {
              Tjc.Context.created_at;
              id;
              scope = Tjc.Context.Scope.Branch (branch, None);
              updated_at;
            }
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok _ as ret -> Abb.Future.return ret
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m ->
            m "%s : JOB_CONTEXT : CREATE_OR_GET_FOR_BRANCH : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  let query ~request_id db id =
    let open Abb.Future.Infix_monad in
    Pgsql_io.Prepared_stmt.fetch
      db
      Sql.select_context_by_id
      ~f:(fun created_at scope updated_at ->
        { Terrat_job_context.Context.created_at; id; scope; updated_at })
      id
    >>= function
    | Ok r -> Abbs_fc.return_ok (CCOption.of_list r)
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : CONTEXT : QUERY : %a" request_id Pgsql_io.pp_err err);
        Abbs_fc.return_err `Error

  module Job = struct
    let query_context = query

    let create ~request_id ?continuation_of db type_ context initiator =
      let run =
        let open Abbs_fc.Infix_result_monad in
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.insert_job
          ~f:(fun id created_at updated_at -> (id, created_at, updated_at))
          context.Tjc.Context.id
          Tjc.Job.State.Running
          type_
          initiator
          continuation_of
        >>= function
        | [] -> assert false
        | (id, created_at, _updated_at) :: _ ->
            Abbs_fc.return_ok
              {
                Tjc.Job.completed_at = None;
                context;
                created_at;
                id;
                initiator;
                state = Tjc.Job.State.Running;
                type_;
                updated_at = created_at;
              }
      in
      let open Abb.Future.Infix_monad in
      run
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : JOB : CREATE : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    (* Hold the row of the job until the transaction of the caller ends.  A
       caller that decides one thing from the rows of the job reads under this
       hold, so two callers do not both decide from the state before the other's
       write.  Nothing is read under it. *)
    let lock ~request_id db ~job_id =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.fetch db Sql.lock_job ~f:CCFun.id job_id
      >>= function
      | Ok _ -> Abbs_fc.return_ok ()
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : JOB : LOCK : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query ~request_id db ~job_id =
      let run =
        let open Abbs_fc.Infix_result_monad in
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_job_by_id
          ~f:(fun id context_id type_ state initiator created_at updated_at completed_at ->
            (id, context_id, type_, state, initiator, created_at, updated_at, completed_at))
          job_id
        >>= function
        | [] -> Abbs_fc.return_ok None
        | (id, context_id, type_, state, initiator, created_at, updated_at, completed_at) :: _ -> (
            query_context ~request_id db context_id
            >>= function
            | None -> assert false
            | Some context ->
                let module J = Terrat_job_context.Job in
                Abbs_fc.return_ok
                  (Some
                     {
                       J.completed_at;
                       context;
                       created_at;
                       id;
                       initiator;
                       state;
                       type_;
                       updated_at;
                     }))
      in
      let open Abb.Future.Infix_monad in
      run
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error `Error -> Abbs_fc.return_err `Error
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : JOB : QUERY : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query_origin ~request_id db ~job_id () =
      let run =
        let open Abbs_fc.Infix_result_monad in
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_job_origin
          ~f:(fun id context_id type_ state initiator created_at updated_at completed_at ->
            (id, context_id, type_, state, initiator, created_at, updated_at, completed_at))
          job_id
        >>= function
        | [] -> Abbs_fc.return_ok None
        | (id, context_id, type_, state, initiator, created_at, updated_at, completed_at) :: _ -> (
            query_context ~request_id db context_id
            >>= function
            | None -> assert false
            | Some context ->
                let module J = Terrat_job_context.Job in
                Abbs_fc.return_ok
                  (Some
                     {
                       J.completed_at;
                       context;
                       created_at;
                       id;
                       initiator;
                       state;
                       type_;
                       updated_at;
                     }))
      in
      let open Abb.Future.Infix_monad in
      run
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error `Error -> Abbs_fc.return_err `Error
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : JOB : QUERY_ORIGIN : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query_all_by_context_id ~request_id:_ _db ~context_id:_ () = raise (Failure "nyi")
    let query_pending_by_context_id ~request_id:_ _db ~context_id:_ () = raise (Failure "nyi")

    let query_explicit_plan_exists ~request_id db ~context_id () =
      let run =
        let open Abbs_fc.Infix_result_monad in
        Pgsql_io.Prepared_stmt.fetch db Sql.select_explicit_plan_job ~f:CCFun.id context_id
        >>= fun rows -> Abbs_fc.return_ok (not (CCList.is_empty rows))
      in
      let open Abb.Future.Infix_monad in
      run
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m ->
              m "%s : JOB : QUERY_EXPLICIT_PLAN_EXISTS : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query_with_queued_work_manifests ~request_id db ~context_id () =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        Sql.select_jobs_with_queued_work_manifests
        ~f:CCFun.id
        context_id
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m ->
              m "%s : JOB : QUERY_WITH_QUEUED_WORK_MANIFESTS : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query_by_work_manifest_id ~request_id db ~work_manifest_id () =
      let run =
        let open Abbs_fc.Infix_result_monad in
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_job_by_work_manifest_id
          ~f:(fun id context_id type_ state initiator created_at updated_at completed_at ->
            (id, context_id, type_, state, initiator, created_at, updated_at, completed_at))
          work_manifest_id
        >>= function
        | [] -> Abbs_fc.return_ok None
        | (id, context_id, type_, state, initiator, created_at, updated_at, completed_at) :: _ -> (
            query_context ~request_id db context_id
            >>= function
            | None -> assert false
            | Some context ->
                let module J = Terrat_job_context.Job in
                Abbs_fc.return_ok
                  (Some
                     {
                       J.completed_at;
                       context;
                       created_at;
                       id;
                       initiator;
                       state;
                       type_;
                       updated_at;
                     }))
      in
      let open Abb.Future.Infix_monad in
      run
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error `Error -> Abbs_fc.return_err `Error
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : JOB : QUERY : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    (* Making a job terminal also aborts any work manifest of its own that is
       still live.  Nothing will process their results once the job is
       terminal, so they would otherwise sit queued or running forever and
       block every future operation on their dirspaces. *)
    let update_state ~request_id db ~job_id state =
      let run =
        let open Abbs_fc.Infix_result_monad in
        Pgsql_io.Prepared_stmt.execute db Sql.update_job_state job_id state
        >>= fun () ->
        match state with
        | Terrat_job_context.Job.State.(Completed | Failed) ->
            Pgsql_io.Prepared_stmt.fetch db Sql.abort_live_work_manifests_for_job ~f:CCFun.id job_id
            >>| fun ids ->
            CCList.iter
              (fun id ->
                Logs.info (fun m ->
                    m
                      "%s : JOB : ABORT_LIVE_WORK_MANIFEST : job=%a : work_manifest=%a"
                      request_id
                      Uuidm.pp
                      job_id
                      Uuidm.pp
                      id))
              ids;
            ()
        | Terrat_job_context.Job.State.Running -> Abbs_fc.return_ok ()
      in
      let open Abb.Future.Infix_monad in
      run
      >>= function
      | Ok () -> Abbs_fc.return_ok ()
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : JOB : UPDATE_STATE : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let set_force_fail ~request_id db ~job_id ~force_fail =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.execute db Sql.update_job_force_fail job_id force_fail
      >>= function
      | Ok () -> Abbs_fc.return_ok ()
      | Error (#Pgsql_io.err as err) ->
          Prmths.Counter.inc_one Metrics.pgsql_errors_total;
          Logs.err (fun m -> m "%s : JOB : SET_FORCE_FAIL : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query_force_fail ~request_id db ~job_id =
      let run =
        let open Abbs_fc.Infix_result_monad in
        Pgsql_io.Prepared_stmt.fetch db Sql.select_job_force_fail ~f:CCFun.id job_id
        >>= fun rows ->
        Abbs_fc.return_ok
          (match rows with
          | forced :: _ -> forced
          | [] -> false)
      in
      let open Abb.Future.Infix_monad in
      run
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : JOB : QUERY_FORCE_FAIL : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let add_work_manifest ~request_id db ~job_id ~work_manifest_id () =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.execute db Sql.upsert_job_work_manifest job_id work_manifest_id
      >>= function
      | Ok () -> Abbs_fc.return_ok ()
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : JOB : ADD_WORK_MANIFEST : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query_work_manifests ~request_id db ~job_id () =
      let run =
        let open Abbs_fc.Infix_result_monad in
        Pgsql_io.Prepared_stmt.fetch db Sql.select_job_work_manifests ~f:CCFun.id job_id
        >>= fun work_manifests -> Work_manifest.query' ~request_id db work_manifests
      in
      let open Abb.Future.Infix_monad in
      run
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error `Error -> Abbs_fc.return_err `Error
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m ->
              m "%s : JOB : QUERY_WORK_MANIFESTS : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error
  end

  module Compute_node = struct
    let create ~request_id ~capabilities db =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        (Sql.insert_compute_node ())
        ~f:(fun id state created_at updated_at -> (id, state, created_at, updated_at))
        capabilities
      >>= function
      | Ok [] -> assert false
      | Ok ((id, state, created_at, updated_at) :: _) ->
          Abbs_fc.return_ok { Tjc.Compute_node.id; state; capabilities; created_at; updated_at }
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : COMPUTE_NODE : CREATE : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query ~request_id ~compute_node_id db =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        (Sql.select_compute_node ())
        ~f:(fun id state capabilities created_at updated_at ->
          { Tjc.Compute_node.id; state; capabilities; created_at; updated_at })
        compute_node_id
      >>= function
      | Ok [] -> Abbs_fc.return_ok None
      | Ok (compute_node :: _) -> Abbs_fc.return_ok (Some compute_node)
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : COMPUTE_NODE : CREATE : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    (* Hold the row of the node until the transaction of the caller ends.  The
       read that finds a node holds no row, so a caller that writes from what it
       read of the node takes this hold first.  Nothing is read under it. *)
    let lock ~request_id ~compute_node_id db =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        (Sql.select_compute_node ())
        ~f:(fun id _state _capabilities _created_at _updated_at -> id)
        compute_node_id
      >>= function
      | Ok _ -> Abbs_fc.return_ok ()
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : COMPUTE_NODE : LOCK : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query_by_work_manifest ~request_id ~work_manifest_id db =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        (Sql.select_compute_node_by_work_manifest ())
        ~f:(fun id state capabilities created_at updated_at ->
          { Tjc.Compute_node.id; state; capabilities; created_at; updated_at })
        work_manifest_id
      >>= function
      | Ok [] -> Abbs_fc.return_ok None
      | Ok (compute_node :: _) -> Abbs_fc.return_ok (Some compute_node)
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m ->
              m "%s : COMPUTE_NODE : QUERY_BY_WORK_MANIFEST : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let query_work ~request_id ~compute_node_id db =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        Sql.select_compute_node_work
        ~f:(fun created_at state work work_manifest ->
          { Tjc.Compute_node_work.compute_node_id; created_at; state; work; work_manifest })
        compute_node_id
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : COMPUTE_NODE : QUERY_WORK : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let update_state ~request_id ~compute_node_id db state =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.execute db Sql.update_compute_node_state compute_node_id state
      >>= function
      | Ok () -> Abbs_fc.return_ok ()
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m ->
              m "%s : COMPUTE_NODE : UPDATE_STATE : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let update_capabilities ~request_id ~compute_node_id db capabilities =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.execute
        db
        Sql.update_compute_node_capabilities
        compute_node_id
        capabilities
      >>= function
      | Ok () -> Abbs_fc.return_ok ()
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m ->
              m "%s : COMPUTE_NODE : UPDATE_CAPABILITIES : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let write_work ~request_id ~compute_node_id ~work_manifest db work =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.execute
        db
        Sql.upsert_compute_node_work
        compute_node_id
        work_manifest
        work
      >>= function
      | Ok () -> Abbs_fc.return_ok ()
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : COMPUTE_NODE : WRITE_WORK : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let move_work ~request_id ~compute_node_id ~work_manifest db =
      let open Abb.Future.Infix_monad in
      Pgsql_io.Prepared_stmt.execute db Sql.move_compute_node_work compute_node_id work_manifest
      >>= function
      | Ok () -> Abbs_fc.return_ok ()
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : COMPUTE_NODE : MOVE_WORK : %a" request_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error

    let add_work ~request_id ~compute_node_id ~work_manifest db =
      write_work ~request_id ~compute_node_id ~work_manifest db None

    let set_work ~request_id ~compute_node_id ~work_manifest db work =
      write_work ~request_id ~compute_node_id ~work_manifest db (Some work)
  end
end

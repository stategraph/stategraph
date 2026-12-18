module Api = Terrat_vcs_api_gitlab
module Publisher_tools = Terrat_vcs_gitlab_comment_publishers.Publisher_tools
module Scope = Terrat_scope.Scope

let src = Logs.Src.create "vcs_gitlab_comment"

module Logs = (val Logs.src_log src : Logs.LOG)

module Sql = struct
  let select_comment_id_sql = Mql_sql.read [%blob "sql/select_comment_id.sql"]

  let select_comment_id =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* comment_id *)
      Ret.bigint
      /^ select_comment_id_sql
      /% Var.uuid "work_manifest"
      /% Var.text "dir"
      /% Var.text "workspace")

  let select_comment_elements_sql = Mql_sql.read [%blob "sql/select_comment_elements.sql"]

  let select_comment_elements =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* work_manifest_id *)
      Ret.uuid
      //
      (* comment.dir *)
      Ret.text
      //
      (* comment.workspace *)
      Ret.text
      //
      (* work_manifest.run_type *)
      Ret.text
      //
      (* steps.ignore_errors *)
      Ret.boolean
      //
      (* steps.payload *)
      Ret.u
        Ret.json
        CCFun.(Terrat_api_components_workflow_step_output.Payload.of_yojson %> CCOption.of_result)
      //
      (* steps.scope *)
      Ret.u
        Ret.json
        CCFun.(Terrat_api_components_workflow_step_output_scope.of_yojson %> CCOption.of_result)
      //
      (* steps.success *)
      Ret.boolean
      //
      (* steps.step *)
      Ret.text
      /^ select_comment_elements_sql
      /% Var.bigint "comment_id"
      /% Var.uuid "work_manifest")

  let upsert_gitlab_work_manifest_comment_sql =
    Mql_sql.read [%blob "sql/upsert_gitlab_work_manifest_comment.sql"]

  let upsert_gitlab_work_manifest_comment =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* comment_id *)
      Ret.bigint
      /^ upsert_gitlab_work_manifest_comment_sql
      /% Var.bigint "comment_id"
      /% Var.uuid "work_manifest"
      /% Var.text "dir"
      /% Var.text "workspace")
end

module S = struct
  type t = {
    account_status : Terrat_vcs_provider2.Account_status.t;
    tier_runs : Terrat_tier.Check.runs_per_month option;
    client : Api.Client.t;
    config : Api.Config.t;
    db : Pgsql_io.t;
    (* gates : Terrat_gate.t list; *)
    is_layered_run : bool;
    hooks : (Scope.t * Terrat_api_components_workflow_step_output.t list) list;
    pull_request : unit Api.Pull_request.t;
    request_id : string;
    brand : Terrat_brand.t;
    num_remaining_layers : int;
    result : Terrat_api_components_work_manifest_tf_operation_result2.t;
    repo_config : Terrat_base_repo_config_v1.derived Terrat_base_repo_config_v1.t;
    stale : Terrat_vcs_provider2.Work_manifest_stale.t option;
    broadcasts : Terrat_broadcast.t list;
    fail_if_set : string list;
    synthesized_config : Terrat_change_match3.Config.t;
    work_manifest : (Api.Account.t, unit) Terrat_work_manifest3.Existing.t;
  }

  type el = {
    compact : bool;
    dirspace : Terrat_dirspace.t;
    steps : Terrat_api_components_workflow_step_output.t list;
    strategy : Terrat_vcs_comment.Strategy.t;
    work_manifest_id : Uuidm.t;
  }
  [@@deriving show]

  type comment_id = Api.Comment.Id.t [@@deriving ord, show]

  (* One rendered comment body with the elements it reports.  The length is the length the VCS
     measures: the body as a JSON string. *)
  type rendered = {
    els : el list;
    body : string;
    length : int;
  }

  module Cmp = struct
    type t = bool * bool * Terrat_dirspace.t [@@deriving ord]
  end

  let create_el t ~work_manifest_id dirspace steps =
    let module St = Terrat_vcs_comment.Strategy in
    let module Cm3 = Terrat_change_match3 in
    let module N = Terrat_base_repo_config_v1.Notifications in
    let from_base_repo_policy_strategy st =
      match st with
      | N.Policy.Strategy.Append -> St.Append
      | N.Policy.Strategy.Minimize -> St.Minimize
      | N.Policy.Strategy.Delete -> St.Delete
    in
    let notification = Terrat_base_repo_config_v1.notifications t.repo_config in
    let policies = notification.N.policies in
    match Cm3.of_dirspace t.synthesized_config dirspace with
    | Some config ->
        let strategy =
          match
            CCList.find_opt
              (fun p -> Cm3.match_tag_query ~tag_query:p.N.Policy.tag_query config)
              policies
          with
          | Some { N.Policy.comment_strategy; _ } -> from_base_repo_policy_strategy comment_strategy
          | None -> Terrat_vcs_comment.Strategy.Minimize
        in
        let compact = false in
        Some { work_manifest_id; dirspace; steps; strategy; compact }
    | _ -> None

  let query_comment_id t el =
    let open Abb.Future.Infix_monad in
    let work_manifest_id = t.work_manifest.Terrat_work_manifest3.id in
    let { Terrat_dirspace.dir; workspace } = el.dirspace in
    Pgsql_io.Prepared_stmt.fetch
      t.db
      Sql.select_comment_id
      ~f:CCFun.id
      work_manifest_id
      dir
      workspace
    >>= function
    | Ok r ->
        Abb.Future.return
          (Ok
             (CCOption.of_list r
             |> CCOption.flat_map CCFun.(Int64.to_string %> Api.Comment.Id.of_string)))
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : ERROR : %a" t.request_id Pgsql_io.pp_err err);
        Abb.Future.return (Error `Error)

  let query_els_for_comment_id t comment_id =
    let open Abb.Future.Infix_monad in
    let module D = Terrat_api_components_workflow_step_output_scope_dirspace in
    let module Step = Terrat_api_components_workflow_step_output in
    let module Scope = Terrat_api_components_workflow_step_output_scope in
    let cid = Api.Comment.Id.to_string comment_id |> Int64.of_string in
    let current_work_manifest = t.work_manifest.Terrat_work_manifest3.id in
    let module By_scope = Terrat_data.Group_by (struct
      type t = Uuidm.t * string * Step.t
      type key = Uuidm.t * string * Terrat_dirspace.t [@@deriving ord]

      let key (work_manifest_id, run_type, step) =
        match step.Step.scope with
        | Scope.Workflow_step_output_scope_dirspace { D.dir; workspace; _ } ->
            let dirspace = { Terrat_dirspace.dir; workspace } in
            (work_manifest_id, run_type, dirspace)
        | _ -> assert false

      let compare = compare_key
    end) in
    Pgsql_io.Prepared_stmt.fetch
      t.db
      Sql.select_comment_elements
      ~f:(fun wmid _ _ run_type ignore_errors payload scope success step ->
        (wmid, run_type, { Step.ignore_errors; payload; scope; step; success }))
      cid
      current_work_manifest
    >>= function
    | Ok elements ->
        let groups = By_scope.group elements in
        let split =
          CCList.map
            (fun ((wid, run_type, d), v) -> (wid, run_type, d, CCList.map (fun (_, _, s) -> s) v))
            groups
        in
        let els =
          CCList.filter_map
            (fun (work_manifest_id, _, dirspace, steps) ->
              create_el t ~work_manifest_id dirspace steps)
            split
        in
        Abb.Future.return (Ok els)
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : ERROR : %a" t.request_id Pgsql_io.pp_err err);
        Abb.Future.return (Error `Error)

  let upsert_comment_id t els comment_id =
    let open Abb.Future.Infix_monad in
    let cid = Api.Comment.Id.to_string comment_id |> Int64.of_string in
    Abbs_fc.List_result.map
      ~f:(fun el ->
        let { Terrat_dirspace.dir; workspace } = el.dirspace in
        Pgsql_io.Prepared_stmt.fetch
          t.db
          Sql.upsert_gitlab_work_manifest_comment
          ~f:(fun _ -> ())
          cid
          el.work_manifest_id
          dir
          workspace)
      els
    >>= function
    | Ok _ -> Abb.Future.return (Ok ())
    | Error (#Pgsql_io.err as err) ->
        Logs.err (fun m -> m "%s : ERROR : %a" t.request_id Pgsql_io.pp_err err);
        Abb.Future.return (Error `Error)

  let delete_comment t comment_id =
    let request_id = t.request_id in
    Terrat_vcs_api.collapse_call_err (fun () ->
        Api.delete_pull_request_comment ~request_id t.client t.pull_request comment_id)

  let minimize_comment t comment_id =
    let request_id = t.request_id in
    Terrat_vcs_api.collapse_call_err (fun () ->
        Api.minimize_pull_request_comment ~request_id t.client t.pull_request comment_id)

  let pull_request_ref t =
    Some (Api.Pull_request.repo t.pull_request, Api.Pull_request.id t.pull_request)

  (* FIXME(gitlab-dirspace-run-urls): not implemented yet, so the comment carries no per-dirspace
     deep links. Neither thing that used to block it still does: [Ui.run_url] returns [Some] for
     GitLab as of this change, and [el] carries [work_manifest_id]. GitHub does it in
     [Terrat_vcs_github_comment.dirspace_run_urls]. *)
  let dirspace_run_urls _t _els = []

  let summary_enabled t =
    let module N = Terrat_base_repo_config_v1.Notifications in
    N.Summary.enabled (Terrat_base_repo_config_v1.notifications t.repo_config).N.summary

  let dirspace_apply_commands t =
    let module N = Terrat_base_repo_config_v1.Notifications in
    (Terrat_base_repo_config_v1.notifications t.repo_config).N.plan.N.Plan.dirspace_apply_commands

  (* The body of one comment view.  [compacted_dirspaces] names the dirspaces whose step output the
     comment drops, and [by_scope] is the content it renders. *)
  let render_body t els ~view ~compacted_dirspaces ~by_scope =
    let module R2 = Terrat_api_components.Work_manifest_tf_operation_result2 in
    (* TODO: Stop using the result, move gates to to t *)
    let gates = t.result.R2.gates in
    Publisher_tools.create_run_output
      ?stale:t.stale
      ~broadcasts:t.broadcasts
      ~brand:t.brand
      ~view
      ~compacted_dirspaces
      ~summary:(summary_enabled t)
      ~dirspace_apply_commands:(dirspace_apply_commands t)
      ~pull_request_ref:(pull_request_ref t)
      ~dirspace_run_urls:(dirspace_run_urls t els)
      ~fail_if_set:t.fail_if_set
      t.request_id
      t.account_status
      t.tier_runs
      t.config
      t.is_layered_run
      t.num_remaining_layers
      by_scope
      gates
      t.work_manifest

  (* Only the elements that are themselves oversized lose their step output. Previously any single
     oversized element forced the compact view on the whole comment, so a large plan diff on one
     dirspace erased the error text on every other one (#1540). *)
  let compacted_dirspaces els =
    CCList.filter_map (fun { compact; dirspace; _ } -> if compact then Some dirspace else None) els

  let scope_of t els = t.hooks @ CCList.map (fun el -> (Scope.Dirspace el.dirspace, el.steps)) els

  let render t els =
    let compact = CCList.exists (fun { compact; _ } -> compact) els in
    let body =
      render_body
        t
        els
        ~view:(if compact then `Compact else `Full)
        ~compacted_dirspaces:(compacted_dirspaces els)
        ~by_scope:(scope_of t els)
    in
    Logs.info (fun m ->
        m "%s : RENDERED_LENGTH %i : COMPACTED %b" t.request_id (CCString.length body) compact);
    { els; body; length = CCString.length (Yojson.Safe.to_string (`String body)) }

  (* A body the VCS never answered for, or refused for a rate limit, is not a body that is too big,
     so rendering a smaller one buys nothing but another call timeout or another refusal. *)
  let post_comment t rendered =
    let open Abb.Future.Infix_monad in
    let request_id = t.request_id in
    let post body = Api.comment_on_pull_request ~request_id t.client t.pull_request body in
    (* A body that the VCS refused for its size is replaced by a smaller one.  The first smaller
       view compacts every dirspace, and the second one drops the step output as well. *)
    let post_compact ~by_scope =
      let body =
        render_body
          t
          rendered.els
          ~view:`Compact
          ~compacted_dirspaces:(CCList.map (fun { dirspace; _ } -> dirspace) rendered.els)
          ~by_scope
      in
      Logs.info (fun m ->
          m "%s : RENDERED_LENGTH %i : COMPACTED true" request_id (CCString.length body));
      post body
    in
    post rendered.body
    >>= function
    | Ok comment_id -> Abbs_fc.return_ok comment_id
    | Error (`Vcs_api_rate_limit_err _ | `Vcs_api_timeout_err _) -> Abbs_fc.return_err `Error
    | Error `Error -> (
        post_compact ~by_scope:(scope_of t rendered.els)
        >>= function
        | Ok comment_id -> Abbs_fc.return_ok comment_id
        | Error (`Vcs_api_rate_limit_err _ | `Vcs_api_timeout_err _) -> Abbs_fc.return_err `Error
        | Error `Error -> Terrat_vcs_api.collapse_call_err (fun () -> post_compact ~by_scope:[]))

  let mark t name f =
    Abbs_time_it.run
      (fun time ->
        Logs.info (fun m ->
            m
              "%s : %s : wm=%a : time=%f"
              t.request_id
              name
              Uuidm.pp
              t.work_manifest.Terrat_work_manifest3.id
              time))
      f

  let rendered_length rendered = rendered.length
  let dirspace el = el.dirspace
  let strategy el = el.strategy
  let compact el = { el with compact = true }

  let compare_el el1 el2 =
    let module P = Terrat_vcs_gitlab_comment_publishers in
    P.dirspace_compare (el1.dirspace, el1.steps) (el2.dirspace, el2.steps)

  (* Gitlab Limits it to either 1MB or 10^6 characters
     https://docs.gitlab.com/administration/instance_limits/#size-of-comments-and-descriptions-of-issues-merge-requests-and-epics
     I set it to a smaller value *)
  let max_comment_length = 1000000 / 2
end

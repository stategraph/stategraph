let src = Logs.Src.create "vcs_service_gitlab_ee"

module Logs = (val Logs.src_log src : Logs.LOG)

module Provider : module type of Terrat_vcs_service_gitlab_provider = struct
  let name = Terrat_vcs_service_gitlab_provider.name
  let enforce_installation_access = Terrat_vcs_service_gitlab_provider.enforce_installation_access

  module Api = Terrat_vcs_api_gitlab
  module Unlock_id = Terrat_vcs_service_gitlab_provider.Unlock_id
  module Db = Terrat_vcs_service_gitlab_provider.Db
  module Apply_requirements = Terrat_vcs_service_gitlab_provider.Apply_requirements
  module Tier = Terrat_vcs_service_gitlab_provider.Tier
  module Tier_capped = Terrat_vcs_service_gitlab_provider.Tier_capped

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

  let match_user ~request_id client repo user =
    let module M = Terrat_base_repo_config_v1.Access_control.Match in
    function
    | M.User value -> Abbs_fc.return_ok (CCString.equal value user)
    | M.Team value -> (
        let open Abb.Future.Infix_monad in
        Api.is_member_of_team ~request_id ~team:value ~user:(Api.User.make user) repo client
        >>= function
        | Ok res -> Abbs_fc.return_ok res
        | Error _ -> Abbs_fc.return_err `Error)
    | M.Role value -> (
        let open Abb.Future.Infix_monad in
        match CCList.find_idx CCFun.(fst %> CCString.equal value) repo_permission_levels with
        | Some (idx, _) -> (
            Api.get_repo_role ~request_id repo (Api.User.make user) client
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

  module Gate = struct
    module Sql = struct
      let gate = CCFun.(Terrat_gate.of_yojson %> CCResult.to_opt)
      let insert_gate_approval_sql = Mql_sql.read [%blob "sql/insert_gate_approval.sql"]

      let insert_gate_approval =
        Pgsql_io.Typed_sql.(
          sql
          /^ insert_gate_approval_sql
          /% Var.text "approver"
          /% Var.text "token"
          /% Var.bigint "repository"
          /% Var.bigint "pull_number"
          /% Var.text "sha")

      let select_gate_approvals_sql = Mql_sql.read [%blob "sql/select_gate_approvals.sql"]

      let select_gate_approvals =
        Pgsql_io.Typed_sql.(
          sql
          //
          (* token *)
          Ret.text
          //
          (* approver *)
          Ret.text
          /^ select_gate_approvals_sql
          /% Var.bigint "repository"
          /% Var.bigint "pull_number")

      let select_gates_sql = Mql_sql.read [%blob "sql/select_gates.sql"]

      let select_gates =
        Pgsql_io.Typed_sql.(
          sql
          //
          (* name *)
          Ret.(option text)
          //
          (* token *)
          Ret.(option text)
          //
          (* gate *)
          Ret.u Ret.json gate
          //
          (* dir *)
          Ret.text
          //
          (* workspace *)
          Ret.text
          /^ select_gates_sql
          /% Var.bigint "repository"
          /% Var.bigint "pull_number"
          /% Var.(str_array (text "dirs"))
          /% Var.(str_array (text "workspaces")))
    end

    let add_approval ~request_id ~token ~approver pull_request db =
      let open Abb.Future.Infix_monad in
      let repo_id = CCInt64.of_int @@ Api.Repo.id @@ Terrat_pull_request.repo pull_request in
      let pull_number = CCInt64.of_int @@ Terrat_pull_request.id pull_request in
      let sha = Api.Ref.to_string @@ Terrat_pull_request.branch_ref pull_request in
      Pgsql_io.Prepared_stmt.execute
        db
        Sql.insert_gate_approval
        approver
        token
        repo_id
        pull_number
        sha
      >>= function
      | Ok () -> Abb.Future.return (Ok ())
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
          Abb.Future.return (Error `Error)

    let eval ~request_id client dirspaces pull_request db =
      let module Match_set = CCSet.Make (Terrat_base_repo_config_v1.Access_control.Match) in
      let module Match_map = CCMap.Make (Terrat_base_repo_config_v1.Access_control.Match) in
      let run =
        let open Abbs_fc.Infix_result_monad in
        let repo = Terrat_pull_request.repo pull_request in
        let repo_id = CCInt64.of_int @@ Api.Repo.id @@ Terrat_pull_request.repo pull_request in
        let pull_number = CCInt64.of_int @@ Terrat_pull_request.id pull_request in
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_gate_approvals
          ~f:(fun token approver -> (token, approver))
          repo_id
          pull_number
        >>= fun approvers ->
        CCList.iter
          (fun (token, approver) ->
            Logs.info (fun m ->
                m "%s : CHECK_GATE : token=%s : approver=%s" request_id token approver))
          approvers;
        let approvers_map =
          CCList.fold_left
            (fun acc (token, approver) -> Sln_map.String.add_to_list token approver acc)
            Sln_map.String.empty
            approvers
        in
        Api.fetch_pull_request_reviews
          ~request_id
          (Api.Pull_request.repo pull_request)
          (Api.Pull_request.id pull_request)
          client
        >>= fun reviews ->
        let approved_reviewers =
          Sln_set.String.of_list
          @@ CCList.filter_map
               (let module R = Terrat_pull_request_review in
                function
                | { R.status = R.Status.Approved; user; _ } -> user
                | _ -> None)
               reviews
        in
        (* This is all users that have approved this pull request either by the
           VCS UI or explicit gate keeper *)
        let all_approvers =
          Sln_set.String.to_list
            (Sln_set.String.union
               approved_reviewers
               (Sln_set.String.of_list @@ CCList.map snd approvers))
        in
        Pgsql_io.Prepared_stmt.fetch
          db
          Sql.select_gates
          ~f:(fun name token gate dir workspace ->
            (token, name, gate, { Terrat_dirspace.dir; workspace }))
          repo_id
          pull_number
          (CCList.map (fun { Terrat_dirspace.dir; _ } -> dir) dirspaces)
          (CCList.map (fun { Terrat_dirspace.workspace; _ } -> workspace) dirspaces)
        >>= fun gates ->
        let gates_map =
          Terrat_data.Dirspace_map.to_list
          @@ CCList.fold_left
               (fun acc (token, name, gate, dirspace) ->
                 Terrat_data.Dirspace_map.add_to_list dirspace (token, name, gate) acc)
               Terrat_data.Dirspace_map.empty
               gates
        in
        let all_queries =
          Match_set.to_list
          @@ Match_set.of_list
          @@ CCList.flat_map
               (fun (_, gates) ->
                 CCList.flat_map
                   (fun (_, _, { Terrat_gate.all_of; any_of; any_of_count = _ }) -> all_of @ any_of)
                   gates)
               gates_map
        in
        (* Given all of the queries and all approvers, match an approver against
           the query.  This way we can go from query -> list of users who match
           it. *)
        Abbs_fc.List_result.map
          ~f:(fun q ->
            Abbs_fc.List_result.map
              ~f:(fun approver ->
                match_user ~request_id client repo approver q
                >>| function
                | true -> Some approver
                | false -> None)
              all_approvers
            >>| fun res ->
            let res = CCList.filter_map CCFun.id res in
            (q, res))
          all_queries
        >>| fun query_results ->
        let query_to_users = Match_map.of_list query_results in
        CCList.flat_map
          (fun (dirspace, gates) ->
            CCList.filter_map
              (fun (token, name, { Terrat_gate.all_of; any_of; any_of_count }) ->
                let { Terrat_dirspace.dir; workspace } = dirspace in
                Logs.info (fun m ->
                    m
                      "%s : GATE : dir=%s : workspace=%s : token=%s : name=%s : all_of=%s"
                      request_id
                      dir
                      workspace
                      (CCOption.get_or ~default:"" token)
                      (CCOption.get_or ~default:"" name)
                      (CCString.concat " " @@ CCList.map Terrat_gate.Match.to_string all_of));
                Logs.info (fun m ->
                    m
                      "%s : GATE : dir=%s : workspace=%s : token=%s : name=%s : any_of=%s"
                      request_id
                      dir
                      workspace
                      (CCOption.get_or ~default:"" token)
                      (CCOption.get_or ~default:"" name)
                      (CCString.concat " " @@ CCList.map Terrat_gate.Match.to_string any_of));
                Logs.info (fun m ->
                    m
                      "%s : GATE : dir=%s : workspace=%s : token=%s : name=%s : any_of_count=%d"
                      request_id
                      dir
                      workspace
                      (CCOption.get_or ~default:"" token)
                      (CCOption.get_or ~default:"" name)
                      any_of_count);
                (* Given a gate, we want to know if it has been approved
                         by everyone that must be.  If [token] is [Some string]
                         then that means we need to match it to the specific
                         token approvers, if it is not then it means we need to
                         match it against the VCS approvers. *)
                let gate_approvers =
                  match token with
                  | Some token ->
                      Sln_set.String.of_list
                      @@ CCOption.get_or ~default:[]
                      @@ Sln_map.String.find_opt token approvers_map
                  | None -> approved_reviewers
                in
                (* A map of query to users who have approved that token.
                         An empty list for the query means that it has not been
                         approved by anyone. *)
                let all_of =
                  CCList.map
                    (fun m ->
                      ( m,
                        CCList.filter CCFun.(flip Sln_set.String.mem gate_approvers)
                        @@ CCOption.get_or ~default:[]
                        @@ Match_map.find_opt m query_to_users ))
                    all_of
                in
                (* Set of users that have approved the token for the any_of matches. *)
                let any_of_set =
                  Sln_set.String.of_list
                  @@ CCList.filter CCFun.(flip Sln_set.String.mem gate_approvers)
                  @@ CCList.flat_map
                       CCFun.(flip Match_map.find_opt query_to_users %> CCOption.get_or ~default:[])
                       any_of
                in
                let passed =
                  CCList.for_all CCFun.(snd %> CCList.is_empty %> not) all_of
                  && any_of_count <= Sln_set.String.cardinal any_of_set
                in
                let all_of =
                  CCList.filter_map
                    (function
                      | q, [] -> Some q
                      | _q, _ -> None)
                    all_of
                in
                let result =
                  {
                    Terrat_gate.all_of;
                    any_of;
                    any_of_count = CCInt.max 0 (any_of_count - Sln_set.String.cardinal any_of_set);
                  }
                in
                Logs.info (fun m ->
                    m
                      "%s : GATE : RESULT : dir=%s : workspace=%s : token=%s : name=%s : all_of=%s"
                      request_id
                      dir
                      workspace
                      (CCOption.get_or ~default:"" token)
                      (CCOption.get_or ~default:"" name)
                      (CCString.concat " " @@ CCList.map Terrat_gate.Match.to_string all_of));
                Logs.info (fun m ->
                    m
                      "%s : GATE : RESULT : dir=%s : workspace=%s : token=%s : name=%s : any_of=%s"
                      request_id
                      dir
                      workspace
                      (CCOption.get_or ~default:"" token)
                      (CCOption.get_or ~default:"" name)
                      (CCString.concat " " @@ CCList.map Terrat_gate.Match.to_string any_of));
                Logs.info (fun m ->
                    m
                      "%s : GATE : RESULT : dir=%s : workspace=%s : token=%s : name=%s : \
                       any_of_count=%d"
                      request_id
                      dir
                      workspace
                      (CCOption.get_or ~default:"" token)
                      (CCOption.get_or ~default:"" name)
                      any_of_count);
                Logs.info (fun m ->
                    m
                      "%s : GATE : RESULT : dir=%s : workspace=%s : token=%s : name=%s : passed=%s"
                      request_id
                      dir
                      workspace
                      (CCOption.get_or ~default:"" token)
                      (CCOption.get_or ~default:"" name)
                      (Bool.to_string passed));
                if passed then None
                else
                  Some
                    {
                      Terrat_vcs_provider2.Gate_eval.dirspace =
                        (if
                           Terrat_dirspace.equal
                             dirspace
                             { Terrat_dirspace.dir = ""; workspace = "" }
                         then None
                         else Some dirspace);
                      token;
                      name;
                      result;
                    })
              gates)
          gates_map
      in
      let open Abb.Future.Infix_monad in
      run
      >>= function
      | Ok res -> Abb.Future.return (Ok res)
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
          Abb.Future.return (Error `Error)
      | Error (`Vcs_api_timeout_err operation) ->
          Logs.err (fun m -> m "%s : VCS_API_TIMEOUT : %s" request_id operation);
          Abb.Future.return (Error `Error)
      | Error (`Vcs_api_rate_limit_err operation) ->
          Logs.err (fun m -> m "%s : VCS_API_RATE_LIMIT : %s" request_id operation);
          Abb.Future.return (Error `Error)
      | Error `Error ->
          Logs.err (fun m -> m "%s" request_id);
          Abb.Future.return (Error `Error)
  end

  module Work_manifest = Terrat_vcs_service_gitlab_provider.Work_manifest

  module Repo_config = struct
    module Rc = Terrat_vcs_service_gitlab_repo_config

    let maybe_fetch_centralized_repo_config_file request_id client centralized_repo basename =
      match centralized_repo with
      | Some (remote_repo, branch) ->
          Rc.fetch_config ~request_id client (Api.Remote_repo.to_repo remote_repo) branch basename
      | None -> Abbs_fc.return_ok None

    let maybe_fetch_centralized_repo_default_branch_sha request_id client centralized_repo =
      match centralized_repo with
      | Some remote_repo -> (
          let open Abbs_fc.Infix_result_monad in
          Api.fetch_branch_sha
            ~request_id
            client
            (Api.Remote_repo.to_repo remote_repo)
            (Api.Remote_repo.default_branch remote_repo)
          >>| function
          | Some branch_sha -> Some (remote_repo, branch_sha)
          | None -> None)
      | None -> Abbs_fc.return_ok None

    module Brand =
      Terrat_vcs_provider2.Brand.Make
        (Api)
        (struct
          let provider = "gitlab_ee"
        end)

    let centralized ~request_id client repo =
      let open Abbs_fc.Infix_result_monad in
      Api.fetch_centralized_repo ~request_id client (Api.Repo.owner repo)
      >>= fun centralized_repo ->
      maybe_fetch_centralized_repo_default_branch_sha request_id client centralized_repo
      >>= function
      | None -> Abbs_fc.return_ok (None, None)
      | Some (remote_repo, branch) ->
          let centralized_repo = Api.Remote_repo.to_repo remote_repo in
          Rc.fetch_config_path
            ~request_id
            client
            centralized_repo
            branch
            ("config/" ^ Api.Repo.name repo ^ "/config")
          >>| fun forced_config ->
          let brand = Terrat_brand.of_repo_name (Api.Repo.name centralized_repo) in
          ((if CCOption.is_some forced_config then brand else None), brand)

    let fetch_brand ~request_id client repo =
      Brand.fetch
        ~request_id
        ~fetch_branch_sha:(Api.fetch_branch_sha ~request_id)
        ~config_brand:(Rc.fetch_config_brand ~request_id)
        ~centralized:(centralized ~request_id)
        client
        repo

    let fetch_with_provenance ?system_defaults ?built_config request_id client repo ref_ =
      let open Abbs_fc.Infix_result_monad in
      Abbs_fc.Infix_result_app.(
        (fun remote_repo centralized_repo -> (remote_repo, centralized_repo))
        <$> Api.fetch_remote_repo ~request_id client repo
        <*> Api.fetch_centralized_repo ~request_id client (Api.Repo.owner repo))
      >>= fun (remote_repo, centralized_repo) ->
      Abbs_fc.Infix_result_app.(
        (fun default_branch_sha centralized_repo -> (default_branch_sha, centralized_repo))
        <$> Api.fetch_branch_sha
              ~request_id
              client
              (Api.Remote_repo.to_repo remote_repo)
              (Api.Remote_repo.default_branch remote_repo)
        <*> maybe_fetch_centralized_repo_default_branch_sha request_id client centralized_repo)
      >>= fun (default_branch_sha, centralized_repo) ->
      let default_branch_ref =
        CCOption.get_or ~default:(Api.Remote_repo.default_branch remote_repo) default_branch_sha
      in
      Abbs_fc.Infix_result_app.(
        (fun global_default
             global_overrides
             repo_defaults
             repo_overrides
             repo_forced_config
             default_repo_config
             repo_config
           ->
          ( global_default,
            global_overrides,
            repo_defaults,
            repo_overrides,
            repo_forced_config,
            default_repo_config,
            repo_config ))
        <$> maybe_fetch_centralized_repo_config_file
              request_id
              client
              centralized_repo
              "config/defaults"
        <*> maybe_fetch_centralized_repo_config_file
              request_id
              client
              centralized_repo
              "config/overrides"
        <*> maybe_fetch_centralized_repo_config_file
              request_id
              client
              centralized_repo
              ("config/" ^ Api.Repo.name repo ^ "/defaults")
        <*> maybe_fetch_centralized_repo_config_file
              request_id
              client
              centralized_repo
              ("config/" ^ Api.Repo.name repo ^ "/overrides")
        <*> maybe_fetch_centralized_repo_config_file
              request_id
              client
              centralized_repo
              ("config/" ^ Api.Repo.name repo ^ "/config")
        <*> Rc.fetch ~request_id client repo default_branch_ref
        <*> Rc.fetch ~request_id client repo ref_)
      >>= fun ( global_defaults,
                global_overrides,
                repo_defaults,
                repo_overrides,
                repo_forced_config,
                default_repo_config,
                repo_config )
            ->
      let wrap_err fname =
        Abbs_fc.Result.map_err ~f:(function
          | `Repo_config_schema_err err -> `Repo_config_schema_err (fname, err)
          | #Terrat_base_repo_config_v1.of_version_1_err as err -> err)
      in
      let validate_configs =
        Abbs_fc.List_result.iter ~f:(function
          | Some (fname, json) ->
              wrap_err fname (Abb.Future.return (Terrat_base_repo_config_v1.of_version_1_json json))
              >>| fun _ -> ()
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
        CCOption.map
          (fun config ->
            ( "system_defaults",
              Terrat_repo_config.Version_1.to_yojson
                (Terrat_base_repo_config_v1.to_version_1 config) ))
          system_defaults
      in
      let built_config = CCOption.map (fun config -> ("config_builder", config)) built_config in
      match
        (repo_defaults, repo_overrides, repo_forced_config, default_repo_config, repo_config)
      with
      | repo_defaults, repo_overrides, None, default_repo_config, repo_config ->
          let provenance =
            collect_provenance
              [
                system_defaults;
                global_defaults;
                global_overrides;
                repo_defaults;
                repo_overrides;
                default_repo_config;
                built_config;
                repo_config;
              ]
          in
          validate_configs
            [
              system_defaults;
              global_defaults;
              global_overrides;
              repo_defaults;
              repo_overrides;
              default_repo_config;
              built_config;
              repo_config;
            ]
          >>= fun () ->
          Abb.Future.return (merge ~base:system_defaults global_defaults)
          >>= fun global_defaults ->
          Abb.Future.return (merge ~base:global_defaults repo_defaults)
          >>= fun repo_defaults ->
          Abb.Future.return (merge ~base:repo_defaults default_repo_config)
          >>= fun default_repo_config ->
          Abb.Future.return (merge ~base:default_repo_config global_overrides)
          >>= fun default_repo_config ->
          Abb.Future.return (merge ~base:default_repo_config repo_overrides)
          >>= fun default_repo_config ->
          Abb.Future.return (merge ~base:repo_defaults built_config)
          >>= fun built_config ->
          Abb.Future.return (merge ~base:built_config repo_config)
          >>= fun repo_config ->
          Abb.Future.return (merge ~base:repo_config global_overrides)
          >>= fun repo_config ->
          Abb.Future.return (merge ~base:repo_config repo_overrides)
          >>= fun repo_config ->
          Abbs_fc.Infix_result_app.(
            (fun default_repo_config repo_config -> (default_repo_config, repo_config))
            <$> wrap_err
                  "default"
                  (Abb.Future.return
                     (Terrat_base_repo_config_v1.of_version_1_json (get_json default_repo_config)))
            <*> wrap_err
                  "repo"
                  (Abb.Future.return
                     (Terrat_base_repo_config_v1.of_version_1_json (get_json repo_config))))
          >>| fun (default_repo_config, repo_config) ->
          ( provenance,
            Terrat_base_repo_config_v1.merge_with_default_branch_config
              ~default:default_repo_config
              repo_config )
      | _, _, (Some (_, _) as forced_repo_config), _, _ ->
          let provenance =
            collect_provenance
              [ system_defaults; global_defaults; built_config; forced_repo_config ]
          in
          validate_configs [ system_defaults; global_defaults; built_config; forced_repo_config ]
          >>= fun () ->
          Abb.Future.return (merge ~base:system_defaults global_defaults)
          >>= fun global_defaults ->
          Abb.Future.return (merge ~base:global_defaults built_config)
          >>= fun repo_config ->
          Abb.Future.return (merge ~base:repo_config forced_repo_config)
          >>= fun repo_config ->
          wrap_err
            "repo"
            (Abb.Future.return
               (Terrat_base_repo_config_v1.of_version_1_json (get_json repo_config)))
          >>| fun repo_config -> (provenance, repo_config)
  end

  module Access_control = struct
    let query ~request_id client repo user = match_user ~request_id client repo user

    let is_ci_changed ~request_id client repo diff =
      let run =
        let open Abbs_fc.Infix_result_monad in
        Api.find_workflow_file ~request_id repo client
        >>| function
        | Some path ->
            let diff_paths =
              CCList.flat_map
                (function
                  | Terrat_change.Diff.(
                      Add { filename } | Change { filename } | Remove { filename }) -> [ filename ]
                  | Terrat_change.Diff.Move { filename; previous_filename } ->
                      [ filename; previous_filename ])
                diff
            in
            CCList.mem ~eq:CCString.equal path diff_paths
        | None -> false
      in
      let open Abb.Future.Infix_monad in
      run
      >>= function
      | Ok _ as ret -> Abb.Future.return ret
      | Error _ -> Abbs_fc.return_err `Error
  end

  module Comment = Terrat_vcs_service_gitlab_provider.Comment
  module Commit_check = Terrat_vcs_service_gitlab_provider.Commit_check
  module Ui = Terrat_vcs_service_gitlab_provider.Ui
  module Job_context = Terrat_vcs_service_gitlab_provider.Job_context
  module Stacks = Terrat_vcs_service_gitlab_provider.Stacks
end

module Routes = struct
  type config = Provider.Api.Config.t

  module Ep_access_token =
    Terrat_vcs_access_token.Make
      (Provider)
      (struct
        let vcs = "gitlab"
      end)

  let routes config storage = Ep_access_token.routes config storage
end

module Edition = struct
  let stategraph_parallel_applies = true
end

module Make (Stategraph : Terrat_stategraph.S) =
  Terrat_vcs_service_gitlab.Make (Provider) (Routes) (Edition) (Stategraph)

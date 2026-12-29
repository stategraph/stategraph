let src = Logs.Src.create "vcs_service_gitlab"

module Logs = (val Logs.src_log src : Logs.LOG)

module type ROUTES = sig
  type config

  val routes :
    config ->
    Terrat_storage.t ->
    (Brtl_rtng.Method.t * Brtl_rtng.Handler.t Brtl_rtng.Route.Route.t) list
end

module Make
    (Shared :
      Terrat_vcs_provider2_gitlab.Shared
        with type Api.Config.t = Terrat_vcs_service_gitlab_provider.Api.Config.t)
    (Routes : ROUTES with type config = Shared.Api.Config.t)
    (Edition : Terrat_vcs_provider2.Edition)
    (Stategraph : Terrat_stategraph.S) =
struct
  module Provider = struct
    include Shared
    module Stategraph = Stategraph

    let stategraph_parallel_applies =
      Edition.stategraph_parallel_applies && Stategraph.parallel_applies
  end

  module Evaluator2 = Terrat_vcs_event_evaluator2.Make (Provider)
  module Ep_events = Terrat_vcs_service_gitlab_ep_events.Make (Provider)

  module Ep_inst = Terrat_vcs_service_gitlab_ep_installations.Make (struct
    module Account_id = Provider.Api.Account.Id

    let enforce_installation_access = Provider.enforce_installation_access
  end)

  module Ep_repo_delete =
    Terrat_vcs_service_gitlab_ep_repo_delete.Make
      (Provider)
      (struct
        let enforce_installation_access = Provider.enforce_installation_access
      end)

  module Work_manifest = Terrat_vcs_service_gitlab_ep_work_manifest.Make (Provider)

  type t = {
    config : Provider.Api.Config.t;
    drift : unit Abb.Future.t;
    flow_state_cleanup : unit Abb.Future.t;
    plan_cleanup : unit Abb.Future.t;
    repo_config_cleanup : unit Abb.Future.t;
    stale_work_manifest_cleanup : unit Abb.Future.t;
    repo_tree_retention : unit Abb.Future.t;
    installation_retention : unit Abb.Future.t;
    storage : Terrat_storage.t;
    exec : Terrat_vcs_event_evaluator2.Exec.t;
  }
  [@@warning "-69"]

  module Kv_store =
    Terrat_vcs_kv_store.Make
      (Provider)
      (struct
        module Installation_id = Provider.Api.Account.Id

        let namespace_prefix = Provider.name
        let route_root () = Brtl_rtng.Route.(rel / "api" / "v1" / "gitlab")
        let enforce_installation_access = Provider.enforce_installation_access
      end)

  module Routes = struct
    module Rt = struct
      let api () = Brtl_rtng.Route.(rel / "api")
      let api_v1 () = Brtl_rtng.Route.(api () / "v1")
      let gitlab_v1 () = Brtl_rtng.Route.(api_v1 () / "gitlab")
      let gitlab_whoami () = Brtl_rtng.Route.(gitlab_v1 () / "whoami")
      let gitlab_events () = Brtl_rtng.Route.(gitlab_v1 () / "events")

      (* Pipeline api base *)
      let gitlab_pipeline () = Brtl_rtng.Route.(api () / "gitlab")
      let gitlab_pipeline_v1 () = Brtl_rtng.Route.(gitlab_pipeline () / "v1")

      (* Work manifests *)
      let work_manifest_root base = Brtl_rtng.Route.(base () / "work-manifests")
      let work_manifest base = Brtl_rtng.Route.(work_manifest_root base /% Path.ud Uuidm.of_string)

      let work_manifest_initiate base =
        Brtl_rtng.Route.(
          work_manifest base
          / "initiate"
          /* Body.decode ~json:Terrat_api_work_manifest.Initiate.Request_body.of_yojson ())

      (* The action asks its compute node for work.  The compute node id and the
         work manifest id are the same value until the phase that gives a node
         its own id, so this route and [work_manifest_initiate] behave the same
         way.  [work_manifest_initiate] stays for released actions and for
         legacy runs. *)
      let compute_node_root base = Brtl_rtng.Route.(base () / "compute-node")
      let compute_node base = Brtl_rtng.Route.(compute_node_root base /% Path.ud Uuidm.of_string)

      let compute_node_initiate base =
        Brtl_rtng.Route.(
          compute_node base
          / "initiate"
          /* Body.decode ~json:Terrat_api_compute_node.Initiate.Request_body.of_yojson ())

      let work_manifest_plan base =
        Brtl_rtng.Route.(
          work_manifest base
          / "plans"
          /* Body.decode ~json:Terrat_api_work_manifest.Plan_create.Request_body.of_yojson ())

      let work_manifest_workspaces base = Brtl_rtng.Route.(work_manifest base / "workspaces")

      let work_manifest_results base =
        Brtl_rtng.Route.(
          work_manifest base
          /* Body.decode ~json:Terrat_api_work_manifest.Results.Request_body.of_yojson ())

      (* This is the other group of URLs, which are [/api/gitlab/v1] *)
      let gitlab_work_manifest_plan () = work_manifest_plan gitlab_pipeline_v1
      let gitlab_work_manifest_workspaces () = work_manifest_workspaces gitlab_pipeline_v1
      let gitlab_work_manifest_initiate () = work_manifest_initiate gitlab_pipeline_v1
      let gitlab_compute_node_initiate () = compute_node_initiate gitlab_pipeline_v1
      let gitlab_work_manifest_results () = work_manifest_results gitlab_pipeline_v1

      let gitlab_get_work_manifest_plan () =
        Brtl_rtng.Route.(
          work_manifest gitlab_pipeline_v1
          / "plans"
          /? Query.string "path"
          /? Query.string "workspace")

      let gitlab_login () = Brtl_rtng.Route.(gitlab_v1 () / "login")

      let gitlab_callback () =
        Brtl_rtng.Route.(
          gitlab_v1 () / "callback" /? Query.string "code" /? Query.(option (string "state")))

      let gitlab_groups () = Brtl_rtng.Route.(gitlab_v1 () / "groups")
      let gitlab_installations () = Brtl_rtng.Route.(gitlab_v1 () / "installations")

      let gitlab_installations_webhook () =
        Brtl_rtng.Route.(gitlab_installations () /% Path.int / "webhook")

      let gitlab_installation_uninstall () =
        Brtl_rtng.Route.(gitlab_installations () /% Path.int / "uninstall")

      let gitlab_installation_restore () =
        Brtl_rtng.Route.(gitlab_installations () /% Path.int / "restore")

      (* Installations *)
      let gitlab_installations_repos () =
        Brtl_rtng.Route.(
          gitlab_installations ()
          /% Path.int
          / "repos"
          /? Query.(option (ud_array "page" Brtl_ep_paginate.Param.(of_param Typ.string)))
          /? Query.(option_default 20 (int "limit")))

      let gitlab_installations_repo_delete () =
        Brtl_rtng.Route.(gitlab_installations () /% Path.int / "repos" /% Path.string)

      let gitlab_installation_dirspaces () =
        Brtl_rtng.Route.(
          gitlab_installations ()
          /% Path.int
          / "dirspaces"
          /? Query.(option (string "q"))
          /? Query.(option (string "tz"))
          /? Query.(
               option
                 (ud_array
                    "page"
                    Brtl_ep_paginate.Param.(
                      of_param Typ.(tuple4 (string, string, string, ud' Uuidm.of_string)))))
          /? Query.(option_default 20 (Query.int "limit")))

      let gitlab_installation_tokens () =
        Brtl_rtng.Route.(
          gitlab_installations ()
          /% Path.int
          / "access-token"
          /* Body.decode
               ~json:Terrat_api_gitlab_installations.Create_access_token.Request_body.of_yojson
               ())

      let gitlab_installation_work_manifests () =
        Brtl_rtng.Route.(
          gitlab_installations ()
          /% Path.int
          / "work-manifests"
          /? Query.(option (string "q"))
          /? Query.(option (string "tz"))
          /? Query.(
               option
                 (ud_array
                    "page"
                    Brtl_ep_paginate.Param.(of_param Typ.(tuple (string, ud' Uuidm.of_string)))))
          /? Query.(option_default 20 (Query.int "limit")))

      let gitlab_installation_work_manifest_outputs () =
        Brtl_rtng.Route.(
          gitlab_installations ()
          /% Path.int
          / "work-manifests"
          /% Path.ud Uuidm.of_string
          / "outputs"
          /? Query.(option (string "q"))
          /? Query.(option (string "tz"))
          /? Query.(option (ud_array "page" Brtl_ep_paginate.Param.(of_param Typ.int)))
          /? Query.(option_default 20 (Query.int "limit"))
          /? Query.(option_default false (Query.bool "lite")))
    end

    let routes t =
      let config = t.config in
      let storage = t.storage in
      let exec = t.exec in
      Routes.routes config storage
      @ Provider.Stacks.routes config storage
      @ Kv_store.routes config storage
      @ Brtl_rtng.Route.
          [
            (* Installations *)
            (`GET, Rt.gitlab_installation_dirspaces () --> Ep_inst.List_dirspaces.get config storage);
            (`GET, Rt.gitlab_installations_repos () --> Ep_inst.List_repos.get config storage);
            ( `DELETE,
              Rt.gitlab_installations_repo_delete () --> Ep_repo_delete.delete config storage );
            ( `GET,
              Rt.gitlab_installation_work_manifests ()
              --> Ep_inst.List_work_manifests.get config storage );
            ( `GET,
              Rt.gitlab_installation_work_manifest_outputs ()
              --> Ep_inst.List_work_manifest_outputs.get config storage );
            (`PUT, Rt.gitlab_installation_tokens () --> Ep_inst.Token.put config storage);
            (* Work manifests *)
            (`POST, Rt.gitlab_work_manifest_plan () --> Work_manifest.Plans.post config storage);
            (`GET, Rt.gitlab_get_work_manifest_plan () --> Work_manifest.Plans.get config storage);
            ( `PUT,
              Rt.gitlab_work_manifest_results () --> Work_manifest.Results.put config storage exec
            );
            ( `POST,
              Rt.gitlab_work_manifest_initiate ()
              --> Work_manifest.Initiate.post config storage exec );
            ( `POST,
              Rt.gitlab_compute_node_initiate () --> Work_manifest.Initiate.post config storage exec
            );
            ( `GET,
              Rt.gitlab_work_manifest_workspaces () --> Work_manifest.Workspaces.get config storage
            );
            (`POST, Rt.gitlab_events () --> Ep_events.post config storage exec);
            (`GET, Rt.gitlab_installations () --> Ep_inst.List.get config storage);
            (`GET, Rt.gitlab_installations_webhook () --> Ep_inst.Webhook.get config storage);
            ( `POST,
              Rt.gitlab_installation_uninstall ()
              --> Ep_inst.Installation_state.uninstall config storage );
            ( `POST,
              Rt.gitlab_installation_restore ()
              --> Ep_inst.Installation_state.restore config storage );
            ( `GET,
              Rt.gitlab_groups () --> Terrat_vcs_service_gitlab_ep_groups.List.get config storage );
            (`GET, Rt.gitlab_login () --> Terrat_vcs_service_gitlab_ep_login.get config);
            ( `GET,
              Rt.gitlab_callback () --> Terrat_vcs_service_gitlab_ep_callback.get config storage );
            ( `GET,
              Rt.gitlab_whoami () --> Terrat_vcs_service_gitlab_ep_user.Whoami.get config storage );
          ]
  end

  module Service = struct
    type nonrec t = t

    module Sql = struct
      let select_gitlab_user2_exists_sql = Mql_sql.read [%blob "sql/select_gitlab_user2_exists.sql"]

      let select_gitlab_user2_exists =
        Pgsql_io.Typed_sql.(
          sql
          //
          (* created_at *)
          Ret.text
          /^ select_gitlab_user2_exists_sql
          /% Var.uuid "user_id")
    end

    type vcs_config = Provider.Api.Config.vcs_config

    let one_hour = Duration.to_f (Duration.of_hour 1)
    let one_day = Duration.to_f (Duration.of_day 1)

    let rec drift config storage exec =
      let open Abb.Future.Infix_monad in
      Abbs_fc.ignore (Evaluator2.run_missing_drift_schedules ~config ~storage ~exec ())
      >>= fun () -> Abb.Sys.sleep one_hour >>= fun () -> drift config storage exec

    let rec flow_state_cleanup config storage =
      let open Abb.Future.Infix_monad in
      Abbs_fc.ignore
        (Evaluator2.run_flow_state_cleanup ~request_id:(Ouuid.to_string (Ouuid.v4 ())) ~storage ())
      >>= fun () -> Abb.Sys.sleep one_hour >>= fun () -> flow_state_cleanup config storage

    let rec plan_cleanup config storage =
      let open Abb.Future.Infix_monad in
      Abbs_fc.ignore
        (Evaluator2.run_plan_cleanup ~request_id:(Ouuid.to_string (Ouuid.v4 ())) ~storage ())
      >>= fun () -> Abb.Sys.sleep one_hour >>= fun () -> plan_cleanup config storage

    let rec repo_config_cleanup config storage =
      let open Abb.Future.Infix_monad in
      Abbs_fc.ignore
        (Evaluator2.run_repo_config_cleanup ~request_id:(Ouuid.to_string (Ouuid.v4 ())) ~storage ())
      >>= fun () -> Abb.Sys.sleep one_hour >>= fun () -> repo_config_cleanup config storage

    let rec stale_work_manifest_cleanup config storage exec =
      let open Abb.Future.Infix_monad in
      Abbs_fc.ignore
        (Evaluator2.run_stale_work_manifest_cleanup
           ~request_id:(Ouuid.to_string (Ouuid.v4 ()))
           ~config
           ~storage
           ~exec
           ())
      >>= fun () ->
      Abb.Sys.sleep one_hour >>= fun () -> stale_work_manifest_cleanup config storage exec

    (* The repo-tree partition retention: one run at start, then one per day, so a restart is a
       maintenance run. *)
    let rec repo_tree_retention config storage =
      let open Abb.Future.Infix_monad in
      Abbs_fc.ignore (Terrat_repo_tree_retention.run config storage)
      >>= fun () -> Abb.Sys.sleep one_day >>= fun () -> repo_tree_retention config storage

    (* The deletion of the data of uninstalled installations: one run at start, then one per day.
       The mode of [Terrat_config.installation_retention] decides whether a run does anything. *)
    let rec installation_retention config storage =
      let open Abb.Future.Infix_monad in
      Abbs_fc.ignore
        (Terrat_installation_retention.run Terrat_installation_retention.Gitlab config storage)
      >>= fun () -> Abb.Sys.sleep one_day >>= fun () -> installation_retention config storage

    let name _ = "gitlab"

    let start config vcs_config storage exec =
      let open Abb.Future.Infix_monad in
      (* The provider config shadows the terrat config below; the retention task runs on the
         terrat one. *)
      let terrat_config = config in
      let config = Provider.Api.Config.make ~config ~vcs_config () in
      Abb.Future.Infix_app.(
        (fun drift
             flow_state_cleanup
             plan_cleanup
             repo_config_cleanup
             stale_work_manifest_cleanup
             repo_tree_retention
             installation_retention
           ->
          ( drift,
            flow_state_cleanup,
            plan_cleanup,
            repo_config_cleanup,
            stale_work_manifest_cleanup,
            repo_tree_retention,
            installation_retention ))
        (* Each loop runs under [start_loop]: the forks are never awaited, so an exception that
           settled one loop dead would go unseen and the task would never run again. *)
        <$> Abb.Future.fork
              (Terrat_vcs_service.start_loop "drift" (fun () -> drift config storage exec))
        <*> Abb.Future.fork
              (Terrat_vcs_service.start_loop "flow_state_cleanup" (fun () ->
                   flow_state_cleanup config storage))
        <*> Abb.Future.fork
              (Terrat_vcs_service.start_loop "plan_cleanup" (fun () -> plan_cleanup config storage))
        <*> Abb.Future.fork
              (Terrat_vcs_service.start_loop "repo_config_cleanup" (fun () ->
                   repo_config_cleanup config storage))
        <*> Abb.Future.fork
              (Terrat_vcs_service.start_loop "stale_work_manifest_cleanup" (fun () ->
                   stale_work_manifest_cleanup config storage exec))
        <*> Abb.Future.fork
              (Terrat_vcs_service.start_loop "repo_tree_retention" (fun () ->
                   repo_tree_retention terrat_config storage))
        <*> Abb.Future.fork
              (Terrat_vcs_service.start_loop "installation_retention" (fun () ->
                   installation_retention terrat_config storage)))
      >>= fun ( drift,
                flow_state_cleanup,
                plan_cleanup,
                repo_config_cleanup,
                stale_work_manifest_cleanup,
                repo_tree_retention,
                installation_retention )
            ->
      Abbs_fc.return_ok
        {
          config;
          drift;
          flow_state_cleanup;
          plan_cleanup;
          repo_config_cleanup;
          stale_work_manifest_cleanup;
          repo_tree_retention;
          installation_retention;
          storage;
          exec;
        }

    let stop t =
      let open Abb.Future.Infix_monad in
      Abb.Future.abort t.drift
      >>= fun () ->
      Abb.Future.abort t.flow_state_cleanup
      >>= fun () ->
      Abb.Future.abort t.plan_cleanup
      >>= fun () ->
      Abb.Future.abort t.repo_config_cleanup
      >>= fun () ->
      Abb.Future.abort t.stale_work_manifest_cleanup
      >>= fun () ->
      Abb.Future.abort t.repo_tree_retention
      >>= fun () -> Abb.Future.abort t.installation_retention >>= fun () -> Abb.Future.return ()

    let routes t = Routes.routes t

    let get_user t user_id =
      let run =
        let open Abbs_fc.Infix_result_monad in
        Pgsql_pool.with_conn t.storage ~f:(fun db ->
            Pgsql_io.Prepared_stmt.fetch db Sql.select_gitlab_user2_exists ~f:CCFun.id user_id
            >>| function
            | [] -> None
            | _ :: _ -> Some (Terrat_user.make ~id:user_id ()))
      in
      let open Abb.Future.Infix_monad in
      run
      >>= function
      | Ok _ as ret -> Abb.Future.return ret
      | Error (#Pgsql_pool.err as err) ->
          Logs.err (fun m -> m "GET_USER : user_id=%a : %a" Uuidm.pp user_id Pgsql_pool.pp_err err);
          Abbs_fc.return_err `Error
      | Error (#Pgsql_io.err as err) ->
          Logs.err (fun m -> m "GET_USER : user_id=%a : %a" Uuidm.pp user_id Pgsql_io.pp_err err);
          Abbs_fc.return_err `Error
  end
end

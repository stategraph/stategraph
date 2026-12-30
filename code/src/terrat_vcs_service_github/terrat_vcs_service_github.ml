let src = Logs.Src.create "vcs_service_github"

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
      Terrat_vcs_provider2_github.Shared
        with type Api.Config.t = Terrat_vcs_service_github_provider.Api.Config.t)
    (Routes : ROUTES with type config = Shared.Api.Config.t)
    (Edition : Terrat_vcs_provider2.Edition)
    (Stategraph : Terrat_stategraph.S) =
struct
  module Provider = struct
    include Shared
    module Stategraph = Stategraph

    (* Parallel applies need the reader: the reservation of an apply's transactions and the hold
       of their commit are what keep them safe, and only the reader makes them. *)
    let stategraph_parallel_applies =
      Edition.stategraph_parallel_applies && Stategraph.parallel_applies
  end

  module Evaluator2 = Terrat_vcs_event_evaluator2.Make (Provider)
  module Events = Terrat_vcs_service_github_ep_events3.Make (Provider)
  module Work_manifest = Terrat_vcs_service_github_ep_work_manifest.Make (Provider)

  module Ep_inst = Terrat_vcs_service_github_ep_installations.Make (struct
    module Account_id = Provider.Api.Account.Id

    let enforce_installation_access = Provider.enforce_installation_access
  end)

  module Ep_repo_delete =
    Terrat_vcs_service_github_ep_repo_delete.Make
      (Provider)
      (struct
        let enforce_installation_access = Provider.enforce_installation_access
      end)

  module Ep_user = Terrat_vcs_service_github_ep_user

  module Kv_store =
    Terrat_vcs_kv_store.Make
      (Provider)
      (struct
        module Installation_id = Provider.Api.Account.Id

        let namespace_prefix = Provider.name
        let route_root () = Brtl_rtng.Route.(rel / "api" / "v1" / "github")
        let enforce_installation_access = Provider.enforce_installation_access
      end)

  module Routes = struct
    module Rt = struct
      (* Apparently at some point Malcolm decided that it made sense to have two
         sets of URLs.  Those that look like [/api/github/v1] and those that
         look like [/api/v1/github].  The ones that look like [/api/github/v1]
         are calls that, generally, come from the action, so that is probably
         because we pass an API base URL to the action, and we want it to always
         hit GitHub, and be able to version that URL.  The other APIs are for
         the UI and non-action related.  I'm not sure if it makes sense to
         rewrite these to all be of the form [/api/github/v1]. *)
      let api () = Brtl_rtng.Route.(rel / "api")
      let api_v1 () = Brtl_rtng.Route.(api () / "v1")
      let github_client_id () = Brtl_rtng.Route.(api_v1 () / "github" / "client_id")
      let github_whoami () = Brtl_rtng.Route.(api_v1 () / "github" / "whoami")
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

      let work_manifest_access_token base = Brtl_rtng.Route.(work_manifest base / "access-token")

      (* This is the other group of URLs, which are [/api/github/v1] *)
      let github () = Brtl_rtng.Route.(api () / "github")
      let github_v1 () = Brtl_rtng.Route.(github () / "v1")
      let github_events () = Brtl_rtng.Route.(github_v1 () / "events")
      let github_work_manifest_plan () = work_manifest_plan github_v1
      let github_work_manifest_workspaces () = work_manifest_workspaces github_v1
      let github_work_manifest_initiate () = work_manifest_initiate github_v1
      let github_compute_node_initiate () = compute_node_initiate github_v1
      let github_work_manifest_results () = work_manifest_results github_v1
      let github_work_manifest_access_token () = work_manifest_access_token github_v1

      let github_get_work_manifest_plan () =
        Brtl_rtng.Route.(
          work_manifest github_v1 / "plans" /? Query.string "path" /? Query.string "workspace")

      let github_login () = Brtl_rtng.Route.(github_v1 () / "login")

      let github_callback () =
        Brtl_rtng.Route.(
          github_v1 ()
          / "callback"
          /? Query.(option (string "code"))
          /? Query.(option (ud "installation_id" (CCOption.wrap Int64.of_string)))
          /? Query.(option (string "state"))
          /? Query.(option (string "setup_action")))

      (* Legacy Installations API *)
      let legacy_installation_api_rt () = Brtl_rtng.Route.(api_v1 () / "installations")

      let legacy_installation_work_manifests_rt () =
        Brtl_rtng.Route.(
          legacy_installation_api_rt ()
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

      let legacy_installation_work_manifest_outputs_rt () =
        Brtl_rtng.Route.(
          legacy_installation_api_rt ()
          /% Path.int
          / "work-manifests"
          /% Path.ud Uuidm.of_string
          / "outputs"
          /? Query.(option (string "q"))
          /? Query.(option (string "tz"))
          /? Query.(option (ud_array "page" Brtl_ep_paginate.Param.(of_param Typ.int)))
          /? Query.(option_default 20 (Query.int "limit"))
          /? Query.(option_default false (Query.bool "lite")))

      let legacy_installation_dirspaces_rt () =
        Brtl_rtng.Route.(
          legacy_installation_api_rt ()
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

      let legacy_installation_pull_requests_manifests_rt () =
        Brtl_rtng.Route.(
          legacy_installation_api_rt ()
          /% Path.int
          / "pull-requests"
          /? Query.(option (int "pr"))
          /? Query.(option (string "repo"))
          /? Query.(
               option
                 (ud_array "page" Brtl_ep_paginate.Param.(of_param Typ.(ud' CCInt64.of_string_opt))))
          /? Query.(option_default 20 (Query.int "limit")))

      let legacy_installation_repos_rt () =
        Brtl_rtng.Route.(
          legacy_installation_api_rt ()
          /% Path.int
          / "repos"
          /? Query.(option (ud_array "page" Brtl_ep_paginate.Param.(of_param Typ.string)))
          /? Query.(option_default 20 (int "limit")))

      let legacy_installation_repos_refresh_rt () =
        Brtl_rtng.Route.(legacy_installation_api_rt () /% Path.int / "repos" / "refresh")

      (* VCS Specific installations API *)
      let installation_api_rt () = Brtl_rtng.Route.(api_v1 () / "github" / "installations")

      let installation_work_manifests_rt () =
        Brtl_rtng.Route.(
          installation_api_rt ()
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

      let installation_work_manifest_outputs_rt () =
        Brtl_rtng.Route.(
          installation_api_rt ()
          /% Path.int
          / "work-manifests"
          /% Path.ud Uuidm.of_string
          / "outputs"
          /? Query.(option (string "q"))
          /? Query.(option (string "tz"))
          /? Query.(option (ud_array "page" Brtl_ep_paginate.Param.(of_param Typ.int)))
          /? Query.(option_default 20 (Query.int "limit"))
          /? Query.(option_default false (Query.bool "lite")))

      let installation_dirspaces_rt () =
        Brtl_rtng.Route.(
          installation_api_rt ()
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

      let installation_pull_requests_manifests_rt () =
        Brtl_rtng.Route.(
          installation_api_rt ()
          /% Path.int
          / "pull-requests"
          /? Query.(option (int "pr"))
          /? Query.(option (string "repo"))
          /? Query.(
               option
                 (ud_array "page" Brtl_ep_paginate.Param.(of_param Typ.(ud' CCInt64.of_string_opt))))
          /? Query.(option_default 20 (Query.int "limit")))

      let installation_repos_rt () =
        Brtl_rtng.Route.(
          installation_api_rt ()
          /% Path.int
          / "repos"
          /? Query.(option (ud_array "page" Brtl_ep_paginate.Param.(of_param Typ.string)))
          /? Query.(option_default 20 (int "limit")))

      let installation_repos_refresh_rt () =
        Brtl_rtng.Route.(installation_api_rt () /% Path.int / "repos" / "refresh")

      let installation_repo_delete_rt () =
        Brtl_rtng.Route.(installation_api_rt () /% Path.int / "repos" /% Path.string)

      let legacy_installation_repo_delete_rt () =
        Brtl_rtng.Route.(legacy_installation_api_rt () /% Path.int / "repos" /% Path.string)

      (* User API *)
      let user_api_rt () = Brtl_rtng.Route.(api_v1 () / "user")
      let user_installations_rt () = Brtl_rtng.Route.(user_api_rt () / "github" / "installations")
    end

    let routes config storage exec =
      Routes.routes config storage
      @ Provider.Stacks.routes config storage
      @ Kv_store.routes config storage
      @ Brtl_rtng.Route.
          [
            (* Work manifests *)
            (`POST, Rt.github_work_manifest_plan () --> Work_manifest.Plans.post config storage);
            (`GET, Rt.github_get_work_manifest_plan () --> Work_manifest.Plans.get config storage);
            ( `PUT,
              Rt.github_work_manifest_results () --> Work_manifest.Results.put config storage exec
            );
            ( `POST,
              Rt.github_work_manifest_initiate ()
              --> Work_manifest.Initiate.post config storage exec );
            ( `POST,
              Rt.github_compute_node_initiate () --> Work_manifest.Initiate.post config storage exec
            );
            ( `POST,
              Rt.github_work_manifest_access_token ()
              --> Work_manifest.Access_token.post config storage );
            ( `GET,
              Rt.github_work_manifest_workspaces () --> Work_manifest.Workspaces.get config storage
            );
            (* Github *)
            (`POST, Rt.github_events () --> Events.post config storage exec);
            (`GET, Rt.github_login () --> Terrat_vcs_service_github_ep_login.get config);
            ( `GET,
              Rt.github_callback () --> Terrat_vcs_service_github_ep_callback.get config storage );
            ( `GET,
              Rt.github_client_id () --> Terrat_vcs_service_github_ep_client_id.get config storage
            );
            ( `GET,
              Rt.github_whoami () --> Terrat_vcs_service_github_ep_user.Whoami.get config storage );
            (* Installations *)
            (`GET, Rt.installation_dirspaces_rt () --> Ep_inst.Dirspaces.get config storage);
            ( `GET,
              Rt.installation_work_manifests_rt () --> Ep_inst.Work_manifests.get config storage );
            ( `GET,
              Rt.installation_work_manifest_outputs_rt ()
              --> Ep_inst.Work_manifests.Outputs.get config storage );
            ( `GET,
              Rt.installation_pull_requests_manifests_rt ()
              --> Ep_inst.Pull_requests.get config storage );
            (`GET, Rt.installation_repos_rt () --> Ep_inst.Repos.get config storage);
            ( `POST,
              Rt.installation_repos_refresh_rt () --> Ep_inst.Repos.Refresh.post config storage );
            (`DELETE, Rt.installation_repo_delete_rt () --> Ep_repo_delete.delete config storage);
            (`GET, Rt.user_installations_rt () --> Ep_user.Installations.get config storage);
            (* Legacy Installations *)
            (`GET, Rt.legacy_installation_dirspaces_rt () --> Ep_inst.Dirspaces.get config storage);
            ( `GET,
              Rt.legacy_installation_work_manifests_rt ()
              --> Ep_inst.Work_manifests.get config storage );
            ( `GET,
              Rt.legacy_installation_work_manifest_outputs_rt ()
              --> Ep_inst.Work_manifests.Outputs.get config storage );
            ( `GET,
              Rt.legacy_installation_pull_requests_manifests_rt ()
              --> Ep_inst.Pull_requests.get config storage );
            (`GET, Rt.legacy_installation_repos_rt () --> Ep_inst.Repos.get config storage);
            ( `POST,
              Rt.legacy_installation_repos_refresh_rt ()
              --> Ep_inst.Repos.Refresh.post config storage );
            ( `DELETE,
              Rt.legacy_installation_repo_delete_rt () --> Ep_repo_delete.delete config storage );
          ]
  end

  module Service = struct
    module Sql = struct
      let select_github_user2_exists_sql = Mql_sql.read [%blob "sql/select_github_user2_exists.sql"]

      let select_github_user2_exists =
        Pgsql_io.Typed_sql.(
          sql
          //
          (* created_at *)
          Ret.text
          /^ select_github_user2_exists_sql
          /% Var.uuid "user_id")
    end

    type vcs_config = Provider.Api.Config.vcs_config

    let one_hour = Duration.to_f (Duration.of_hour 1)
    let one_day = Duration.to_f (Duration.of_day 1)

    type t = {
      config : Provider.Api.Config.t;
      storage : Terrat_storage.t;
      drift : unit Abb.Future.t;
      flow_state_cleanup : unit Abb.Future.t;
      plan_cleanup : unit Abb.Future.t;
      repo_config_cleanup : unit Abb.Future.t;
      stale_work_manifest_cleanup : unit Abb.Future.t;
      repo_tree_retention : unit Abb.Future.t;
      installation_retention : unit Abb.Future.t;
      exec : Terrat_vcs_event_evaluator2.Exec.t;
    }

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

    (* What GitHub answers for an installation whose deletion is due. *)
    let github_installation vcs_config installation_id =
      let open Abb.Future.Infix_monad in
      Terrat_github.app_installation_exists vcs_config (Int64.to_int installation_id)
      >>| function
      | Ok true -> Terrat_installation_retention.Installed
      | Ok false -> Terrat_installation_retention.Gone
      | Error err ->
          Terrat_installation_retention.Unknown (Terrat_github.show_app_installation_exists_err err)

    (* The deletion of the data of uninstalled installations: one run at start, then one per day.
       The mode of [Terrat_config.installation_retention] decides whether a run does anything. *)
    let rec installation_retention config vcs_config storage =
      let open Abb.Future.Infix_monad in
      Abbs_fc.ignore
        (Terrat_installation_retention.run
           (Terrat_installation_retention.Github (github_installation vcs_config))
           config
           storage)
      >>= fun () ->
      Abb.Sys.sleep one_day >>= fun () -> installation_retention config vcs_config storage

    let name _ = "github"

    let start config vcs_config storage exec =
      let open Abb.Future.Infix_monad in
      (* The provider config shadows the terrat config below; the retention task runs on the
         terrat one. *)
      let terrat_config = config in
      (* One cache for the life of the service. Only the clients that are minted with an IO from
         this cache share it. *)
      let api_cache =
        Terrat_vcs_api_github.Api_cache.create
          ~capacity_mb:(Terrat_config.Github.api_cache_capacity_mb vcs_config)
          ~capacity_404_kb:(Terrat_config.Github.api_cache_404_capacity_kb vcs_config)
          ~ttl_404_seconds:(Terrat_config.Github.api_cache_404_ttl_seconds vcs_config)
      in
      let config = Provider.Api.Config.make ~api_cache ~config ~vcs_config () in
      (* Each loop runs under [start_loop]: the forks are never awaited, so an exception that
         settled one loop dead would go unseen and the task would never run again. *)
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
                   installation_retention terrat_config vcs_config storage)))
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
          storage;
          drift;
          flow_state_cleanup;
          plan_cleanup;
          repo_config_cleanup;
          stale_work_manifest_cleanup;
          repo_tree_retention;
          installation_retention;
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

    let routes t = Routes.routes t.config t.storage t.exec

    let get_user t user_id =
      let run =
        let open Abbs_fc.Infix_result_monad in
        Pgsql_pool.with_conn t.storage ~f:(fun db ->
            Pgsql_io.Prepared_stmt.fetch db Sql.select_github_user2_exists ~f:CCFun.id user_id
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

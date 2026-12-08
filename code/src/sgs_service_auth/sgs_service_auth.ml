module Rt = struct
  (* OAuth2 flow - /oauth2/{provider}/* paths *)
  let oauth2_start () = Brtl_rtng.Route.(rel / "oauth2" /% Path.string / "start")
  let oauth2_callback () = Brtl_rtng.Route.(rel / "oauth2" /% Path.string / "callback")
end

module Make (Cloud : Sgs_cloud.S) = struct
  module Ep_oauth2_callback = Sgs_service_auth_ep_oauth2_callback.Make (Cloud)

  type t = {
    config : Sgs_config.t;
    storage : Sgs_storage.t;
    (* The OAuth2 provider, when OAuth is configured. *)
    oauth2 : Sgs_service_oauth2.Provider.t option;
  }

  type 'a Sgs_service.ty += Ty : t Sgs_service.ty

  let ty = Ty

  let matches (type a) (q : a Sgs_service.ty) : (t, a) Sgs_service.eq option =
    match q with
    | Ty -> Some Sgs_service.Refl
    | _ -> None

  let name = "auth"

  type opt = Sgs_svc_mngr.t

  let start mgr =
    let open Abbs_fc.Infix_result_monad in
    Abbs_fc.Result.all4
      (Sgs_svc_mngr.load ~name:Sgs_service_config.name Sgs_service_config.Ty mgr)
      (Sgs_svc_mngr.load ~name:Sgs_service_storage.name Sgs_service_storage.Ty mgr)
      (Sgs_svc_mngr.load ~name:Sgs_service_scheduler.name Sgs_service_scheduler.Ty mgr)
      (Sgs_svc_mngr.load ~name:Sgs_service_oauth2.name Sgs_service_oauth2.Ty mgr)
    >>= fun (config, storage, scheduler, oauth2) ->
    Sgs_service_scheduler.register_scheduled_kind
      scheduler
      ~kind:(Sgs_service_scheduler.Id.of_string Sgs_service_auth_login_session_gc.kind)
      Sgs_service_scheduler.Schedule.Hourly
      Sgs_service_auth_login_session_gc.run
    |> Abb.Future.map (fun () ->
        Ok { config; storage; oauth2 = Sgs_service_oauth2.provider oauth2 })

  let oauth2_routes config storage oauth2 =
    match oauth2 with
    | None -> []
    | Some oauth2 ->
        Brtl_rtng.Route.
          [
            (`GET, Rt.oauth2_start () --> Sgs_service_auth_ep_oauth2_start.run oauth2);
            (`GET, Rt.oauth2_callback () --> Ep_oauth2_callback.run config storage oauth2);
          ]

  (* The generated route matches any provider, so keep the configured-provider-only behavior here. *)
  let login_routes config oauth2 =
    match Sgs_config.oauth2 config with
    | None -> []
    | Some oauth_config ->
        let configured_provider = oauth_config.Sgs_config.oauth2_provider_name in
        let not_found () =
          Brtl_ep.run ~content_type:"text/html" ~f:(fun ctx ->
              Abb.Future.return
                (Brtl_ctx.set_response (Brtl_rspnc.create ~status:`Not_found "") ctx))
        in
        let handler requested_provider rd screen_hint =
          if CCString.equal requested_provider configured_provider then
            Sgs_service_auth_ep_login.run config oauth2 configured_provider rd screen_hint
          else not_found ()
        in
        Brtl_rtng.Route.[ (`GET, Sgs_api_login.Initiate.route () --> handler) ]

  let routes { config; storage; oauth2 } =
    Brtl_rtng.Route.
      [
        (`GET, Sgs_api_user.Whoami.route () --> Sgs_service_auth_ep_whoami.run config storage);
        ( `GET,
          Sgs_api_auth.Set_cookie.route () --> Sgs_service_auth_ep_set_cookie.run config storage );
        (* Login endpoints *)
        (`GET, Sgs_api_login.Options.route () --> Sgs_service_auth_ep_login.options config);
        ( `POST,
          Sgs_api_login.Password.route () --> Sgs_service_auth_ep_login_password.run config storage
        );
        (`GET, Sgs_api_auth.Logout.route () --> Sgs_service_auth_ep_login.logout config);
      ]
    @ login_routes config oauth2
    @ oauth2_routes config storage oauth2

  let wrap _ = CCFun.id
  let stop _ = Abb.Future.return ()
end

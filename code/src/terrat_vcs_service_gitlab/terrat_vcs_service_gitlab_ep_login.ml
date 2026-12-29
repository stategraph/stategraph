let authorize_uri ~state config =
  let module Config = Terrat_vcs_service_gitlab_provider.Api.Config in
  let gitlab = Config.vcs_config config in
  Uri.add_query_params'
    (Uri.of_string (Uri.to_string (Terrat_config.Gitlab.web_base_url gitlab) ^ "/oauth/authorize"))
    [
      ("client_id", Terrat_config.Gitlab.app_id gitlab);
      ("redirect_uri", Terrat_config.api_base (Config.config config) ^ "/v1/gitlab/callback");
      ("response_type", "code");
      ("scope", "api");
      ("state", state);
    ]

let get config =
  Brtl_ep.run ~content_type:"text/plain" ~f:(fun ctx ->
      Abb.Future.return
        (Terrat_oauth_state.start ~authorize_uri:(fun ~state -> authorize_uri ~state config) ctx))

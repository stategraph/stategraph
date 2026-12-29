(* The request has no [redirect_uri]: GitHub then returns to the first callback URL of the App. *)
let authorize_uri ~state config =
  let github = Terrat_vcs_service_github_provider.Api.Config.vcs_config config in
  Uri.add_query_params'
    (Uri.of_string
       (Uri.to_string (Terrat_config.Github.web_base_url github) ^ "/login/oauth/authorize"))
    [ ("client_id", Terrat_config.Github.app_client_id github); ("state", state) ]

let get config =
  Brtl_ep.run ~content_type:"text/plain" ~f:(fun ctx ->
      Abb.Future.return
        (Terrat_oauth_state.start ~authorize_uri:(fun ~state -> authorize_uri ~state config) ctx))

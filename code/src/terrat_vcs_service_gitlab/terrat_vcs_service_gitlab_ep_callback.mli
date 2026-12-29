(** GET /api/v1/gitlab/callback

    Where GitLab returns the user after an OAuth login. [code] signs the user in when [state] is of
    a sign-in that this browser started. Any other [state], or none, starts one more sign-in. When
    its [state] does not match either, the answer is an error page. *)
val get :
  Terrat_vcs_service_gitlab_provider.Api.Config.t ->
  Terrat_storage.t ->
  string ->
  string option ->
  Brtl_rtng.Handler.t

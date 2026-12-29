(** The authorization page of GitLab for a sign-in with [state]. *)
val authorize_uri : state:string -> Terrat_vcs_service_gitlab_provider.Api.Config.t -> Uri.t

(** GET /api/v1/gitlab/login

    Starts a sign-in with GitLab. *)
val get : Terrat_vcs_service_gitlab_provider.Api.Config.t -> Brtl_rtng.Handler.t

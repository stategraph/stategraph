(** The authorization page of GitHub for a sign-in with [state]. *)
val authorize_uri : state:string -> Terrat_vcs_service_github_provider.Api.Config.t -> Uri.t

(** GET /api/github/v1/login

    Starts a sign-in with GitHub. *)
val get : Terrat_vcs_service_github_provider.Api.Config.t -> Brtl_rtng.Handler.t

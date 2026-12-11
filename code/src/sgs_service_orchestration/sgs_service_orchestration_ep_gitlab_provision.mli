(** POST [/api/v1/tenants/{tenant_id}/vcs-installations/gitlab]. Provision a GitLab group
    installation in the orchestration tables and link it to the tenant. Admin only. The access token
    must belong to a GitLab user with the Maintainer or Owner role in the group, or nothing is
    inserted. A group whose installation is linked to no tenant is linked to this one with a new
    webhook secret. Returns the once-only webhook secret. *)
val run :
  Sgs_config.t ->
  Sgs_storage.t ->
  Sgs_tenant.minted Sgs_tenant.t ->
  Sgs_api_tenants.Provision_gitlab_installation.Request_body.t ->
  Brtl_rtng.Handler.t

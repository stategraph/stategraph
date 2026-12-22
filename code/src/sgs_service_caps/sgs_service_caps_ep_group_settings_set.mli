(** [PUT /api/v1/tenants/{tenant_id}/caps/group-settings] — set the groups lifetime and grace of the
    tenant (each [null] for the installation default) and answer the resulting settings, as
    {!Sgs_service_caps_ep_group_settings_get} does. Requires admin of the tenant (an
    installation-wide admin qualifies). [400] when the lifetime is outside
    {!Sgs_config.groups_ttl_minutes_bounds} or the grace outside
    {!Sgs_config.groups_grace_hours_bounds}; [404] when the tenant is unknown or closed; [409] when
    the request changes a setting that the configuration sets
    (STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES, STATEGRAPH_OAUTH_GROUPS_TENANTS_GRACE_HOURS),
    whose configured value it must carry. A user's group grants take the new settings at the next
    read of their groups. *)
val run :
  Sgs_config.t ->
  Sgs_storage.t ->
  Sgs_tenant.minted Sgs_tenant.t ->
  Sgs_api_components_caps_group_settings_request.t ->
  Brtl_rtng.Handler.t

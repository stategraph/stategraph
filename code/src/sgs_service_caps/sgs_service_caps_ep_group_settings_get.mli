(** [GET /api/v1/tenants/{tenant_id}/caps/group-settings] — read the settings of the tenant's
    capability group rules: the groups lifetime and the groups grace of the tenant (each [null] for
    the installation default), whether the configuration sets each
    (STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES, STATEGRAPH_OAUTH_GROUPS_TENANTS_GRACE_HOURS), and
    the defaults. Requires admin of the tenant (an installation-wide admin qualifies). [200] with
    the settings; [404] when the tenant is unknown or closed. *)
val run : Sgs_config.t -> Sgs_storage.t -> Sgs_tenant.minted Sgs_tenant.t -> Brtl_rtng.Handler.t

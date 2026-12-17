(** GET [/api/v1/tenants/{tenant_id}/members]. Page a tenant's active members, oldest membership
    first, with each member's [admin] and [users-manage] coverage over this tenant.

    Requires administering the tenant or holding [users-manage] scoped to it, plus membership.

    [search] keeps the members whose name or email contains it, as a case-insensitive, literal
    substring. [cursor] is the [next_cursor] of the previous page, and [limit] the page size. *)
val run :
  Sgs_config.t ->
  Sgs_storage.t ->
  Sgs_tenant.minted Sgs_tenant.t ->
  search:string option ->
  cursor:string option ->
  limit:int ->
  Brtl_rtng.Handler.t

module Tests : sig
  (** [page tenant ~search ~cursor ~limit db] is the page that [run] answers: [run] without the
      session, the membership check and the HTTP. *)
  val page :
    'a Sgs_tenant.t ->
    search:string option ->
    cursor:string option ->
    limit:int ->
    Pgsql_io.t ->
    (Sgs_api_components_tenant_members_response.t, [> Sgs_tenant.err ]) result Abb.Future.t
end

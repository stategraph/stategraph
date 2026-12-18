(** GET [/api/v1/tenants/{tenant_id}/members]. Page a tenant's active members, oldest membership
    first, with each member's [admin] and [users-manage] coverage over this tenant.

    Requires administering the tenant or holding [users-manage] scoped to it, plus membership.

    [search] keeps the members whose name or email contains it, as a case-insensitive, literal
    substring. [cursor] is the [next_cursor] of the previous page, and [limit] the page size. A
    cursor that does not fit the query answers [400] [APPLY_PAGE_ERR]. *)
val run :
  search:string option ->
  cursor:string option ->
  limit:int ->
  Sgs_config.t ->
  Sgs_storage.t ->
  Sgs_tenant.minted Sgs_tenant.t ->
  Brtl_rtng.Handler.t

module Tests : sig
  (** [page ~caps ~search ~cursor ~limit config storage user tenant] is the page that [run] answers
      [user], a member of [tenant] whose session holds [caps]: [run] without the session, the
      membership check and the HTTP. *)
  val page :
    caps:Sg_caps.t ->
    search:string option ->
    cursor:string option ->
    limit:int ->
    Sgs_config.t ->
    Sgs_storage.t ->
    Sgs_user.stored Sgs_user.t ->
    'a Sgs_tenant.t ->
    ( Sgs_api_components_tenant_members_response.t,
      [> Sgs_mql_paged.query_err
      | `Row_decode_err of Yojson.Safe.t
      | `Pagination_err of Sgs_mql_paged.pagination_decision
      ] )
    result
    Abb.Future.t
end

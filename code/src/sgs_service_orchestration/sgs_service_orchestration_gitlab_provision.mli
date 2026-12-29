(** GitLab group provisioning.

    Inserts a GitLab installation into the orchestration tables of the one database (RFD 3223),
    reads back the trigger-generated core_id, and links it to the tenant, all in one transaction. A
    group whose installation exists but is linked to no tenant is claimed instead: it is linked to
    the tenant, stores the new access token, gets a new webhook secret, and an uninstalled one goes
    back to pending. Both take the proof that the access token administers the group. The webhook
    secret is generated terrateam-side and returned exactly once; it is never persisted in or
    readable from stategraph state. *)

(** Abstract, so the plaintext webhook secret it carries cannot be printed through it. It leaves
    only via {!to_api}, whose generated response type is the one place the secret becomes printable;
    that value must never be logged, to preserve "returned exactly once". *)
type t

type provision_err =
  [ Pgsql_io.err
  | `Already_provisioned_err  (** the group's installation is linked to this tenant *)
  | `Linked_elsewhere_err  (** the group's installation is linked to another tenant *)
  | `Uninstalled_err
    (** the group's installation is uninstalled and linked to this tenant: restore brings it back *)
  | `Tenant_not_found_err  (** the tenant vanished between the capability check and the link *)
  | `Installation_in_use_err  (** a module of the module registry names the installation *)
  | `Provisioned_row_missing_err
    (** the read-back after the insert or the claim's update returned no row, so the remote side is
        not the schema this module assumes (the map trigger did not fire, say); the transaction is
        rolled back *)
  ]

val provision :
  tenant_id:Uuidm.t ->
  name:string ->
  proof:Sgs_service_orchestration_gitlab_group_access.proof ->
  Pgsql_io.t ->
  (t, [> provision_err ]) result Abb.Future.t

(** [claimed t] is [true] when [t] is an existing installation that {!provision} linked to the
    tenant, [false] when it inserted a new one. *)
val claimed : t -> bool

val to_api : t -> Sgs_api_components.Gitlab_provision_response.t

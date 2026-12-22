(** The group grants of a user between their sign-ins.

    A sign-in reads the user's groups at the identity provider, and the group rules grant
    capabilities from them. When the provider gives a credential to read them again without the user
    ({!Oauth2_htp.renewal_credential}), the sign-in stores it sealed, and the groups are read again
    after one groups lifetime ([users.groups_renew_at]): the shortest lifetime among the tenants
    whose rules grant the user something ({!Sgs_tenant.group_durations}). The first request after
    that time reads the groups again and recomputes the user's capabilities before it is served, so
    a change of groups at the provider reaches the user's sessions and API tokens before the user
    signs in again. While the provider does not answer, the group grants hold for one groups grace
    more ([users.groups_valid_until]), the shortest among the same tenants; then the user keeps
    their baseline until a read or a sign-in succeeds.

    Without such a credential, the group grants do not lapse, but they reach the user's browser
    sessions only, not their API tokens: see {!Sgs_user.api_token_capabilities}. *)

(** Whether the groups of a sign-in can be read again without the user. *)
type renewal =
  [ `Renewable
  | `Not_renewable
  ]

(** At a sign-in of the user [user_id], store sealed the credential that reads their groups again
    ([`Renewable]), or delete the one of an earlier sign-in when the provider gave none
    ([`Not_renewable]). [config_hash] is the hash of the OAuth configuration of the sign-in. A
    stored credential starts without a failed read to wait for. *)
val store_credential :
  config_hash:string ->
  user_id:Uuidm.t ->
  Oauth2_htp.t ->
  Oauth2_htp_session.t ->
  Pgsql_io.t ->
  (renewal, [> Pgsql_io.err ]) result Abb.Future.t

(** [durations ~ttls ~graces ~groups rules db] is how long the group grants of a read of [groups]
    hold: the shortest groups lifetime and the shortest groups grace among the open tenants whose
    rules of [rules] match [groups] and grant something ({!Sgs_tenant.group_durations}), the
    defaults of [ttls] and [graces] when no rule grants anything. *)
val durations :
  ttls:Sgs_config.Tenant_durations.t ->
  graces:Sgs_config.Tenant_durations.t ->
  groups:string list ->
  Sgs_caps_rules.rule list ->
  Pgsql_io.t ->
  (Sgs_tenant.group_durations, [> Pgsql_io.err ]) result Abb.Future.t

(** The deadlines of the group grants of a read of the groups that started at [start] (Unix time):
    the groups are read again one lifetime later, and the grants lapse one grace after that. *)
val deadlines : start:float -> Sgs_tenant.group_durations -> Sgs_user.groups_deadlines

(** Read again the groups of the user [user_id], whose provider id is [external_id], with their
    [sealed] credential, and answer the replacement credential sealed. A credential that does not
    open (the cookie secret changed) is [Refused]. *)
type renew =
  user_id:Uuidm.t ->
  external_id:string ->
  sealed:Oauth2_htp.Secret.sealed Oauth2_htp.Secret.t ->
  (Oauth2_htp.Secret.sealed Oauth2_htp.Renewed.t, Oauth2_htp.err) result Abb.Future.t

module Renewer : sig
  type t = {
    auth_origin : string;  (** The [users.auth_origin] of the users it reads the groups of. *)
    config_hash : string;  (** Only the credentials of this OAuth configuration are used. *)
    groups_ttl : Sgs_config.Tenant_durations.t;  (** The groups lifetimes the configuration sets. *)
    groups_grace : Sgs_config.Tenant_durations.t;  (** The groups graces the configuration sets. *)
    renew : renew;
  }

  (** The renewer of the OAuth provider of the installation. *)
  val of_oauth2 : Sgs_config.t -> Sgs_config.oauth2_config -> Sgs_service_oauth2.Provider.t -> t
end

(** What a read of the groups did. [`Renewed]: the capabilities were recomputed from the groups, are
    read again one lifetime after the read started, and lapse one grace after that; a replacement
    credential was stored. [`Refused]: the provider no longer vouches for the user, who keeps their
    baseline without a deadline; the credential was deleted. [`Failed (err, valid_until)]: nothing
    changed but the credential, which waits before the next read; the group grants hold until
    [valid_until], the end of their grace. [`Skipped]: a sign-in changed the user during the read,
    and stands. [`Stale]: the credential belongs to another OAuth configuration, and was deleted;
    the group grants lapse without their grace. [`Not_due]: nothing to read. [`Busy]: another read
    of the user's groups is in progress. *)
type outcome =
  [ `Renewed
  | `Refused
  | `Failed of Oauth2_htp.err * string
  | `Skipped
  | `Stale
  | `Not_due
  | `Busy
  ]
[@@deriving show]

type attempt_err =
  [ Pgsql_pool.err
  | Pgsql_io.err
  | Sgs_user.enrich_err
  ]
[@@deriving show]

(** One read of the groups of [user_id] with [renewer], when they are due, in one transaction that
    holds the user's renewal lock: one read at a time per user, across servers. The provider call
    has no timeout of its own, so a rotated refresh token is always stored. *)
val attempt :
  renewer:Renewer.t -> Sgs_storage.t -> Uuidm.t -> (outcome, attempt_err) result Abb.Future.t

(** The re-check of a request whose user is due ({!Sgs_user.groups_renewal_due}): start an
    {!attempt} that runs to its end whatever the request does, and wait for its outcome, at most
    [wait] (10 seconds). When another request holds the read, wait instead until the user's groups
    are no longer pending (read, refused, or failed and waiting), polling, within the same [wait].
    Never fails: an attempt's failure is logged. *)
val renew_on_use :
  ?wait:Duration.t -> renewer:Renewer.t -> Sgs_storage.t -> Uuidm.t -> unit Abb.Future.t

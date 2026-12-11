(** Proving that a GitLab access token administers a GitLab group.

    Provisioning a group installation lets a tenant receive the group's webhooks and run its
    pipelines, so the access token submitted with it must belong to a GitLab user with Maintainer
    (40) or Owner (50) access to that group, directly or inherited from a parent group. GitLab
    answers both questions: who the token belongs to, and that user's access level in the group. All
    matching is on GitLab's numeric ids. *)

type err =
  [ `Gitlab_token_rejected_err  (** GitLab answered 401 or 403 to the token. *)
  | `Gitlab_not_group_member_err
    (** GitLab does not report the token's user as a member of the group, or the group does not
        exist. *)
  | `Gitlab_access_level_err of int
    (** The token's user has this access level in the group, below Maintainer. *)
  | `Gitlab_call_err of Openapic_abb.call_err
    (** GitLab could not be reached or gave an answer that is not one of the above. *)
  ]
[@@deriving show]

(** A GitLab group id and an access token whose user GitLab confirmed has at least Maintainer access
    to that group. Only {!verify} makes one, and {!Tests.prove} from given GitLab answers. *)
type proof

(** [verify ~api_base_url ~access_token ~group_id] is the proof when the user of [access_token] has
    at least Maintainer access to the GitLab group [group_id] on the instance at [api_base_url]. The
    token is used for these two reads only. *)
val verify :
  api_base_url:Uri.t -> access_token:string -> group_id:int -> (proof, [> err ]) result Abb.Future.t

val group_id : proof -> int
val access_token : proof -> string

(** Exposed for tests: the decisions, with GitLab's answers as inputs. *)
module Tests : sig
  val user_id :
    (Gitlabc_user.GetApiV4User.Responses.t Openapi.Response.t, Openapic_abb.call_err) result ->
    (int, err) result

  val group_access :
    ( Gitlabc_groups_members.GetApiV4GroupsIdMembersAllUserId.Responses.t Openapi.Response.t,
      Openapic_abb.call_err )
    result ->
    (unit, err) result

  (** [prove ~group_id ~access_token ~user ~member] is what {!verify} returns when GitLab gives
      [user] to the user read and [member] to the member read. *)
  val prove :
    group_id:int ->
    access_token:string ->
    user:(Gitlabc_user.GetApiV4User.Responses.t Openapi.Response.t, Openapic_abb.call_err) result ->
    member:
      ( Gitlabc_groups_members.GetApiV4GroupsIdMembersAllUserId.Responses.t Openapi.Response.t,
        Openapic_abb.call_err )
      result ->
    (proof, err) result
end

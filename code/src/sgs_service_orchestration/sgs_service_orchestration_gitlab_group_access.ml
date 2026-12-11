type err =
  [ `Gitlab_token_rejected_err
  | `Gitlab_not_group_member_err
  | `Gitlab_access_level_err of int
  | `Gitlab_call_err of Openapic_abb.call_err
  ]
[@@deriving show]

type proof = {
  group_id : int;
  access_token : string;
}

let user_agent = "Stategraph"

(* GitLab's Maintainer access level. Owner is 50. *)
let maintainer_access_level = 40

let token_rejected resp =
  match Openapi.Response.status resp with
  | 401 | 403 -> true
  | _ -> false

let user_id :
    (Gitlabc_user.GetApiV4User.Responses.t Openapi.Response.t, Openapic_abb.call_err) result ->
    (int, err) result = function
  | Ok resp ->
      let (`OK { Gitlabc_components.API_Entities_UserPublic.id; _ }) =
        Openapi.Response.value resp
      in
      Ok id
  | Error (`Missing_response resp) when token_rejected resp -> Error `Gitlab_token_rejected_err
  | Error err -> Error (`Gitlab_call_err err)

let group_access :
    ( Gitlabc_groups_members.GetApiV4GroupsIdMembersAllUserId.Responses.t Openapi.Response.t,
      Openapic_abb.call_err )
    result ->
    (unit, err) result = function
  | Ok resp -> (
      match Openapi.Response.value resp with
      | `OK { Gitlabc_components.API_Entities_Member.access_level; _ } ->
          if access_level >= maintainer_access_level then Ok ()
          else Error (`Gitlab_access_level_err access_level)
      | `Not_found -> Error `Gitlab_not_group_member_err)
  | Error (`Missing_response resp) when token_rejected resp -> Error `Gitlab_token_rejected_err
  | Error err -> Error (`Gitlab_call_err err)

let prove ~group_id ~access_token ~user ~member =
  let open CCResult.Infix in
  user_id user >>= fun _ -> group_access member >|= fun () -> { group_id; access_token }

let verify ~api_base_url ~access_token ~group_id =
  let open Abb.Future.Infix_monad in
  let client = Openapic_abb.create ~user_agent ~base_url:api_base_url (`Bearer access_token) in
  Openapic_abb.call client (Gitlabc_user.GetApiV4User.make ())
  >>= fun resp ->
  match user_id resp with
  | Error (#err as err) -> Abb.Future.return (Error err)
  | Ok user_id -> (
      let module G = Gitlabc_groups_members.GetApiV4GroupsIdMembersAllUserId in
      Openapic_abb.call client G.(make (Parameters.make ~id:(CCInt.to_string group_id) ~user_id))
      >>| fun resp ->
      match group_access resp with
      | Ok () -> Ok { group_id; access_token }
      | Error (#err as err) -> Error err)

let group_id t = t.group_id
let access_token t = t.access_token

module Tests = struct
  let user_id = user_id
  let group_access = group_access
  let prove = prove
end

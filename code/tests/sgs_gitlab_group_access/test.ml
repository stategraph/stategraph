(* Which GitLab answers let a token provision a group. Pure, so every case runs
   without a GitLab instance. *)

module Access = Sgs_service_orchestration_gitlab_group_access

let request_uri = Uri.of_string "https://gitlab.example.com/api/v4/user"
let response ~status v = Openapi.Response.make ~headers:[] ~request_uri ~status v
let missing ~status = Error (`Missing_response (response ~status ""))

let user id =
  Ok
    (response
       ~status:200
       (`OK
          {
            Gitlabc_components.API_Entities_UserPublic.avatar_url = None;
            created_at = "2026-01-01T00:00:00Z";
            email = None;
            id;
            name = None;
            public_email = None;
            state = None;
            username = "maintainer";
          }))

let member access_level =
  Ok
    (response
       ~status:200
       (`OK
          {
            Gitlabc_components.API_Entities_Member.access_level;
            avatar_path = None;
            avatar_url = None;
            created_at = None;
            created_by = None;
            email = None;
            expires_at = None;
            id = None;
            locked = None;
            member_role = None;
            membership_state = None;
            name = None;
            state = None;
            username = None;
            web_url = None;
          }))

let not_member = Ok (response ~status:404 `Not_found)

let test_user_id_from_token =
  Oth.test ~name:"the token's user id comes from GitLab" (fun _ ->
      Oth.Assert.true_ (Access.Tests.user_id (user 42) = Ok 42))

let test_user_token_rejected =
  Oth.test ~name:"a token GitLab answers 401 or 403 to is rejected" (fun _ ->
      Oth.Assert.true_
        (Access.Tests.user_id (missing ~status:401) = Error `Gitlab_token_rejected_err);
      Oth.Assert.true_
        (Access.Tests.user_id (missing ~status:403) = Error `Gitlab_token_rejected_err))

let test_user_other_status_is_call_err =
  Oth.test ~name:"another GitLab status on the user read is a call error" (fun _ ->
      match Access.Tests.user_id (missing ~status:500) with
      | Error (`Gitlab_call_err (`Missing_response _)) -> ()
      | _ -> Oth.Assert.false_ "expected a call error")

let test_maintainer_and_owner_allowed =
  Oth.test ~name:"Maintainer and Owner may provision" (fun _ ->
      Oth.Assert.true_ (Access.Tests.group_access (member 40) = Ok ());
      Oth.Assert.true_ (Access.Tests.group_access (member 50) = Ok ()))

let test_below_maintainer_refused =
  Oth.test ~name:"Developer and below may not provision" (fun _ ->
      Oth.Assert.true_ (Access.Tests.group_access (member 30) = Error (`Gitlab_access_level_err 30));
      Oth.Assert.true_ (Access.Tests.group_access (member 10) = Error (`Gitlab_access_level_err 10));
      Oth.Assert.true_ (Access.Tests.group_access (member 39) = Error (`Gitlab_access_level_err 39)))

let test_not_member_refused =
  Oth.test ~name:"a user GitLab does not list in the group may not provision" (fun _ ->
      Oth.Assert.true_ (Access.Tests.group_access not_member = Error `Gitlab_not_group_member_err))

let test_member_token_rejected =
  Oth.test ~name:"a token GitLab refuses on the member read is rejected" (fun _ ->
      Oth.Assert.true_
        (Access.Tests.group_access (missing ~status:401) = Error `Gitlab_token_rejected_err);
      Oth.Assert.true_
        (Access.Tests.group_access (missing ~status:403) = Error `Gitlab_token_rejected_err))

let test_member_timeout_is_call_err =
  Oth.test ~name:"a timeout on the member read is a call error" (fun _ ->
      Oth.Assert.true_
        (Access.Tests.group_access (Error `Timeout) = Error (`Gitlab_call_err `Timeout)))

let test_proof_names_group_and_token =
  Oth.test ~name:"a proof names the group and the token it was made for" (fun _ ->
      match
        Access.Tests.prove ~group_id:7 ~access_token:"glpat-x" ~user:(user 42) ~member:(member 40)
      with
      | Ok proof ->
          Oth.Assert.true_ (Access.group_id proof = 7);
          Oth.Assert.true_ (Access.access_token proof = "glpat-x")
      | Error _ -> Oth.Assert.false_ "expected a proof")

let test_no_proof_without_access =
  Oth.test ~name:"no proof unless both reads confirm the role" (fun _ ->
      let prove ~user ~member =
        Access.Tests.prove ~group_id:7 ~access_token:"glpat-x" ~user ~member
      in
      Oth.Assert.true_
        (prove ~user:(missing ~status:401) ~member:(member 50) = Error `Gitlab_token_rejected_err);
      Oth.Assert.true_
        (prove ~user:(user 42) ~member:(member 30) = Error (`Gitlab_access_level_err 30));
      Oth.Assert.true_
        (prove ~user:(user 42) ~member:not_member = Error `Gitlab_not_group_member_err))

let test =
  Oth.parallel
    [
      test_user_id_from_token;
      test_user_token_rejected;
      test_user_other_status_is_call_err;
      test_maintainer_and_owner_allowed;
      test_below_maintainer_refused;
      test_not_member_refused;
      test_member_token_rejected;
      test_member_timeout_is_call_err;
      test_proof_names_group_and_token;
      test_no_proof_without_access;
    ]

let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> test)

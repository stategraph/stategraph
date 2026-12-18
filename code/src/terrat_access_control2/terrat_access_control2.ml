type query_err = [ `Error ] [@@deriving show]
type err = query_err [@@deriving show]

let repo_config_files = Terrat_repo_config_file.paths
let is_repo_config_change = Terrat_repo_config_file.is_changed
let max_reported_diff_files = Terrat_change.Diff.max_reported_files

(* A diff that the VCS cut short can hide a change to the configuration file.
   Trusting it would let a large pull request change the configuration without
   the [access_control.terrateam_config_update] policy, so ask for the policy
   instead: an operator who is refused can see why, whereas a configuration
   change that slips through is silent. *)
let may_be_repo_config_change diff =
  Terrat_change.Diff.may_be_truncated diff || is_repo_config_change diff

module Policy = struct
  type t = {
    tag_query : Terrat_tag_query.t;
    policy : Terrat_base_repo_config_v1.Access_control.Match_list.t;
  }
  [@@deriving show]
end

module R = struct
  module Deny = struct
    type t = {
      change_match : Terrat_change_match3.Dirspace_config.t;
      policy : Terrat_base_repo_config_v1.Access_control.Match_list.t option;
    }
    [@@deriving show]
  end

  type t = {
    pass : Terrat_change_match3.Dirspace_config.t list;
    deny : Deny.t list;
  }
  [@@deriving show]
end

module type S = sig
  type client
  type repo

  val query :
    request_id:string ->
    client ->
    repo ->
    string ->
    Terrat_base_repo_config_v1.Access_control.Match.t ->
    (bool, [> query_err ]) result Abb.Future.t

  val is_ci_changed :
    request_id:string ->
    client ->
    repo ->
    Terrat_change.Diff.t list ->
    (bool, [> err ]) result Abb.Future.t
end

module Make (S : S) = struct
  module Ctx = struct
    type t = {
      request_id : string;
      client : S.client;
      config : Terrat_config.t;
      repo : S.repo;
      user : string;
    }
    [@@warning "-69"]

    let make ~request_id ~client ~config ~repo ~user () = { request_id; client; config; repo; user }
    let set_user user t = { t with user }
  end

  module Answers = CCMap.Make (Terrat_base_repo_config_v1.Access_control.Match)

  (* [answers] holds the answer of each rule already asked for [ctx.user]: the answer of a rule in
     it is used again, without a query. *)
  let rec test_queries' ctx answers = function
    | [] -> Abbs_fc.return_ok (None, answers)
    | q :: qs -> (
        let open Abbs_fc.Infix_result_monad in
        (match Answers.find_opt q answers with
          | Some answer -> Abbs_fc.return_ok answer
          | None ->
              S.query ~request_id:ctx.Ctx.request_id ctx.Ctx.client ctx.Ctx.repo ctx.Ctx.user q)
        >>= fun answer ->
        let answers = Answers.add q answer answers in
        match answer with
        | true -> Abbs_fc.return_ok (Some q, answers)
        | false -> test_queries' ctx answers qs)

  let test_queries ctx qs =
    let open Abbs_fc.Infix_result_monad in
    test_queries' ctx Answers.empty qs >>| fst

  let eval_ci_change ctx ci_config_change diff =
    let open Abbs_fc.Infix_result_monad in
    S.is_ci_changed ~request_id:ctx.Ctx.request_id ctx.Ctx.client ctx.Ctx.repo diff
    >>= function
    | true -> test_queries ctx ci_config_change >>| fun res -> CCOption.is_some res
    | false -> Abbs_fc.return_ok true

  let eval_files ctx files_policy diff =
    let files =
      CCList.flat_map
        (function
          | Terrat_change.Diff.(Add { filename } | Change { filename } | Remove { filename }) ->
              [ filename ]
          | Terrat_change.Diff.Move { filename; previous_filename } ->
              [ filename; previous_filename ])
        diff
    in
    let matching_files =
      Sln_map.String.filter (fun key _ -> CCList.mem ~eq:CCString.equal key files) files_policy
    in
    let open Abb.Future.Infix_monad in
    Abbs_fc.List_result.iter
      ~f:(fun (fname, policy) ->
        let open Abbs_fc.Infix_result_monad in
        test_queries ctx policy
        >>? function
        | Some _ -> Ok ()
        | None -> Error (`Denied (fname, policy)))
      (Sln_map.String.to_list matching_files)
    >>= function
    | Ok () -> Abbs_fc.return_ok `Ok
    | Error (`Denied _ as ret) -> Abbs_fc.return_ok ret
    | Error (#query_err as err) -> Abbs_fc.return_err err

  let eval_repo_config ctx terrateam_config_change diff =
    let open Abbs_fc.Infix_result_monad in
    if may_be_repo_config_change diff then
      test_queries ctx terrateam_config_change >>| fun res -> CCOption.is_some res
    else Abbs_fc.return_ok true

  let eval ctx policies change_matches =
    let open Abbs_fc.Infix_result_monad in
    Abbs_fc.List_result.fold_left
      ~f:(fun ((R.{ pass; deny } as r), answers) change ->
        match
          CCList.find_opt
            (fun Policy.{ tag_query; _ } -> Terrat_change_match3.match_tag_query ~tag_query change)
            policies
        with
        | Some Policy.{ policy; _ } -> (
            test_queries' ctx answers policy
            >>| function
            | Some _, answers -> (R.{ r with pass = change :: pass }, answers)
            | None, answers ->
                ( R.{ r with deny = Deny.{ change_match = change; policy = Some policy } :: deny },
                  answers ))
        | None ->
            Abbs_fc.return_ok
              (R.{ r with deny = Deny.{ change_match = change; policy = None } :: deny }, answers))
      ~init:(R.{ pass = []; deny = [] }, Answers.empty)
      change_matches
    >>| fst

  let eval_match_list ctx match_list =
    let open Abbs_fc.Infix_result_monad in
    test_queries ctx match_list >>| fun res -> CCOption.is_some res
end

module Tests = struct
  let repo_config_files = repo_config_files
  let is_repo_config_change = is_repo_config_change
  let max_reported_diff_files = max_reported_diff_files
  let may_be_repo_config_change = may_be_repo_config_change
end

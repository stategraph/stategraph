let select_access_token_sql =
  Mql_sql.read "select gi.access_token from gitlab_installations gi where gi.id = $installation_id"

let src = Logs.Src.create "terrat_vcs_api_gitlab"

module Logs = (val Logs.src_log src : Logs.LOG)

module Metrics = struct
  module Call_retry_wait_histograph = Prmths.Histogram (struct
    let spec = Prmths.Histogram_spec.of_exponential ~start:30.0 ~factor:1.2 ~count:20
  end)

  module Rate_limit_remaining_histograph = Prmths.Histogram (struct
    let spec =
      Prmths.Histogram_spec.of_list
        [ 100.0; 500.0; 1000.0; 2000.0; 3000.0; 4000.0; 5000.0; 6000.0; 10000.0 ]
  end)

  let namespace = "terrat_vcs_api"
  let subsystem = "gitlab"

  let call_retries_total =
    let help = "Number of retries in a call" in
    Prmths.Counter.v ~help ~namespace ~subsystem "call_retries_total"

  let rate_limit_retry_wait_seconds =
    let help = "Number of seconds a call has spent waiting due to rate limit" in
    Call_retry_wait_histograph.v ~help ~namespace ~subsystem "rate_limit_retry_wait_seconds"

  let rate_limit_remaining_count =
    let help = "Number of calls remaining in the rate limit window." in
    Rate_limit_remaining_histograph.v ~help ~namespace ~subsystem "rate_limit_remaining_count"

  let rate_limit_err_total =
    let help = "Number of calls abandoned because the rate limit wait exceeded the call timeout" in
    Prmths.Counter.v ~help ~namespace ~subsystem "rate_limit_err_total"
end

let fetch_pull_request_tries = 6
let one_minute = Duration.(to_f (of_min 1))
let thirty_seconds = Duration.(to_f (of_sec 30))

(* let log_call = function *)
(*   | `Req req -> *)
(*       Logs.debug (fun m -> *)
(*           m "req = %a" (Openapi.Request.pp (fun fmt _ -> Format.fprintf fmt "<opaque>")) req) *)
(*   | `Resp resp -> *)
(*       Logs.debug (fun m -> *)
(*           m "resp = %a" (Openapi.Response.pp (fun fmt _ -> Format.fprintf fmt "<opaque>")) resp) *)
(*   | `Err (#Openapic_abb.call_err as err) -> *)
(*       Logs.debug (fun m -> m "err = %a" Openapic_abb.pp_call_err err) *)

(* A call GitLab did not answer inside the call timeout.  It is reported apart
   from [`Error] so that the user is told GitLab is unresponsive, rather than
   that something inside Terrateam broke.  [operation] names the call and is
   printed in the comment the user sees. *)
let vcs_api_timeout_err ~request_id operation =
  Logs.err (fun m -> m "%s : %s : TIMEOUT" request_id operation);
  Abbs_fc.return_err (`Vcs_api_timeout_err operation)

(* A call GitLab refused for a rate limit, where the wait it asked for is longer
   than the call timeout.  It is reported apart from [`Error] so that the user is
   told to wait, and apart from [`Vcs_api_timeout_err] because GitLab did answer:
   what it said was "not yet".  [operation] names the call and is printed in the
   comment the user sees. *)
let vcs_api_rate_limit_err ~request_id operation =
  Logs.err (fun m -> m "%s : %s : RATE_LIMIT" request_id operation);
  Abbs_fc.return_err (`Vcs_api_rate_limit_err operation)

let is_rate_limit_status status = status = 403 || status = 429

(* GitLab has no equivalent of GitHub's secondary rate limit, but it does reject
   an over-limit request with the RateLimit-* headers, unprefixed.  Without this
   the retry loop below never treats a rate limit reply as retryable at all. *)
let is_rate_limit_error resp =
  let headers = Openapi.Response.headers resp in
  let get k = CCList.Assoc.get ~eq:CCString.equal_caseless k headers in
  is_rate_limit_status (Openapi.Response.status resp)
  &&
  match (get "retry-after", get "ratelimit-remaining", get "ratelimit-reset") with
  | Some _, _, _ | None, Some "0", Some _ -> true
  | _, _, _ -> false

let rate_limit_decision ~headers ~status ~now ~max_wait =
  let get k = CCList.Assoc.get ~eq:CCString.equal_caseless k headers in
  let decide wait =
    (* The reset instant can already have passed, which is a wait of zero rather
       than a negative sleep. *)
    let wait = CCFloat.max 0.0 wait in
    if wait > max_wait then `Fail wait else `Wait wait
  in
  if is_rate_limit_status status then
    match (get "retry-after", get "ratelimit-remaining", get "ratelimit-reset") with
    | Some retry_after, _, _ ->
        decide @@ CCOption.map_or ~default:one_minute CCFloat.of_int (CCInt.of_string retry_after)
    | None, Some "0", Some retry_time ->
        decide
        @@ CCOption.map_or
             ~default:one_minute
             (fun reset -> reset -. now)
             (CCFloat.of_string_opt retry_time)
    | _, _, _ -> `No_wait
  else `No_wait

(* The rate limit headers, whichever shape the response arrived in.  A status the
   generated client has no binding for comes back as [`Missing_response], so a
   403 from an endpoint whose spec declares no 403 never arrives as [Ok] and
   reading only that case would miss it. *)
let rate_limit_headers = function
  | Ok resp -> Some (Openapi.Response.headers resp, Openapi.Response.status resp)
  | Error (`Missing_response resp) ->
      Some (Openapi.Response.headers resp, Openapi.Response.status resp)
  | Error _ -> None

let get_rate_limit_remaining resp =
  let headers = Openapi.Response.headers resp in
  let get k = CCList.Assoc.get ~eq:CCString.equal_caseless k headers in
  CCOption.map CCFloat.of_int @@ CCOption.flat_map CCInt.of_string @@ get "ratelimit-remaining"

(* [`Fail] cannot reach here: [call] turns it into [`Rate_limit_err] before the
   loop gets as far as sleeping. *)
let retry_wait ~max_wait default_wait res =
  let open Abb.Future.Infix_monad in
  CCOption.map_or
    ~default:(Abb.Future.return default_wait)
    (fun (headers, status) ->
      Abb.Sys.time ()
      >>= fun now ->
      match rate_limit_decision ~headers ~status ~now ~max_wait with
      | `Wait wait ->
          Logs.debug (fun m -> m "RATE_LIMIT : WAIT : wait=%0.2f : max_wait=%0.2f" wait max_wait);
          Metrics.Call_retry_wait_histograph.observe Metrics.rate_limit_retry_wait_seconds wait;
          Abb.Future.return wait
      | `Fail _ | `No_wait -> Abb.Future.return default_wait)
    (rate_limit_headers res)

(* Whether a failed call to the forge is a transport fault worth trying again.  A
   [`Missing_response] is a status the generated client has no binding for.  A 4xx among them is a
   verdict on the request and not a fault -- trying it again cannot change it.  GitLab answers a
   ref that is gone with a bound [Bad_request] or [Not_found], which arrives as [Ok]; the unbound
   4xx of an endpoint without those bindings deserves the same answer.  A 5xx is the forge
   failing while it answers, which a retry can change. *)
let retryable_missing_response = function
  | Error (`Missing_response resp) -> Openapi.Response.status resp >= 500
  | Ok _ | Error _ -> false

let call ?(tries = 3) t req =
  let max_wait = CCOption.get_or ~default:thirty_seconds (Openapic_abb.call_timeout t) in
  Abbs_fc.retry
    ~f:(fun () ->
      let open Abb.Future.Infix_monad in
      Openapic_abb.call t req
      >>= fun res ->
      (match res with
      | Ok resp ->
          CCOption.iter
            (fun remaining ->
              Metrics.Rate_limit_remaining_histograph.observe
                Metrics.rate_limit_remaining_count
                remaining)
            (get_rate_limit_remaining resp)
      | Error _ -> ());
      CCOption.map_or
        ~default:(Abb.Future.return res)
        (fun (headers, status) ->
          Abb.Sys.time ()
          >>= fun now ->
          match rate_limit_decision ~headers ~status ~now ~max_wait with
          | `Fail wait ->
              (* [max_wait] is the time budget the caller gave this call.  A back
                 off longer than the budget cannot be honoured without overrunning
                 it, thus give up now rather than sleep and overrun. *)
              Logs.warn (fun m -> m "RATE_LIMIT : ERR : wait=%0.2f : max_wait=%0.2f" wait max_wait);
              Prmths.Counter.inc_one Metrics.rate_limit_err_total;
              Abbs_fc.return_err `Rate_limit_err
          | `Wait _ | `No_wait -> Abb.Future.return res)
        (rate_limit_headers res))
    ~while_:
      (Abbs_fc.finite_tries tries (function
        (* Must precede the [Error _] arm: [`Rate_limit_err] is a member of
           [Openapic_abb.call_err], and retrying it would sleep for nothing. *)
        | Error `Rate_limit_err -> false
        | Error _ -> true
        | Ok resp -> Openapi.Response.status resp >= 500 || is_rate_limit_error resp))
    ~betwixt:
      (Abbs_fc.series ~start:1.5 ~step:(( *. ) 1.5) (fun n res ->
           Prmths.Counter.inc_one Metrics.call_retries_total;
           let open Abb.Future.Infix_monad in
           retry_wait ~max_wait n res >>= Abb.Sys.sleep))

module Config = struct
  type t = {
    config : Terrat_config.t;
    gitlab : Terrat_config.Gitlab.t;
  }

  type vcs_config = Terrat_config.Gitlab.t

  let make ~config ~vcs_config () = { config; gitlab = vcs_config }
  let config t = t.config
  let vcs_config t = t.gitlab
end

module User = struct
  module Id = struct
    type t = string [@@deriving yojson, show, eq]

    let of_string = CCOption.return
    let to_string = CCFun.id
  end

  type t = string [@@deriving yojson]

  let make = CCFun.id
  let id = CCFun.id
  let to_string = CCFun.id
end

module Account = struct
  module Id = struct
    type t = int [@@deriving yojson, show, eq]

    let of_string = CCInt.of_string
    let to_string = CCInt.to_string
  end

  type t = { installation_id : int } [@@deriving make, show, yojson, eq]

  let make installation_id = { installation_id }
  let id t = t.installation_id
  let to_string t = CCInt.to_string t.installation_id
end

module Comment = struct
  module Id = struct
    type t = int [@@deriving eq, ord, show, yojson]

    let of_string = CCInt.of_string
    let to_string = CCInt.to_string
  end

  type t = { id : Id.t } [@@deriving eq, yojson]

  let make ~id () = { id }
  let id t = t.id
end

module Repo = struct
  module Id = struct
    type t = int [@@deriving yojson, show, eq]

    let of_string = CCInt.of_string
    let to_string = CCInt.to_string
  end

  type t = {
    id : int;
    owner : string;
    name : string;
  }
  [@@deriving show, eq, yojson]

  let make ~id ~name ~owner () = { id; owner; name }
  let name t = t.name
  let owner t = t.owner
  let to_string t = t.owner ^ "/" ^ t.name
  let id t = t.id
end

module Remote_repo = struct
  module P = Gitlabc_components.API_Entities_ProjectWithAccess

  type t = P.t [@@deriving yojson]

  let to_repo t =
    match CCString.Split.left ~by:"/" t.P.path_with_namespace with
    | Some (owner, name) -> { Repo.id = t.P.id; owner; name }
    | None -> assert false

  let default_branch t = t.P.default_branch
  let is_archived t = CCOption.get_or ~default:false t.P.archived
end

module Ref = struct
  type t = string [@@deriving show, eq, yojson]

  let to_string = CCFun.id
  let of_string = CCFun.id
end

module Pull_request = struct
  module Id = struct
    type t = int [@@deriving yojson, show, eq]

    let of_string = CCInt.of_string
    let to_string = CCInt.to_string
  end

  include Terrat_pull_request

  type 'diff t = (Id.t, 'diff, Repo.t, Ref.t) Terrat_pull_request.t [@@deriving show, to_yojson]
end

module Client = struct
  type t = {
    account : Account.t;
    client : Openapic_abb.t;
  }
  [@@warning "-69"]

  type native = Openapic_abb.t

  let make ~account ~client ~config:_ () = { account; client }
  let to_native t = t.client
end

let fetch_branch_sha ~request_id client repo ref_ =
  let run =
    let module Gl = Gitlabc_projects_repository.GetApiV4ProjectsIdRepositoryBranchesBranch in
    let open Abbs_fc.Infix_result_monad in
    call
      client.Client.client
      Gl.(make (Parameters.make ~id:(CCInt.to_string @@ Repo.id repo) ~branch:ref_))
    >>| fun resp ->
    let module B = Gitlabc_components.API_Entities_Branch in
    let module C = Gitlabc_components_api_entities_commit in
    match Openapi.Response.value resp with
    | `OK { B.commit = { C.id; _ }; _ } -> Some id
    | `Not_found -> None
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as ret -> Abb.Future.return ret
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "FETCH_BRANCH_SHA"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_BRANCH_SHA"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : FETCH_BRANCH_SHA : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

(* GitLab keeps no cache: the answer is always current, which is correct for every caller. *)
let fetch_branch_sha_cached = fetch_branch_sha

(* 100 is the largest page GitLab gives. One page bounds the cost of the call
   and bounds how far back a lineage test can look. *)
let commits_page_size = 100

let fetch_branch_commits ~request_id client repo ref_ =
  let run =
    let module Gl = Gitlabc_projects_repository.GetApiV4ProjectsIdRepositoryCommits in
    let open Abbs_fc.Infix_result_monad in
    call
      client.Client.client
      Gl.(
        make
          (Parameters.make
             ~id:(CCInt.to_string @@ Repo.id repo)
             ~ref_name:(Some ref_)
             ~per_page:commits_page_size
             ()))
    >>= fun resp ->
    let module C = Gitlabc_components_api_entities_commit in
    match Openapi.Response.value resp with
    | `OK commits -> Abbs_fc.return_ok (CCList.map (fun { C.id; _ } -> id) commits)
    | (`Bad_request | `Unauthorized | `Not_found) as err -> Abbs_fc.return_err err
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as ret -> Abb.Future.return ret
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "FETCH_BRANCH_COMMITS"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_BRANCH_COMMITS"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : FETCH_BRANCH_COMMITS : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error
  | Error (`Bad_request | `Unauthorized | `Not_found) ->
      Logs.err (fun m -> m "%s : FETCH_BRANCH_COMMITS : REFUSED" request_id);
      Abbs_fc.return_err `Error

let fetch_file ~request_id client repo ref_ path =
  let run =
    let module Gl = Gitlabc_projects_repository.GetApiV4ProjectsIdRepositoryFilesFilePath in
    let open Abbs_fc.Infix_result_monad in
    call
      client.Client.client
      Gl.(make (Parameters.make ~id:(CCInt.to_string @@ Repo.id repo) ~file_path:path ~ref_))
    >>| fun resp ->
    let module OK = Gl.Responses.OK in
    match Openapi.Response.value resp with
    | `OK { OK.content; encoding = Some `Base64; _ } ->
        Some (Base64.decode_exn (CCString.replace ~sub:"\n" ~by:"" content))
    | `OK { OK.content; _ } -> Some content
    | `Not_found -> None
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as ret -> Abb.Future.return ret
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "FETCH_FILE"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_FILE"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : FETCH_FILE : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let fetch_remote_repo' ~request_id:_ client repo =
  let module Gl = Gitlabc_projects.GetApiV4ProjectsId in
  let open Abbs_fc.Infix_result_monad in
  let id = CCInt.to_string @@ Repo.id repo in
  call client.Client.client Gl.(make (Parameters.make ~id ()))
  >>| fun resp ->
  match Openapi.Response.value resp with
  | `OK p -> Some p
  | `Not_found -> None

let fetch_remote_repo ~request_id client repo =
  let open Abb.Future.Infix_monad in
  fetch_remote_repo' ~request_id client repo
  >>= function
  | Ok (Some repo) -> Abbs_fc.return_ok repo
  | Ok None ->
      Logs.err (fun m ->
          m "%s : FETCH_REMOTE_REPO : repo=%s : `Not_found" request_id (Repo.to_string repo));
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "FETCH_REMOTE_REPO"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_REMOTE_REPO"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m ->
          m
            "%s : FETCH_REMOTE_REPO : repo=%s : %a"
            request_id
            (Repo.to_string repo)
            Openapic_abb.pp_call_err
            err);
      Abbs_fc.return_err `Error

(* A project is read by its path, [owner/name], which the client sends
   percent-encoded.  The tree of [config] is read recursively, one page at a
   time. *)
let fetch_centralized_repo ~request_id client owner =
  let module Gl = Gitlabc_projects.GetApiV4ProjectsId in
  let module Glt = Gitlabc_projects_repository.GetApiV4ProjectsIdRepositoryTree in
  let module T = Gitlabc_components_api_entities_treeobject in
  let module Cr = Terrat_vcs_api.Centralized_repo in
  let holds_config remote_repo =
    let repo = Remote_repo.to_repo remote_repo in
    Openapic_abb.fold
      ~page:Openapic_abb.Page.gitlab
      client.Client.client
      ~init:false
      ~f:(fun holds resp ->
        match Openapi.Response.value resp with
        | `OK tree ->
            Abbs_fc.return_ok
              (holds
              || CCList.exists
                   (fun { T.path; type_; _ } ->
                     CCString.equal type_ "blob" && Cr.is_config_path path)
                   tree)
        | `Not_found -> Abbs_fc.return_ok holds)
      Glt.(
        make
          (Parameters.make
             ~id:(CCInt.to_string @@ Repo.id repo)
             ~path:(Some Cr.directory)
             ~ref_:(Some (Remote_repo.default_branch remote_repo))
             ~recursive:true
             ()))
  in
  let lookup name =
    let run =
      let open Abbs_fc.Infix_result_monad in
      call client.Client.client Gl.(make (Parameters.make ~id:(owner ^ "/" ^ name) ()))
      >>= fun resp ->
      match Openapi.Response.value resp with
      | `Not_found -> Abbs_fc.return_ok None
      | `OK remote_repo ->
          holds_config remote_repo >>| fun holds -> if holds then Some remote_repo else None
    in
    let open Abb.Future.Infix_monad in
    run
    >>= function
    | Ok _ as r -> Abb.Future.return r
    | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "FETCH_CENTRALIZED_REPO"
    | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_CENTRALIZED_REPO"
    | Error (#Openapic_abb.call_err as err) ->
        Logs.err (fun m ->
            m
              "%s : FETCH_CENTRALIZED_REPO : repo=%s/%s : %a"
              request_id
              owner
              name
              Openapic_abb.pp_call_err
              err);
        Abbs_fc.return_err `Error
  in
  Cr.select lookup

let fetch_diff_files ~request_id ~base_ref ~branch_ref repo client =
  let module R = Gitlabc_projects_repository.GetApiV4ProjectsIdRepositoryCompare in
  let run =
    let open Abbs_fc.Infix_result_monad in
    let id = CCInt.to_string @@ Repo.id repo in
    call client.Client.client R.(make (Parameters.make ~from:base_ref ~to_:branch_ref ~id ()))
    >>| fun resp ->
    let module C = Gitlabc_components.API_Entities_Compare in
    let module Tcd = Terrat_change.Diff in
    let module D = Gitlabc_components_api_entities_diff in
    let (`OK compare) = Openapi.Response.value resp in
    let diff = CCOption.get_or ~default:[] compare.C.diffs in
    CCList.map
      (function
        | { D.old_path = filename; deleted_file = true; _ } -> Tcd.Remove { filename }
        | { D.old_path = previous_filename; new_path = filename; _ }
          when not (CCString.equal previous_filename filename) ->
            Tcd.Move { previous_filename; filename }
        | { D.new_path = filename; new_file = true; _ } -> Tcd.Add { filename }
        | { D.new_path = filename; _ } -> Tcd.Change { filename })
      diff
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error `Error ->
      Logs.err (fun m -> m "%s : FETCH_DIFF_FILES" request_id);
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "FETCH_DIFF_FILES"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_DIFF_FILES"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : FETCH_DIFF_FILES : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let create_client ~request_id config account db =
  let open Abb.Future.Infix_monad in
  let vcs_config = Config.vcs_config config in
  let installation_id = Account.id account in
  let select_access_token () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* access_token *)
      Ret.text
      /^ select_access_token_sql
      /% Var.bigint "installation_id")
  in
  Pgsql_io.Prepared_stmt.fetch
    db
    (select_access_token ())
    ~f:CCFun.id
    (CCInt64.of_int installation_id)
  >>= function
  | Ok [] ->
      Logs.err (fun m -> m "%s : GITLAB_ACCESS_TOKEN_NOT_FOUND" request_id);
      Abbs_fc.return_err `Error
  | Ok (access_token :: _) ->
      let gitlab_client =
        Openapic_abb.create
          ~user_agent:"Terrateam"
          ~call_timeout:(Terrat_config.Gitlab.call_timeout vcs_config)
          ~base_url:(Terrat_config.Gitlab.api_base_url vcs_config)
          (`Bearer access_token)
      in
      Abbs_fc.return_ok (Client.make ~account ~config ~client:gitlab_client ())
  | Error (#Pgsql_io.err as err) ->
      Logs.err (fun m -> m "%s : %a" request_id Pgsql_io.pp_err err);
      Abbs_fc.return_err `Error

let fetch_tree ~request_id client repo ref_ =
  let module Gl = Gitlabc_projects_repository.GetApiV4ProjectsIdRepositoryTree in
  let run =
    let open Abbs_fc.Infix_result_monad in
    Openapic_abb.collect_all
      ~page:Openapic_abb.Page.gitlab
      client.Client.client
      Gl.(
        make
          (Parameters.make
             ~id:(CCInt.to_string @@ Repo.id repo)
             ~ref_:(Some ref_)
             ~recursive:true
             ()))
    >>| fun tree ->
    let module T = Gitlabc_components_api_entities_treeobject in
    let module Files = Terrat_api_components.Work_manifest_build_tree_result.Files in
    (* [changed] stays empty.  Whether a file changed is a question about two trees, and this call
       knows one of them. *)
    CCList.filter_map
      (function
        | { T.path; type_ = "blob"; id; _ } ->
            Some { Files.Items.changed = None; id = Some id; path }
        | _ -> None)
      tree
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error `Error ->
      Logs.err (fun m -> m "%s : FETCH_TREE" request_id);
      Abbs_fc.return_err `Error
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_TREE"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : FETCH_TREE : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let comment_on_pull_request ~request_id client pull_request body =
  let module Gl =
    Gitlabc_projects_merge_requests.PostApiV4ProjectsIdMergeRequestsMergeRequestIidNotesNotesId
  in
  let run =
    let open Abbs_fc.Infix_result_monad in
    let body = { Gl.Request_body.body = Terrat_comment.add_self_marker body } in
    call
      client.Client.client
      Gl.(
        make
          ~body
          (Parameters.make
             ~id:(CCInt.to_string @@ Repo.id @@ Terrat_pull_request.repo pull_request)
             ~merge_request_iid:(Terrat_pull_request.id pull_request)))
    >>? fun resp ->
    match Openapi.Response.value resp with
    | `Created { Gl.Responses.Created.id } -> Ok id
    | `Not_found -> Error `Not_found
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _id as r -> Abb.Future.return r
  | Error (#Gl.Responses.t as err) ->
      Logs.err (fun m -> m "%s : COMMENT_ON_PULL_REQUEST : %a" request_id Gl.Responses.pp err);
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "COMMENT_ON_PULL_REQUEST"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "COMMENT_ON_PULL_REQUEST"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m ->
          m "%s : COMMENT_ON_PULL_REQUEST : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let delete_pull_request_comment ~request_id client pull_request comment_id =
  let module Gl =
    Gitlabc_projects_merge_requests.DeleteApiV4ProjectsIdMergeRequestsMergeRequestIidNotesNotesId
  in
  let run =
    let open Abbs_fc.Infix_result_monad in
    call
      client.Client.client
      Gl.(
        make
          (Parameters.make
             ~id:(CCInt.to_string @@ Repo.id @@ Terrat_pull_request.repo pull_request)
             ~merge_request_iid:(Terrat_pull_request.id pull_request)
             ~note_id:comment_id))
    >>= fun resp ->
    match Openapi.Response.value resp with
    | `OK -> Abb.Future.return (Ok ())
    | `Not_found -> Abb.Future.return (Error `Not_found)
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok () -> Abb.Future.return (Ok ())
  | Error (#Gl.Responses.t as err) ->
      Logs.err (fun m ->
          m "%s : DELETE_COMMENT_ON_PULL_REQUEST : %a" request_id Gl.Responses.pp err);
      (* Ignore all errors as this can fail for a bunch of reasons and we don't
         want to block the actual commenting *)
      Abb.Future.return (Ok ())
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m ->
          m "%s : DELETE_COMMENT_ON_PULL_REQUEST : %a" request_id Openapic_abb.pp_call_err err);
      Abb.Future.return (Ok ())

(* GitLab has no equivalent of GitHub's "minimize comment", so collapse the
   note instead: replace its body with a closed [<details>] block.

   Unlike GitHub's minimize this does not keep the original output, and the
   generated client is why.  Reading the note first in order to wrap its body
   needs [API_Entities_Note], which declares [system], [id] and [project_id] as
   [string option] where GitLab sends booleans and integers, so decoding a real
   note fails with a conversion error.  That is what made the first attempt at
   this silently do nothing while delete worked.

   Collapsing to a marker is therefore what minimize means here, and it is the
   outcome audit item 05 allows for.  The full output is still in the run page
   the comment links to and in the GitLab CI log.  Preserving it inline needs
   the client's note schema fixed first. *)
let minimize_pull_request_comment ~request_id client pull_request comment_id =
  let module Gl =
    Gitlabc_projects_merge_requests.PutApiV4ProjectsIdMergeRequestsMergeRequestIidNotesNotesId
  in
  let body =
    "<details><summary>Outdated output (minimized)</summary>\n\n\
     This output was superseded by a later run.\n\n\
     </details>"
  in
  let run =
    let open Abbs_fc.Infix_result_monad in
    call
      client.Client.client
      Gl.(
        make
          (Parameters.make
             ~body
             ~id:(CCInt.to_string @@ Repo.id @@ Terrat_pull_request.repo pull_request)
             ~merge_request_iid:(Terrat_pull_request.id pull_request)
             ~note_id:comment_id))
    >>= fun resp ->
    match Openapi.Response.value resp with
    | `OK -> Abb.Future.return (Ok ())
    | `Not_found -> Abb.Future.return (Error `Not_found)
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok () -> Abb.Future.return (Ok ())
  | Error (#Gl.Responses.t as err) ->
      Logs.err (fun m ->
          m "%s : MINIMIZE_COMMENT_ON_PULL_REQUEST : %a" request_id Gl.Responses.pp err);
      (* Ignore all errors as this can fail for a bunch of reasons and we don't
         want to block the actual commenting *)
      Abb.Future.return (Ok ())
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m ->
          m "%s : MINIMIZE_COMMENT_ON_PULL_REQUEST : %a" request_id Openapic_abb.pp_call_err err);
      Abb.Future.return (Ok ())

let fetch_diff ~request_id ~client ~repo merge_request_iid =
  let module Gl =
    Gitlabc_projects_merge_requests.GetApiV4ProjectsIdMergeRequestsMergeRequestIidDiffs
  in
  let run =
    let open Abbs_fc.Infix_result_monad in
    Openapic_abb.collect_all
      ~page:Openapic_abb.Page.gitlab
      client.Client.client
      Gl.(make (Parameters.make ~id:(CCInt.to_string @@ Repo.id repo) ~merge_request_iid ()))
    >>| fun diff ->
    let module Tcd = Terrat_change.Diff in
    let module D = Gitlabc_components_api_entities_diff in
    CCList.map
      (function
        | { D.old_path = filename; deleted_file = true; _ } -> Tcd.Remove { filename }
        | { D.old_path = previous_filename; new_path = filename; _ }
          when not (CCString.equal previous_filename filename) ->
            Tcd.Move { previous_filename; filename }
        | { D.new_path = filename; new_file = true; _ } -> Tcd.Add { filename }
        | { D.new_path = filename; _ } -> Tcd.Change { filename })
      diff
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error `Error ->
      Logs.err (fun m -> m "%s : FETCH_DIFF" request_id);
      Abbs_fc.return_err `Error
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_DIFF"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : FETCH_DIFF : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let fetch_pull_request' ~request_id:_ ~client ~repo merge_request_iid =
  let module Gl = Gitlabc_projects_merge_requests.GetApiV4ProjectsIdMergeRequestsMergeRequestIid in
  let module Mr = Gitlabc_components_api_entities_mergerequest in
  let open Abbs_fc.Infix_result_monad in
  Abbs_fc.retry
    ~f:(fun () ->
      call
        client.Client.client
        Gl.(make (Parameters.make ~id:(CCInt.to_string @@ Repo.id repo) ~merge_request_iid ())))
    ~while_:
      (Abbs_fc.finite_tries fetch_pull_request_tries (function
        | Ok resp -> (
            match Openapi.Response.value resp with
            | `OK { Mr.diff_refs = None; _ } -> true
            | _ -> false)
        | Error _ -> true))
    ~betwixt:
      (Abbs_fc.series ~start:2.0 ~step:(( *. ) 1.5) (fun n _ -> Abb.Sys.sleep (CCFloat.min n 8.0)))
  >>= fun resp ->
  match Openapi.Response.value resp with
  | `OK ({ Mr.diff_refs = Some diff_refs; _ } as mr) -> Abbs_fc.return_ok (diff_refs, mr)
  | `OK { Mr.diff_refs = None; _ } -> assert false
  | `Not_found -> Abbs_fc.return_err `Not_found

let fetch_pull_request ~request_id _account client repo merge_request_iid =
  let run =
    let open Abbs_fc.Infix_result_monad in
    Abbs_fc.Infix_result_app.(
      (fun mr diff -> (mr, diff))
      <$> fetch_pull_request' ~request_id ~client ~repo merge_request_iid
      <*> fetch_diff ~request_id ~client ~repo merge_request_iid)
    >>| fun ((diff_refs, mr), diff) ->
    let module Ub = Gitlabc_components_api_entities_userbasic in
    let module Mr = Gitlabc_components_api_entities_mergerequest in
    let module Dr = Gitlabc_components_api_entities_diffrefs in
    let { Dr.head_sha = branch_ref; base_sha = base_ref; _ } = diff_refs in
    let {
      Mr.author = { Ub.username; _ };
      detailed_merge_status;
      draft;
      merge_commit_sha;
      merged_at;
      source_branch = branch_name;
      state;
      target_branch = base_branch_name;
      title;
      _;
    } =
      mr
    in
    let state =
      match (state, detailed_merge_status, merge_commit_sha, merged_at) with
      | "opened", _, _, _ -> Terrat_pull_request.State.Open
      | "merged", _, Some merge_commit_sha, Some merged_at ->
          Terrat_pull_request.State.(Merged { Merged.merged_hash = merge_commit_sha; merged_at })
      (* A merged merge request without a merge commit sha is not a broken
         response.  GitLab leaves it null for some merge methods, squash in
         particular, where the resulting commit is reported elsewhere.  Fall
         back to the head of the source branch rather than crashing, since the
         merged hash is only used to identify what was merged. *)
      | "merged", _, merge_commit_sha, Some merged_at ->
          Terrat_pull_request.State.(
            Merged
              {
                Merged.merged_hash =
                  CCOption.get_or ~default:(Ref.to_string branch_ref) merge_commit_sha;
                merged_at;
              })
      (* [merged_at] is not defaultable the way the hash is: it is stored as a timestamptz, and
         Pgsql_io encodes that as text, so an empty string reaches Postgres verbatim and the insert
         fails several frames away from here. A merged merge request GitLab reports without a
         timestamp is treated as closed, which is the same "stop acting on it" outcome as an
         unrecognised state below. *)
      | "merged", _, _, None ->
          Logs.info (fun m -> m "%s : MERGED_WITHOUT_MERGED_AT : %d" request_id merge_request_iid);
          Terrat_pull_request.State.Closed
      | "closed", _, _, _ -> Terrat_pull_request.State.Closed
      (* "locked" is the remaining state GitLab documents, and it is transient
         while a merge is in progress.  Treat anything unrecognised as closed:
         it stops Terrateam acting on the merge request, which is the safe
         outcome, and it used to raise. *)
      | state, _, _, _ ->
          Logs.info (fun m -> m "%s : UNEXPECTED_MERGE_REQUEST_STATE : %s" request_id state);
          Terrat_pull_request.State.Closed
    in
    let draft = CCOption.get_or ~default:false draft in
    let provisional_merge_ref = None in
    Logs.info (fun m ->
        m
          "%s : MERGEABLE : detailed_merge_status=%s : merge_commit_sha=%s "
          request_id
          (CCOption.get_or ~default:"" detailed_merge_status)
          (CCOption.get_or ~default:"" merge_commit_sha));
    Terrat_pull_request.make
      ~base_branch_name
      ~base_ref
      ~branch_name
      ~branch_ref
      ~id:merge_request_iid
      ~state
      ~title:(Some title)
      ~user:(Some username)
      ~repo
      ~diff
      ~draft
      ~provisional_merge_ref
      ()
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error `Error ->
      Logs.err (fun m -> m "%s : FETCH_PULL_REQUEST" request_id);
      Abbs_fc.return_err `Error
  | Error `Not_found ->
      Logs.err (fun m -> m "%s : FETCH_PULL_REQUEST : `Not_found" request_id);
      Abbs_fc.return_err `Error
  | Error ((`Vcs_api_rate_limit_err _ | `Vcs_api_timeout_err _) as err) -> Abbs_fc.return_err err
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "FETCH_PULL_REQUEST"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_PULL_REQUEST"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : FETCH_PULL_REQUEST : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let react_to_comment ~request_id client pull_request comment_id =
  let module Gl =
    Gitlabc_projects_merge_requests
    .PostApiV4ProjectsIdMergeRequestsMergeRequestIidNotesNoteIdAwardEmoji
  in
  let run =
    let open Abbs_fc.Infix_result_monad in
    call
      client.Client.client
      Gl.(
        make
          (Parameters.make
             ~id:(Repo.id @@ Terrat_pull_request.repo pull_request)
             ~merge_request_iid:(Terrat_pull_request.id pull_request)
             ~note_id:comment_id
             ~name:"rocket"))
    >>? fun resp ->
    match Openapi.Response.value resp with
    | `Created _ -> Ok ()
    | (`Bad_request | `Not_found) as err -> Error err
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error (#Gl.Responses.t as err) ->
      Logs.err (fun m -> m "%s : REACT_TO_COMMENT : %a" request_id Gl.Responses.pp err);
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "REACT_TO_COMMENT"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "REACT_TO_COMMENT"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : REACT_TO_COMMENT : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let create_commit_checks ~request_id ~brand client repo ref_ checks =
  let module Gl = Gitlabc_projects_statuses.PostApiV4ProjectsIdStatusesSha in
  let run =
    let open Abbs_fc.Infix_result_monad in
    let module Glg = Gitlabc_projects_repository.GetApiV4ProjectsIdRepositoryCommitsShaStatuses in
    let module Glc = Gitlabc_components_api_entities_commitstatus in
    let module Glp = Gitlabc_projects_pipelines.GetApiV4ProjectsIdPipelines in
    let module Glpb = Gitlabc_components_api_entities_ci_pipelinebasic in
    let module Tcc = Terrat_commit_check in
    (* Only the "terrateam apply" check is published, and unlike GitHub this is
       load bearing rather than a display preference.

       A GitLab commit status is attached to a pipeline, and the pipeline's own
       status is the aggregate of the statuses attached to it.  Every check
       below is posted against the merge request's pipeline (see
       [lookup_mr_pipeline_id]), so publishing a check per dirspace would fold
       each one into that pipeline's result: a queued or failed plan for a
       single directory would drive the whole pipeline to pending or failed.
       That feeds [detailed_merge_status] as [ci_must_pass], so on a project
       that requires a green pipeline to merge it would block the merge on
       Terrateam's own bookkeeping, and it would also make the merge request
       read as broken while a plan is merely in flight.

       GitHub has no equivalent coupling: its checks are independent of one
       another, which is why the GitHub service publishes them all.

       If per-dirspace visibility is wanted here, it needs its own status
       grouping rather than the merge request pipeline -- do not simply widen
       this filter. *)
    let checks =
      CCList.filter (fun { Tcc.title; _ } -> CCString.equal title "terrateam apply") checks
    in
    let lookup_mr_pipeline_id () =
      let open Abb.Future.Infix_monad in
      call
        client.Client.client
        Glp.(
          make
            (Parameters.make
               ~id:(CCInt.to_string @@ Repo.id repo)
               ~sha:(Some ref_)
               ~source:(Some `Merge_request_event)
               ~per_page:1
               ()))
      >>= function
      | Ok resp -> (
          match Openapi.Response.value resp with
          | `OK ({ Glpb.id; _ } :: _) -> Abbs_fc.return_ok id
          | `OK [] -> Abbs_fc.return_ok None
          | `Unauthorized | `Forbidden ->
              Logs.info (fun m ->
                  m "%s : CREATE_COMMIT_CHECKS : MR_PIPELINE_LOOKUP_FAILED : auth" request_id);
              Abbs_fc.return_ok None)
      | Error err ->
          Logs.info (fun m ->
              m
                "%s : CREATE_COMMIT_CHECKS : MR_PIPELINE_LOOKUP_FAILED : %a"
                request_id
                Openapic_abb.pp_call_err
                err);
          Abbs_fc.return_ok None
    in
    lookup_mr_pipeline_id ()
    >>= fun mr_pipeline_id ->
    (match mr_pipeline_id with
      | Some _ -> Abbs_fc.return_ok (mr_pipeline_id, "mr_pipeline")
      | None ->
          Openapic_abb.collect_all
            ~page:Openapic_abb.Page.gitlab
            client.Client.client
            Glg.(
              make
                (Parameters.make
                   ~id:(CCInt.to_string @@ Repo.id repo)
                   ~sha:ref_
                   ~name:(Some (Terrat_check_title.branded_with ~brand "terrateam apply"))
                   ()))
          >>| fun existing_checks ->
          let pipeline_id =
            match existing_checks with
            | { Glc.pipeline_id; _ } :: _ -> pipeline_id
            | _ -> None
          in
          let source =
            match pipeline_id with
            | Some _ -> "existing_status"
            | None -> "none"
          in
          (pipeline_id, source))
    >>= fun (pipeline_id, source) ->
    Logs.info (fun m ->
        m
          "%s : CREATE_COMMIT_CHECKS : UPDATING_WITH_PIPELINE_ID : source=%s : pipeline_id=%s"
          request_id
          source
          (CCOption.map_or ~default:"" CCInt.to_string pipeline_id));
    let module C = Terrat_commit_check in
    let module Body = Gitlabc_components_postapiv4projectsidstatusessha in
    Abbs_fc.List_result.iter
      ~f:(fun { C.status; title; description; details_url } ->
        let body =
          {
            (* Canonical internally; brand applied at the VCS boundary. *)
            Body.context = Terrat_check_title.branded_with ~brand "terrateam external";
            coverage = None;
            description = Some description;
            name = Terrat_check_title.branded_with ~brand title;
            pipeline_id;
            ref_ = None;
            state =
              (match status with
              | C.Status.Queued -> `Pending
              | C.Status.Running -> `Running
              | C.Status.Completed -> `Success
              | C.Status.Failed -> `Failed
              | C.Status.Canceled -> `Canceled);
            (* GitLab renders this as the link on the status, the same as
               GitHub's details_url.  It is empty when there is no work manifest
               to point at, and GitLab rejects an empty string, so send None. *)
            target_url = (if CCString.is_empty details_url then None else Some details_url);
          }
        in
        Logs.info (fun m ->
            m "%s: CREATE_COMMIT_CHECKS : name=%s : status=%a" request_id title C.Status.pp status);
        call
          client.Client.client
          Gl.(make ~body (Parameters.make ~id:(CCInt.to_string @@ Repo.id repo) ~sha:ref_))
        >>? fun resp ->
        let module Cs = Gitlabc_components_api_entities_commitstatus in
        match Openapi.Response.value resp with
        | `Created { Cs.pipeline_id; _ } ->
            Logs.info (fun m ->
                m
                  "%s : CREATE_COMMIT_CHECKS : pipeline_id=%s"
                  request_id
                  (CCOption.map_or ~default:"" CCInt.to_string pipeline_id));
            Ok ()
        | `Bad_request { Gl.Responses.Bad_request.message = Some message }
          when CCString.mem ~sub:"Cannot transition status via" message -> Ok ()
        | (`Bad_request _ | `Unauthorized _ | `Forbidden _ | `Not_found _) as err -> Error err)
      checks
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error `Error ->
      Logs.err (fun m -> m "%s : CREATE_COMMIT_CHECKS" request_id);
      Abbs_fc.return_err `Error
  | Error (#Gl.Responses.t as err) ->
      Logs.err (fun m -> m "%s : CREATE_COMMIT_CHECKS : %a" request_id Gl.Responses.pp err);
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "CREATE_COMMIT_CHECKS"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "CREATE_COMMIT_CHECKS"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : CREATE_COMMIT_CHECKS : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let fetch_commit_checks ~request_id client repo ref_ =
  let module Gl = Gitlabc_projects_repository.GetApiV4ProjectsIdRepositoryCommitsShaStatuses in
  let run =
    let open Abbs_fc.Infix_result_monad in
    let module C = Terrat_commit_check in
    let module Glc = Gitlabc_components_api_entities_commitstatus in
    Openapic_abb.collect_all
      ~page:Openapic_abb.Page.gitlab
      client.Client.client
      Gl.(make (Parameters.make ~id:(CCInt.to_string @@ Repo.id repo) ~sha:ref_ ()))
    >>| fun checks ->
    CCList.map
      (fun { Glc.description; name; status; _ } ->
        {
          C.details_url = "";
          description = CCOption.get_or ~default:"" description;
          (* Normalize so internal comparisons accept both brands. *)
          title = Terrat_check_title.canonical name;
          status =
            (match status with
            | "pending" -> C.Status.Queued
            | "running" -> C.Status.Running
            | "success" -> C.Status.Completed
            | "failed" -> C.Status.Failed
            | "canceled" -> C.Status.Failed
            | "skipped" -> C.Status.Completed
            | _ -> C.Status.Queued);
        })
      checks
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error `Error ->
      Logs.err (fun m -> m "%s : FETCH_COMMIT_CHECKS" request_id);
      Abbs_fc.return_err `Error
  | Error (#Gl.Responses.t as err) ->
      Logs.err (fun m -> m "%s : FETCH_COMMIT_CHECKS : %a" request_id Gl.Responses.pp err);
      Abbs_fc.return_err `Error
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_COMMIT_CHECKS"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : FETCH_COMMIT_CHECKS : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let mergeable_of_status ~detailed_merge_status ~has_conflicts =
  match detailed_merge_status with
  | None | Some ("preparing" | "checking" | "unchecked") -> None
  | Some _ -> CCOption.map not has_conflicts

(* GitLab computes the merge asynchronously and reports [checking] until it is done, so this call
   waits for it.  It is its own request, and not part of [fetch_pull_request], because only the
   apply requirements read the answer. *)
let fetch_pull_request_mergeable ~request_id repo merge_request_iid client =
  let module Gl = Gitlabc_projects_merge_requests.GetApiV4ProjectsIdMergeRequestsMergeRequestIid in
  let module Mr = Gitlabc_components_api_entities_mergerequest in
  let open Abb.Future.Infix_monad in
  Abbs_fc.retry
    ~f:(fun () ->
      Logs.info (fun m ->
          m
            "%s : FETCH_PULL_REQUEST_MERGEABLE : repo=%s : merge_request_iid=%d"
            request_id
            (Repo.to_string repo)
            merge_request_iid);
      call
        client.Client.client
        Gl.(make (Parameters.make ~id:(CCInt.to_string @@ Repo.id repo) ~merge_request_iid ())))
    ~while_:
      (Abbs_fc.finite_tries fetch_pull_request_tries (function
        | Ok resp -> (
            match Openapi.Response.value resp with
            | `OK { Mr.detailed_merge_status = Some "checking"; _ } -> true
            | _ -> false)
        | Error _ -> true))
    ~betwixt:
      (Abbs_fc.series ~start:2.0 ~step:(( *. ) 1.5) (fun n _ -> Abb.Sys.sleep (CCFloat.min n 8.0)))
  >>= function
  | Ok resp -> (
      match Openapi.Response.value resp with
      | `OK { Mr.detailed_merge_status; has_conflicts; _ } ->
          Logs.info (fun m ->
              m
                "%s : PULL_REQUEST_MERGEABLE : merge_request_iid=%d : detailed_merge_status=%s : \
                 has_conflicts=%s"
                request_id
                merge_request_iid
                (CCOption.get_or ~default:"<none>" detailed_merge_status)
                (CCOption.map_or ~default:"<none>" Bool.to_string has_conflicts));
          Abbs_fc.return_ok (mergeable_of_status ~detailed_merge_status ~has_conflicts)
      | `Not_found -> Abbs_fc.return_err `Error)
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "FETCH_PULL_REQUEST_MERGEABLE"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_PULL_REQUEST_MERGEABLE"
  | Error _ ->
      Logs.err (fun m -> m "%s : FETCH_PULL_REQUEST_MERGEABLE" request_id);
      Abbs_fc.return_err `Error

let fetch_pull_request_approvals' ~request_id repo pull_number client =
  let module Gl =
    Gitlabc_projects_merge_requests.GetApiV4ProjectsIdMergeRequestsMergeRequestIidApprovals
  in
  let run =
    let open Abbs_fc.Infix_result_monad in
    call
      client.Client.client
      Gl.(make (Parameters.make ~id:(Repo.id repo) ~merge_request_iid:pull_number))
    >>? fun resp ->
    let module Resp = Gitlabc_components.API_Entities_MergeRequestApprovals in
    match Openapi.Response.value resp with
    | `OK { Resp.approved_by } ->
        let module A = Gitlabc_components.API_Entities_Approvals in
        let module Ub = Gitlabc_components.API_Entities_UserBasic in
        let module Prr = Terrat_pull_request_review in
        Ok
          (CCList.map (fun { A.user = { Ub.username; _ } } ->
               { Prr.id = username; status = Prr.Status.Approved; user = Some username })
          @@ CCOption.get_or ~default:[] approved_by)
    | `Not_found -> Error `Not_found
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error (#Gl.Responses.t as err) ->
      Logs.err (fun m -> m "%s : FETCH_PULL_REQUEST_APPROVALS : %a" request_id Gl.Responses.pp err);
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "FETCH_PULL_REQUEST_APPROVALS"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_PULL_REQUEST_APPROVALS"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m ->
          m "%s : FETCH_PULL_REQUEST_APPROVALS : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let fetch_pull_request_reviews' ~request_id repo pull_number client =
  let module Gl =
    Gitlabc_projects_merge_requests.GetApiV4ProjectsIdMergeRequestsMergeRequestIidReviewers
  in
  let run =
    let open Abbs_fc.Infix_result_monad in
    call
      client.Client.client
      Gl.(
        make (Parameters.make ~id:(CCInt.to_string @@ Repo.id repo) ~merge_request_iid:pull_number))
    >>? fun resp ->
    match Openapi.Response.value resp with
    | `OK reviews ->
        let module R = Gitlabc_components.API_Entities_MergeRequestReviewer in
        let module Ub = Gitlabc_components.API_Entities_UserBasic in
        let module Prr = Terrat_pull_request_review in
        Ok
          (CCList.map
             (function
               | { R.state = "reviewed"; user = { Ub.username; _ }; _ } ->
                   { Prr.id = username; status = Prr.Status.Approved; user = Some username }
               | { R.user = { Ub.username; _ }; _ } ->
                   { Prr.id = username; status = Prr.Status.Unknown; user = Some username })
             reviews)
    | `Not_found -> Error `Not_found
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error (#Gl.Responses.t as err) ->
      Logs.err (fun m -> m "%s : FETCH_PULL_REQUEST_REVIEWS : %a" request_id Gl.Responses.pp err);
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "FETCH_PULL_REQUEST_REVIEWS"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_PULL_REQUEST_REVIEWS"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m ->
          m "%s : FETCH_PULL_REQUEST_REVIEWS : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let fetch_pull_request_reviews ~request_id repo pull_number client =
  let run =
    Abbs_fc.Infix_result_app.(
      ( @ )
      <$> fetch_pull_request_approvals' ~request_id repo pull_number client
      <*> fetch_pull_request_reviews' ~request_id repo pull_number client)
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error ((`Vcs_api_rate_limit_err _ | `Vcs_api_timeout_err _) as err) -> Abbs_fc.return_err err
  | Error `Error -> Abbs_fc.return_err `Error

let fetch_pull_request_requested_reviews ~request_id repo pull_number client =
  let module Gl =
    Gitlabc_projects_merge_requests.GetApiV4ProjectsIdMergeRequestsMergeRequestIidReviewers
  in
  let run =
    let open Abbs_fc.Infix_result_monad in
    call
      client.Client.client
      Gl.(
        make (Parameters.make ~id:(CCInt.to_string @@ Repo.id repo) ~merge_request_iid:pull_number))
    >>? fun resp ->
    match Openapi.Response.value resp with
    | `OK reviews ->
        let module R = Gitlabc_components.API_Entities_MergeRequestReviewer in
        let module Ub = Gitlabc_components.API_Entities_UserBasic in
        Ok
          (CCList.map
             (fun { R.user = { Ub.username; _ }; _ } ->
               Terrat_base_repo_config_v1.Access_control.Match.User username)
             reviews)
    | `Not_found -> Error `Not_found
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _id as r -> Abb.Future.return r
  | Error (#Gl.Responses.t as err) ->
      Logs.err (fun m ->
          m "%s : FETCH_PULL_REQUEST_REQUESTED_REVIEWS : %a" request_id Gl.Responses.pp err);
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err ->
      vcs_api_rate_limit_err ~request_id "FETCH_PULL_REQUEST_REQUESTED_REVIEWS"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "FETCH_PULL_REQUEST_REQUESTED_REVIEWS"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m ->
          m "%s : FETCH_PULL_REQUEST_REQUESTED_REVIEWS : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

(* GitLab has no equivalent of GitHub's [reviewDecision], so there is no verdict
   to report and [require_completed_reviews] keeps using requested reviewers. *)
let fetch_pull_request_review_decision ~request_id:_ _ _ _ = Abbs_fc.return_ok None

let merge_pull_request ~request_id ?(retain_pr_title = false) client pull_request merge_strategy =
  let module Gl =
    Gitlabc_projects_merge_requests.PutApiV4ProjectsIdMergeRequestsMergeRequestIidMerge
  in
  let module Glb = Gitlabc_components_putapiv4projectsidmergerequestsmergerequestiidmerge in
  let module Ms = Terrat_base_repo_config_v1.Automerge.Merge_strategy in
  let is_squash = merge_strategy = Ms.Squash in
  let merge_commit_message = None in
  let merge_when_pipeline_succeeds = None in
  (* GitLab rejects a merge with "SHA must be provided when merging" unless the
     head of the source branch is passed, so automerge failed outright without
     it.  Sending it is also the safer behaviour: GitLab refuses the merge if
     the branch has moved on since, rather than merging something newer than
     what was planned and approved. *)
  let sha = Some (Ref.to_string (Terrat_pull_request.branch_ref pull_request)) in
  let should_remove_source_branch = None in
  let skip_merge_train = None in
  let squash = Some is_squash in
  let squash_commit_message =
    match (retain_pr_title && is_squash, Terrat_pull_request.title pull_request) with
    | true, (Some _ as title) -> title
    | _, _ -> None
  in
  let body =
    {
      Glb.merge_commit_message;
      merge_when_pipeline_succeeds;
      sha;
      should_remove_source_branch;
      skip_merge_train;
      squash;
      squash_commit_message;
    }
  in
  let run =
    let open Abbs_fc.Infix_result_monad in
    call
      client.Client.client
      Gl.(
        make
          ~body
          (Parameters.make
             ~id:(CCInt.to_string @@ Repo.id @@ Terrat_pull_request.repo pull_request)
             ~merge_request_iid:(Terrat_pull_request.id pull_request)))
    >>? fun resp ->
    match Openapi.Response.value resp with
    | `OK _ -> Ok ()
    | #Gl.Responses.t as err -> Error err
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error
      (( `Bad_request json
       | `Unauthorized json
       | `Not_found json
       | `Method_not_allowed json
       | `Conflict json
       | `Unprocessable_entity json ) as err) ->
      Logs.err (fun m -> m "%s : MERGE_PULL_REQUEST : %a" request_id Gl.Responses.pp err);
      Abbs_fc.return_err (`Merge_err (Yojson.Safe.pretty_to_string json))
  | Error (#Gl.Responses.t as err) ->
      Logs.err (fun m -> m "%s : MERGE_PULL_REQUEST : %a" request_id Gl.Responses.pp err);
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "MERGE_PULL_REQUEST"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "MERGE_PULL_REQUEST"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : MERGE_PULL_REQUEST : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let delete_branch ~request_id client repo branch =
  let module Gl = Gitlabc_projects_repository.DeleteApiV4ProjectsIdRepositoryBranchesBranch in
  let run =
    let open Abbs_fc.Infix_result_monad in
    call
      client.Client.client
      Gl.(make (Parameters.make ~id:(CCInt.to_string @@ Repo.id repo) ~branch))
    >>? fun resp ->
    match Openapi.Response.value resp with
    | `No_content -> Ok ()
    | `Not_found -> Error `Not_found
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error (#Gl.Responses.t as err) ->
      Logs.err (fun m -> m "%s : DELETE_BRANCH : %a" request_id Gl.Responses.pp err);
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "DELETE_BRANCH"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "DELETE_BRANCH"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : DELETE_BRANCH : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let fetch_member_of_team ~request_id:_ ~team ~user client =
  let module Glu = Gitlabc_users.GetApiV4Users in
  let module Glg = Gitlabc_groups_members.GetApiV4GroupsIdMembersUserId in
  let run =
    let open Abbs_fc.Infix_result_monad in
    call client.Client.client Glu.(make (Parameters.make ~username:(Some (User.to_string user)) ()))
    >>= fun resp ->
    let module U = Gitlabc_components_api_entities_userbasic in
    match Openapi.Response.value resp with
    | `OK ({ U.id = user_id; _ } :: _) -> (
        let group_id = Uri.pct_encode team in
        call client.Client.client Glg.(make (Parameters.make ~id:group_id ~user_id))
        >>| fun resp ->
        match Openapi.Response.value resp with
        | `OK m -> Some m
        | `Not_found -> None)
    | `OK [] -> Abbs_fc.return_ok None
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error (#Openapic_abb.call_err as err) -> Abbs_fc.return_err err

let is_member_of_team ~request_id ~team ~user _repo client =
  let run =
    let open Abbs_fc.Infix_result_monad in
    fetch_member_of_team ~request_id ~team ~user client >>| fun res -> CCOption.is_some res
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "IS_MEMBER_OF_TEAM"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "IS_MEMBER_OF_TEAM"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : IS_MEMBER_OF_TEAM : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let get_repo_role ~request_id repo user client =
  let module Glu = Gitlabc_users.GetApiV4Users in
  let module Glp = Gitlabc_projects_members.GetApiV4ProjectsIdMembersAllUserId in
  let run =
    let open Abbs_fc.Infix_result_monad in
    call client.Client.client Glu.(make (Parameters.make ~username:(Some (User.to_string user)) ()))
    >>= fun resp ->
    let module U = Gitlabc_components_api_entities_userbasic in
    match Openapi.Response.value resp with
    | `OK ({ U.id = user_id; _ } :: _) -> (
        call
          client.Client.client
          Glp.(make (Parameters.make ~id:(CCInt.to_string @@ Repo.id repo) ~user_id))
        >>| fun resp ->
        let module M = Gitlabc_components_api_entities_member in
        match Openapi.Response.value resp with
        | `OK { M.access_level; _ } ->
            let al =
              match access_level with
              | 0 -> None
              | 5 -> Some "read"
              | 10 -> Some "read"
              | 15 -> Some "read"
              | 20 -> Some "read"
              | 30 -> Some "write"
              | 40 -> Some "maintain"
              | 50 -> Some "maintain"
              | 60 -> Some "admin"
              | _ -> None
            in
            al
        | `Not_found -> None)
    | `OK [] -> Abbs_fc.return_err `Not_found
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error (#Glp.Responses.t as err) ->
      Logs.err (fun m -> m "%s : GET_REPO_ROLE : %a" request_id Glp.Responses.pp err);
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "GET_REPO_ROLE"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "GET_REPO_ROLE"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : GET_REPO_ROLE : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

let get_org_role ~request_id ~org user client =
  let module Glu = Gitlabc_users.GetApiV4Users in
  let module Glg = Gitlabc_groups_members.GetApiV4GroupsIdMembersUserId in
  let run =
    let open Abbs_fc.Infix_result_monad in
    call client.Client.client Glu.(make (Parameters.make ~username:(Some (User.to_string user)) ()))
    >>= fun resp ->
    let module U = Gitlabc_components_api_entities_userbasic in
    match Openapi.Response.value resp with
    | `OK ({ U.id = user_id; _ } :: _) -> (
        let group_id = Uri.pct_encode org in
        call client.Client.client Glg.(make (Parameters.make ~id:group_id ~user_id))
        >>| fun resp ->
        let module M = Gitlabc_components_api_entities_member in
        match Openapi.Response.value resp with
        | `OK { M.access_level; _ } ->
            let role =
              match access_level with
              | 40 | 50 -> Some `Admin
              | n when n > 0 -> Some `User
              | _ -> None
            in
            role
        | `Not_found -> None)
    | `OK [] -> Abbs_fc.return_ok None
  in
  let open Abb.Future.Infix_monad in
  run
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error (#Glg.Responses.t as err) ->
      Logs.err (fun m -> m "%s : GET_ORG_ROLE : %a" request_id Glg.Responses.pp err);
      Abbs_fc.return_err `Error
  | Error `Rate_limit_err -> vcs_api_rate_limit_err ~request_id "GET_ORG_ROLE"
  | Error `Timeout -> vcs_api_timeout_err ~request_id "GET_ORG_ROLE"
  | Error (#Openapic_abb.call_err as err) ->
      Logs.err (fun m -> m "%s : GET_ORG_ROLE : %a" request_id Openapic_abb.pp_call_err err);
      Abbs_fc.return_err `Error

(* Deliberately a constant rather than a lookup.  The only caller is
   [Access_control.is_ci_changed], which asks whether a merge request touches
   the CI configuration so the ci_config_update policy can be applied, and it
   treats [None] as "the CI config did not change".

   Checking the repository for the file would therefore be a bypass: a merge
   request that *adds* .gitlab-ci.yml is exactly the case the policy exists to
   catch, and the file does not yet exist on the branch being compared against,
   so the lookup would return [None] and the policy would not fire.  Returning
   the conventional path unconditionally means the diff is always checked
   against it, which is the safe direction to be wrong in.

   GitLab reads the pipeline definition from .gitlab-ci.yml unless a project
   overrides ci_config_path.  Honouring that override would be a genuine
   improvement, but it must be read from the project settings rather than by
   probing the repository, for the reason above. *)
let find_workflow_file ~request_id:_ _repo _client = Abbs_fc.return_ok (Some ".gitlab-ci.yml")

let find_known_workflow_file ~request_id:_ _client _repo _ref =
  Abbs_fc.return_ok (Some ".gitlab-ci.yml")

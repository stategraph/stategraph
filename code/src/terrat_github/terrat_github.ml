let src = Logs.Src.create "terrat_github"

module Logs = (val Logs.src_log src : Logs.LOG)

let three_minutes = Duration.(to_f (of_min 3))
let installation_expiration_sec = three_minutes

module Workflow = struct
  type t = {
    names : string list;
    path : string;
  }

  let stategraph = { names = [ "Stategraph" ]; path = ".github/workflows/stategraph.yml" }
  let terrateam = { names = [ "Terrateam Workflow" ]; path = ".github/workflows/terrateam.yml" }
  let known = [ stategraph; terrateam ]

  let matches known (_, name, path) =
    CCString.equal path known.path || CCList.mem ~eq:CCString.equal name known.names

  let select ?override_path workflows =
    match override_path with
    | Some override -> CCList.find_opt (fun (_, _, path) -> CCString.equal path override) workflows
    | None -> CCList.find_map (fun known -> CCList.find_opt (matches known) workflows) known
end

module Dispatch_inputs = struct
  type field =
    [ `Dirspaces
    | `Pr_number
    | `Pr_title
    | `Run_kind
    | `Run_type
    ]

  let name = function
    | `Run_kind -> "run-kind"
    | `Run_type -> "run-type"
    | `Pr_number -> "pr-number"
    | `Pr_title -> "pr-title"
    | `Dirspaces -> "dirspaces"

  let of_name = function
    | "run-kind" -> Some `Run_kind
    | "run-type" -> Some `Run_type
    | "pr-number" -> Some `Pr_number
    | "pr-title" -> Some `Pr_title
    | "dirspaces" -> Some `Dirspaces
    | _ -> None

  (* YAML 1.2, which [Jsonu.of_yaml_string] reads, keeps the [on] key a string. *)
  let declared json =
    let member key = function
      | `Assoc fields -> Sln_list.String.assoc_opt key fields
      | _ -> None
    in
    match
      CCOption.flat_map
        (member "inputs")
        (CCOption.flat_map (member "workflow_dispatch") (member "on" json))
    with
    | Some (`Assoc inputs) -> CCList.filter_map (fun (input, _) -> of_name input) inputs
    | Some _ | None -> []

  let dirspaces ?(limit = 3) dirspaces =
    let to_string { Terrat_dirspace.dir; workspace } =
      match workspace with
      | "default" -> dir
      | workspace -> dir ^ ":" ^ workspace
    in
    let shown = CCList.map to_string (CCList.take limit dirspaces) in
    match CCList.length dirspaces - limit with
    | rest when rest > 0 -> CCString.concat ", " shown ^ Printf.sprintf " +%d more" rest
    | _ -> CCString.concat ", " shown
end

module Metrics = struct
  module Pause_histograph = Prmths.Histogram (struct
    (* Ten buckets put the finite top at 51.2s (0.1 * 2^9), which still covers
       [unreadable_wait] (30.0s) in a finite bucket. *)
    let spec = Prmths.Histogram_spec.of_exponential ~start:0.1 ~factor:2.0 ~count:10
  end)

  let namespace = "terrat"
  let subsystem = "github"

  let call_retries_total =
    let help = "Number of retries in a call" in
    Prmths.Counter.v ~help ~namespace ~subsystem "call_retries_total"

  let rate_limit_pause_seconds =
    let help = "Number of seconds a call has spent waiting before dispatch due to the rate limit" in
    Pause_histograph.v ~help ~namespace ~subsystem "rate_limit_pause_seconds"

  (* Operator note: see the release note for the version carrying this series. The GitLab
     client names the same series for a different event (a call timeout), so do not compare
     the two clients on one dashboard. *)
  let rate_limit_err_total =
    let help =
      "Number of calls abandoned because the rate limit wait exceeded the configured ceiling"
    in
    Prmths.Counter.v ~help ~namespace ~subsystem "rate_limit_err_total"

  let fn_call_total =
    let help = "Number of calls of a function" in
    Prmths.Counter.v_label ~label_name:"fn" ~help ~namespace ~subsystem "fn_call_total"
end

type user_err =
  [ Githubc2_abb.call_err
  | `Unauthorized of Githubc2_components.Basic_error.t
  | `Forbidden of Githubc2_components.Basic_error.t
  | `Not_modified
  | `Unauthorized of Githubc2_components.Basic_error.t
  ]
[@@deriving show]

type app_installation_exists_err = [ | Githubc2_abb.call_err ] [@@deriving show]

type get_installation_access_token_err =
  [ Githubc2_abb.call_err
  | `Unauthorized of Githubc2_components.Basic_error.t
  | `Forbidden of Githubc2_components.Basic_error.t
  | `Not_found of Githubc2_components.Basic_error.t
  | `Unprocessable_entity of Githubc2_components.Validation_error.t
  ]
[@@deriving show]

type get_user_installations_err =
  [ Githubc2_abb.call_err
  | `Unauthorized of Githubc2_components.Basic_error.t
  | `Forbidden of Githubc2_components.Basic_error.t
  | `Not_modified
  ]
[@@deriving show]

type get_installation_repos_err =
  [ Githubc2_abb.call_err
  | `Not_modified
  | `Forbidden of Githubc2_components.Basic_error.t
  | `Not_found of Githubc2_components.Basic_error.t
  | `Unauthorized of Githubc2_components.Basic_error.t
  ]
[@@deriving show]

type fetch_file_err =
  [ Githubc2_abb.call_err
  | `Forbidden of Githubc2_components.Basic_error.t
  | `Found
  | `Not_file
  | `Not_modified
  ]
[@@deriving show]

type fetch_directory_err =
  [ Githubc2_abb.call_err
  | `Forbidden of Githubc2_components.Basic_error.t
  | `Found
  | `Not_directory
  | `Not_modified
  ]
[@@deriving show]

type fetch_pull_request_err =
  [ Githubc2_abb.call_err
  | `Not_modified
  | `Not_found of Githubc2_components.Basic_error.t
  | `Not_acceptable of Githubc2_components.Basic_error.t
  | `Internal_server_error of Githubc2_components.Basic_error.t
  | `Service_unavailable of Githubc2_pulls.Get.Responses.Service_unavailable.t
  ]
[@@deriving show]

type fetch_diff_files_err =
  [ Githubc2_abb.call_err
  | `Not_found of Githubc2_components.Basic_error.t
  | `Internal_server_error of Githubc2_components.Basic_error.t
  | `Service_unavailable of Githubc2_repos.Compare_commits.Responses.Service_unavailable.t
  ]
[@@deriving show]

type fetch_repo_err =
  [ Githubc2_abb.call_err
  | `Moved_permanently of Githubc2_repos.Get.Responses.Moved_permanently.t
  | `Forbidden of Githubc2_repos.Get.Responses.Forbidden.t
  | `Not_found of Githubc2_repos.Get.Responses.Not_found.t
  ]
[@@deriving show]

type fetch_branch_err =
  [ Githubc2_abb.call_err
  | `Moved_permanently of Githubc2_repos.Get_branch.Responses.Moved_permanently.t
  | `Not_found of Githubc2_repos.Get_branch.Responses.Not_found.t
  ]
[@@deriving show]

type fetch_branch_commits_err =
  [ Githubc2_abb.call_err
  | `Bad_request of Githubc2_repos.List_commits.Responses.Bad_request.t
  | `Not_found of Githubc2_repos.List_commits.Responses.Not_found.t
  | `Conflict of Githubc2_repos.List_commits.Responses.Conflict.t
  | `Internal_server_error of Githubc2_repos.List_commits.Responses.Internal_server_error.t
  ]
[@@deriving show]

type publish_comment_err =
  [ Githubc2_abb.call_err
  | `Forbidden of Githubc2_components.Basic_error.t
  | `Not_found of Githubc2_components.Basic_error.t
  | `Gone of Githubc2_components.Basic_error.t
  | `Unprocessable_entity of Githubc2_components.Validation_error.t
  ]
[@@deriving show]

type delete_comment_err = Githubc2_abb.call_err [@@deriving show]

type minimize_comment_err =
  [ Githubc2_abb.call_err
  | `Not_found
  ]
[@@deriving show]

type update_comment_err =
  [ Githubc2_abb.call_err
  | `Not_found
  | `Unprocessable_entity of Githubc2_components.Validation_error.t
  ]
[@@deriving show]

type fetch_pull_request_review_decision_err =
  [ Githubc2_abb.call_err
  | `Graphql_err of string list
  | `Not_found
  ]
[@@deriving show]

type publish_reaction_err =
  [ Githubc2_abb.call_err
  | `Unprocessable_entity of Githubc2_components.Validation_error.t
  ]
[@@deriving show]

type get_tree_err =
  [ Githubc2_abb.call_err
  | `Not_found of Githubc2_components.Basic_error.t
  | `Unprocessable_entity of Githubc2_components.Validation_error.t
  | `Conflict of Githubc2_components.Basic_error.t
  ]
[@@deriving show]

type get_team_membership_in_org_err = Githubc2_abb.call_err [@@deriving show]
type get_repo_collaborator_permission_err = Githubc2_abb.call_err [@@deriving show]
type get_org_membership_err = Githubc2_abb.call_err [@@deriving show]
type list_tags_err = Githubc2_abb.call_err [@@deriving show]

type branches_contain_commit_err =
  [ Githubc2_abb.call_err
  | `Graphql_err of string list
  | `Not_found
  ]
[@@deriving show]

(* [id] is the git blob sha, which is the same idea as the id the tree builder script gives, thus
   the two fill the same column. *)
module Tree_entry = struct
  type t = {
    path : string;
    id : string;
  }
  [@@deriving show]
end

let max_get_tree_chunks = 20

(* The client paces itself from the rate-limit headers of its own responses, so no pause
   sleeps here. Each computed pause reports once, through [on_pause]; a pause past the
   configured ceiling also refuses the request with [`Rate_limit_err], which the retry
   in [call] stops on. *)
let create ?io config auth =
  Githubc2_abb.create
    ?io
    ~base_url:(Terrat_config.Github.api_base_url config)
    ~user_agent:"Terrateam"
    ~call_timeout:(Terrat_config.Github.call_timeout config)
    ~max_wait:(Terrat_config.Github.rate_limit_max_wait config)
    ~log_wait_threshold:(Terrat_config.Github.rate_limit_log_wait_threshold config)
    ~on_pause:(fun wait -> Metrics.Pause_histograph.observe Metrics.rate_limit_pause_seconds wait)
    auth

let with_client ?io config auth f =
  let client = create ?io config auth in
  f client

let call ?(tries = 3) t req =
  let open Abb.Future.Infix_monad in
  Abbs_fc.retry
    ~f:(fun () -> Githubc2_abb.call t req)
    ~while_:
      (Abbs_fc.finite_tries tries (function
        (* Must precede the [Error _] arm: [`Rate_limit_err] is a member of
            [Githubc2_abb.call_err], and retrying it would sleep for nothing. *)
        | Error `Rate_limit_err -> false
        | Ok resp -> Openapi.Response.status resp >= 500
        | Error (`Missing_response resp) -> Openapi.Response.status resp >= 500
        | Error _ -> false))
    ~betwixt:
      (Abbs_fc.series ~start:1.5 ~step:(( *. ) 1.5) (fun n _ ->
           Prmths.Counter.inc_one Metrics.call_retries_total;
           Abb.Sys.sleep n))
  >>| function
  | Error `Rate_limit_err as err ->
      Prmths.Counter.inc_one Metrics.rate_limit_err_total;
      err
  | res -> res

let user ~config ~access_token () =
  let open Abbs_fc.Infix_result_monad in
  Prmths.Counter.inc_one (Metrics.fn_call_total "user");
  let client = create config (`Token access_token) in
  call client (Githubc2_users.Get_authenticated.make ())
  >>? fun resp ->
  match Openapi.Response.value resp with
  | `OK user -> Ok user
  | (`Forbidden _ | `Not_modified | `Unauthorized _) as err -> Error err

(* A token that authenticates as the app itself. *)
let app_jwt ~expiration_sec config =
  let open Abb.Future.Infix_monad in
  Abb.Sys.time ()
  >>| fun time ->
  let payload =
    let module P = Jwt.Payload in
    let module C = Jwt.Claim in
    P.empty
    |> P.add_claim C.iss (`String (Terrat_config.Github.app_id config))
    |> P.add_claim C.iat (`Int (Float.to_int (time -. expiration_sec)))
    |> P.add_claim C.exp (`Int (Float.to_int (time +. expiration_sec)))
  in
  let signer = Jwt.Signer.(RS256 (Priv_key.of_priv_key (Terrat_config.Github.app_pem config))) in
  let header = Jwt.Header.create (Jwt.Signer.to_string signer) in
  Jwt.token (Jwt.of_header_and_payload signer header payload)

let get_installation_access_token
    ?(expiration_sec = installation_expiration_sec)
    ?permissions
    config
    installation_id =
  Prmths.Counter.inc_one (Metrics.fn_call_total "get_installation_access_token");
  let open Abb.Future.Infix_monad in
  app_jwt ~expiration_sec config
  >>= fun token ->
  let open Abbs_fc.Infix_result_monad in
  let client = create config (`Bearer token) in
  call
    client
    Githubc2_apps.Create_installation_access_token.(
      make
        ~body:Request_body.(make Primary.(make ~permissions ()))
        (Parameters.make ~installation_id))
  >>? fun resp ->
  match Openapi.Response.value resp with
  | `Created token ->
      let installation_token = Githubc2_components.Installation_token.value token in
      Ok installation_token.Githubc2_components.Installation_token.Primary.token
  | (`Unauthorized _ | `Forbidden _ | `Not_found _ | `Unprocessable_entity _) as err -> Error err

let app_installation_exists config installation_id =
  Prmths.Counter.inc_one (Metrics.fn_call_total "app_installation_exists");
  let open Abb.Future.Infix_monad in
  app_jwt ~expiration_sec:installation_expiration_sec config
  >>= fun token ->
  let open Abbs_fc.Infix_result_monad in
  let client = create config (`Bearer token) in
  call client Githubc2_apps.Get_installation.(make (Parameters.make ~installation_id))
  >>| fun resp ->
  match Openapi.Response.value resp with
  | `OK _ -> true
  | `Not_found _ -> false

let fetch_repo ~owner ~repo client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "fetch_repo");
  let open Abbs_fc.Infix_result_monad in
  call client Githubc2_repos.Get.(make (Parameters.make ~owner ~repo))
  >>? fun resp ->
  match Openapi.Response.value resp with
  | `OK repo -> Ok repo
  | (`Forbidden _ | `Moved_permanently _ | `Not_found _) as err -> Error err

let fetch_branch ~owner ~repo ~branch client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "fetch_branch");
  let open Abbs_fc.Infix_result_monad in
  call client Githubc2_repos.Get_branch.(make (Parameters.make ~branch ~owner ~repo))
  >>? fun resp ->
  match Openapi.Response.value resp with
  | `OK branch -> Ok branch
  | (`Moved_permanently _ | `Not_found _) as err -> Error err

(* 100 is the largest page GitHub gives. One page bounds the cost of the call
   and bounds how far back a lineage test can look. *)
let commits_page_size = 100

let fetch_branch_commits ~owner ~repo ~branch client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "fetch_branch_commits");
  let open Abbs_fc.Infix_result_monad in
  call
    client
    Githubc2_repos.List_commits.(
      make (Parameters.make ~owner ~repo ~sha:(Some branch) ~per_page:commits_page_size ()))
  >>? fun resp ->
  match Openapi.Response.value resp with
  | `OK commits -> Ok commits
  | (`Bad_request _ | `Not_found _ | `Conflict _ | `Internal_server_error _) as err -> Error err

let fetch_file ~owner ~repo ~ref_ ~path client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "fetch_file");
  let open Abbs_fc.Infix_result_monad in
  call
    client
    Githubc2_repos.Get_content.(make (Parameters.make ~owner ~repo ~ref_:(Some ref_) ~path ()))
  >>? fun resp ->
  let module C = Githubc2_repos.Get_content.Responses.OK in
  match Openapi.Response.value resp with
  | `OK (C.Content_file file) -> Ok (Some file)
  | `OK (C.Content_directory _ | C.Content_symlink _ | C.Content_submodule _) -> Error `Not_file
  | `Not_found _ -> Ok None
  | (`Forbidden _ | `Found | `Not_modified) as err -> Error err

let fetch_directory ~owner ~repo ~ref_ ~path client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "fetch_directory");
  let open Abbs_fc.Infix_result_monad in
  call
    client
    Githubc2_repos.Get_content.(make (Parameters.make ~owner ~repo ~ref_:(Some ref_) ~path ()))
  >>? fun resp ->
  let module C = Githubc2_repos.Get_content.Responses.OK in
  match Openapi.Response.value resp with
  | `OK (C.Content_directory directory) -> Ok (Some directory)
  | `OK (C.Content_file _ | C.Content_symlink _ | C.Content_submodule _) -> Error `Not_directory
  | `Not_found _ -> Ok None
  | (`Forbidden _ | `Found | `Not_modified) as err -> Error err

let fetch_pull_request_files ~owner ~repo ~pull_number client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "fetch_pull_request_files");
  Githubc2_abb.collect_all
    client
    Githubc2_pulls.List_files.(make (Parameters.make ~per_page:100 ~owner ~pull_number ~repo ()))

let fetch_diff_files ~owner ~repo ~base_ref ~branch_ref client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "fetch_diff_files");
  Githubc2_abb.fold
    client
    ~init:[]
    ~f:(fun acc resp ->
      let module C = Githubc2_components.Commit_comparison in
      match Openapi.Response.value resp with
      | `OK { C.primary = { C.Primary.files; _ }; _ } ->
          Abbs_fc.return_ok (CCOption.get_or ~default:[] files @ acc)
      | (`Not_found _ | `Internal_server_error _ | `Service_unavailable _) as err ->
          Abbs_fc.return_err err)
    (* GitHub's API takes the pair as one path segment, [base...head]. *)
    Githubc2_repos.Compare_commits.(
      make Parameters.(make ~owner ~repo ~basehead:(base_ref ^ "..." ^ branch_ref) ~per_page:250 ()))

let fetch_pull_request ~owner ~repo ~pull_number client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "fetch_pull_request");
  let open Abbs_fc.Infix_result_monad in
  call client Githubc2_pulls.Get.(make Parameters.(make ~owner ~repo ~pull_number))
  >>? fun resp ->
  match Openapi.Response.value resp with
  | `OK v -> Ok v
  | ( `Not_modified
    | `Not_found _
    | `Not_acceptable _
    | `Internal_server_error _
    | `Service_unavailable _ ) as err -> Error err

let get_user_installations client =
  let open Abbs_fc.Infix_result_monad in
  let module R = Githubc2_apps.List_installations_for_authenticated_user.Responses in
  Prmths.Counter.inc_one (Metrics.fn_call_total "get_user_installations");
  call
    client
    Githubc2_apps.List_installations_for_authenticated_user.(
      make Parameters.(make ~per_page:100 ()))
  >>? fun resp ->
  match Openapi.Response.value resp with
  | `OK R.OK.{ primary = Primary.{ installations; _ }; _ } -> Ok installations
  | (`Forbidden _ | `Not_modified | `Unauthorized _) as err -> Error err

let get_installation_repos client =
  let module R = Githubc2_apps.List_repos_accessible_to_installation.Responses in
  Prmths.Counter.inc_one (Metrics.fn_call_total "get_installation_repos");
  Githubc2_abb.fold
    client
    ~init:[]
    ~f:(fun acc resp ->
      match Openapi.Response.value resp with
      | `OK { R.OK.primary = { R.OK.Primary.repositories; _ }; _ } ->
          Abbs_fc.return_ok (acc @ repositories)
      | (`Forbidden _ | `Not_found _ | `Not_modified | `Unauthorized _) as err ->
          Abbs_fc.return_err err)
    Githubc2_apps.List_repos_accessible_to_installation.(make Parameters.(make ()))

let list_workflows ~owner ~repo client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "list_workflow");
  Githubc2_abb.fold
    client
    ~init:[]
    ~f:(fun acc resp ->
      let module Lrwr = Githubc2_actions.List_repo_workflows.Responses.OK in
      match Openapi.Response.value resp with
      | `OK { Lrwr.primary = { Lrwr.Primary.workflows; _ }; _ } ->
          let module Workflow = Githubc2_components.Workflow in
          let workflows =
            CCList.map
              (fun { Workflow.primary; _ } ->
                let id = primary.Workflow.Primary.id in
                let name = primary.Workflow.Primary.name in
                let path = primary.Workflow.Primary.path in
                (id, name, path))
              workflows
          in
          Abbs_fc.return_ok (workflows @ acc))
    Githubc2_actions.List_repo_workflows.(make (Parameters.make ~per_page:100 ~owner ~repo ()))

let list_tags ~owner ~repo client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "list_tags");
  Githubc2_abb.fold
    client
    ~init:[]
    ~f:(fun acc resp ->
      match Openapi.Response.value resp with
      | `OK tags -> Abbs_fc.return_ok (acc @ tags))
    Githubc2_repos.List_tags.(make (Parameters.make ~owner ~repo ~per_page:100 ()))

let find_known_workflow_file ~owner ~repo ~ref_ client =
  let open Abbs_fc.Infix_result_monad in
  let rec go = function
    | [] -> Abb.Future.return (Ok None)
    | { Workflow.path; _ } :: rest -> (
        fetch_file ~owner ~repo ~ref_ ~path client
        >>= function
        | Some _ -> Abb.Future.return (Ok (Some path))
        | None -> go rest)
  in
  go Workflow.known

let find_workflow_file ~owner ~repo client =
  Abbs_fc.retry
    ~f:(fun () ->
      let open Abbs_fc.Infix_result_monad in
      list_workflows ~owner ~repo client
      >>| fun workflows -> CCOption.map (fun (_, _, path) -> path) (Workflow.select workflows))
    ~while_:
      (Abbs_fc.finite_tries 3 (function
        | Ok (Some _) -> false
        | Ok None -> true
        (* Must precede the catch-all arm: [`Rate_limit_err] is a member of
           [Githubc2_abb.call_err], and retrying it would sleep for nothing. *)
        | Error `Rate_limit_err -> false
        | _ -> true))
    ~betwixt:
      (Abbs_fc.series ~start:1.5 ~step:(( *. ) 1.5) (fun n _ ->
           Prmths.Counter.inc_one Metrics.call_retries_total;
           Abb.Sys.sleep n))

let load_workflow ?override_path ~owner ~repo client =
  Abbs_fc.retry
    ~f:(fun () ->
      let open Abbs_fc.Infix_result_monad in
      list_workflows ~owner ~repo client
      >>| fun workflows ->
      CCOption.map (fun (id, _, path) -> (id, path)) (Workflow.select ?override_path workflows))
    ~while_:
      (Abbs_fc.finite_tries 3 (function
        | Ok (Some _) -> false
        | Ok None -> true
        (* Must precede the catch-all arm: [`Rate_limit_err] is a member of
           [Githubc2_abb.call_err], and retrying it would sleep for nothing. *)
        | Error `Rate_limit_err -> false
        | _ -> true))
    ~betwixt:
      (Abbs_fc.series ~start:1.5 ~step:(( *. ) 1.5) (fun n _ ->
           Prmths.Counter.inc_one Metrics.call_retries_total;
           Abb.Sys.sleep n))

let publish_comment ~owner ~repo ~pull_number ~body client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "publish_comment");
  let open Abbs_fc.Infix_result_monad in
  call
    client
    Githubc2_issues.Create_comment.(
      make
        ~body:Request_body.(make Primary.{ body })
        Parameters.(make ~issue_number:pull_number ~owner ~repo))
  >>? fun resp ->
  match Openapi.Response.value resp with
  | `Created c ->
      let module P = Githubc2_components.Issue_comment.Primary in
      let cm = Githubc2_components.Issue_comment.value c in
      let id = CCInt64.to_int cm.P.id in
      Ok id
  | (`Forbidden _ | `Not_found _ | `Gone _ | `Unprocessable_entity _) as err -> Error err

let delete_comment ~owner ~repo ~comment_id client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "delete_comment");
  let open Abb.Future.Infix_monad in
  call
    client
    Githubc2_issues.Delete_comment.(
      make Parameters.(make ~comment_id:(CCInt64.of_int comment_id) ~owner ~repo))
  >>= function
  | Ok resp -> (
      match Openapi.Response.value resp with
      | `No_content -> Abbs_fc.return_ok ())
  | Error _err ->
      (* TODO #561: Handle this properly later *)
      Abbs_fc.return_ok ()

let minimize_comment ~owner ~repo ~comment_id client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "minimize_comment");
  let module C = Githubc2_components.Issue_comment in
  let open Abbs_fc.Infix_result_monad in
  let module Body = struct
    type t = { query : string } [@@deriving to_yojson]
  end in
  let create_minimize_request url node_id =
    let content =
      Printf.sprintf
        {|
        mutation MinCom {
            minimizeComment(input: {subjectId: "%s", classifier: OUTDATED}) {
                clientMutationId,
                minimizedComment {
                isMinimized
                }
            }
        }
      |}
    in
    let body = { Body.query = content node_id } in
    Openapi.Request.make
      ~body:(Body.to_yojson body)
      ~headers:[]
      ~url_params:[]
      ~query_params:[]
      ~url
      ~responses:[ ("200", fun _ -> Ok `OK); ("404", fun _ -> Ok `Not_found) ]
      `Post
  in
  call
    client
    Githubc2_issues.Get_comment.(
      make Parameters.(make ~comment_id:(CCInt64.of_int comment_id) ~owner ~repo))
  >>= fun resp ->
  match Openapi.Response.value resp with
  | `OK { C.primary = { C.Primary.node_id; _ }; _ } -> (
      let url = "/graphql" in
      let request = create_minimize_request url node_id in
      call client request
      >>= fun resp ->
      match Openapi.Response.value resp with
      | `OK -> Abbs_fc.return_ok ()
      | `Not_found -> (
          let url = "/api/graphql" in
          let request = create_minimize_request url node_id in
          call client request
          >>? fun resp ->
          match Openapi.Response.value resp with
          | `OK -> Ok ()
          | `Not_found -> Error `Not_found))
  | `Not_found _ -> Abbs_fc.return_err `Not_found

let update_comment ~owner ~repo ~comment_id ~body client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "update_comment");
  let open Abb.Future.Infix_monad in
  call
    client
    Githubc2_issues.Update_comment.(
      make
        ~body:Request_body.(make Primary.{ body })
        Parameters.(make ~comment_id:(CCInt64.of_int comment_id) ~owner ~repo))
  >>= function
  | Ok resp -> (
      match Openapi.Response.value resp with
      | `OK _ -> Abbs_fc.return_ok ()
      | `Unprocessable_entity _ as err -> Abbs_fc.return_err err)
  | Error (`Missing_response resp) when Openapi.Response.status resp = 404 ->
      (* A comment that has been deleted by the user comes back as a 404, which
         the generated client does not have a response for, so detect that case
         here. *)
      Abbs_fc.return_err `Not_found
  | Error (#Githubc2_abb.call_err as err) -> Abbs_fc.return_err err

(* The [data] of the answer to a GraphQL query.  A GraphQL error comes back as a 200 with an [errors]
   array, so it has to be pulled apart rather than relying on the status code. *)
let graphql ~query ~variables ~of_yojson client =
  let open Abbs_fc.Infix_result_monad in
  let module Resp = struct
    module Err = struct
      type t = { message : string } [@@deriving of_yojson { strict = false }]
    end

    type t = {
      data : Yojson.Safe.t; [@default `Null]
      errors : Err.t list option; [@default None]
    }
    [@@deriving of_yojson { strict = false }]
  end in
  let of_yojson json =
    CCResult.flat_map
      (function
        | { Resp.errors = Some (_ :: _ as errs); _ } ->
            Ok (Error (`Graphql_err (CCList.map (fun { Resp.Err.message } -> message) errs)))
        | { Resp.data = `Null; _ } -> Ok (Error `Not_found)
        | { Resp.data; _ } -> CCResult.map CCResult.return (of_yojson data))
      (Resp.of_yojson json)
  in
  let request url =
    Openapi.Request.make
      ~body:(`Assoc [ ("query", `String query); ("variables", `Assoc variables) ])
      ~headers:[]
      ~url_params:[]
      ~query_params:[]
      ~url
      ~responses:
        [
          ("200", Openapi.of_json_body (fun r -> `OK r) of_yojson); ("404", fun _ -> Ok `Not_found);
        ]
      `Post
  in
  call client (request "/graphql")
  >>= fun resp ->
  match Openapi.Response.value resp with
  | `OK data -> Abb.Future.return data
  | `Not_found -> (
      call client (request "/api/graphql")
      >>= fun resp ->
      match Openapi.Response.value resp with
      | `OK data -> Abb.Future.return data
      | `Not_found -> Abbs_fc.return_err `Not_found)

(* [reviewDecision] is GitHub's own verdict on whether the pull request
   satisfies the target branch's required-review rule, including CODEOWNERS
   matching.  There is no REST equivalent, so this has to go through GraphQL.
   The value is [null] when the branch has no rule requiring reviews at all,
   which is why the result is an option. *)
let fetch_pull_request_review_decision ~owner ~repo ~pull_number client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "fetch_pull_request_review_decision");
  let open Abbs_fc.Infix_result_monad in
  let module Data = struct
    module Pull_request = struct
      type t = { review_decision : string option [@key "reviewDecision"] [@default None] }
      [@@deriving of_yojson { strict = false }]
    end

    module Repository = struct
      type t = { pull_request : Pull_request.t option [@key "pullRequest"] [@default None] }
      [@@deriving of_yojson { strict = false }]
    end

    type t = { repository : Repository.t option [@default None] }
    [@@deriving of_yojson { strict = false }]
  end in
  graphql
    ~query:
      {|
        query($owner: String!, $repo: String!, $pull_number: Int!) {
            repository(owner: $owner, name: $repo) {
                pullRequest(number: $pull_number) {
                reviewDecision
                }
            }
        }
      |}
    ~variables:
      [ ("owner", `String owner); ("repo", `String repo); ("pull_number", `Int pull_number) ]
    ~of_yojson:Data.of_yojson
    client
  >>? function
  | {
      Data.repository =
        Some { Data.Repository.pull_request = Some { Data.Pull_request.review_decision } };
    } -> Ok review_decision
  | { Data.repository = Some { Data.Repository.pull_request = None } | None } -> Error `Not_found

(* A comparison with a commit that the repository does not have answers a GraphQL error that names no
   cause, thus the commit is looked up first. *)
let branches_contain_commit ~owner ~repo ~commit_sha client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "branches_contain_commit");
  let open Abbs_fc.Infix_result_monad in
  let module Lookup = struct
    module Repository = struct
      type t = { object_ : Yojson.Safe.t [@key "object"] } [@@deriving of_yojson { strict = false }]
    end

    type t = { repository : Repository.t option [@default None] }
    [@@deriving of_yojson { strict = false }]
  end in
  let module Compare = struct
    module Status = struct
      type t =
        | Ahead
        | Behind
        | Diverged
        | Identical

      let of_yojson = function
        | `String "AHEAD" -> Ok Ahead
        | `String "BEHIND" -> Ok Behind
        | `String "DIVERGED" -> Ok Diverged
        | `String "IDENTICAL" -> Ok Identical
        | json -> Error ("ComparisonStatus: " ^ Yojson.Safe.to_string json)
    end

    module Comparison = struct
      type t = { status : Status.t } [@@deriving of_yojson { strict = false }]
    end

    module Ref = struct
      type t = { compare : Comparison.t } [@@deriving of_yojson { strict = false }]
    end

    module Page_info = struct
      type t = {
        has_next_page : bool; [@key "hasNextPage"]
        end_cursor : string option; [@key "endCursor"] [@default None]
      }
      [@@deriving of_yojson { strict = false }]
    end

    module Refs = struct
      type t = {
        nodes : Ref.t list;
        page_info : Page_info.t; [@key "pageInfo"]
      }
      [@@deriving of_yojson { strict = false }]
    end

    module Repository = struct
      type t = { refs : Refs.t } [@@deriving of_yojson { strict = false }]
    end

    type t = { repository : Repository.t option [@default None] }
    [@@deriving of_yojson { strict = false }]
  end in
  let variables =
    [ ("owner", `String owner); ("repo", `String repo); ("commit_sha", `String commit_sha) ]
  in
  (* The comparison is of the commit against the branch: the branch contains a commit that is behind
     it. *)
  let contains { Compare.Ref.compare = { Compare.Comparison.status } } =
    match status with
    | Compare.Status.Behind | Compare.Status.Identical -> true
    | Compare.Status.Ahead | Compare.Status.Diverged -> false
  in
  let rec compare_pages after =
    graphql
      ~query:
        {|
          query($owner: String!, $repo: String!, $commit_sha: String!, $after: String) {
              repository(owner: $owner, name: $repo) {
                  refs(first: 100, after: $after, refPrefix: "refs/heads/") {
                      nodes { compare(headRef: $commit_sha) { status } }
                      pageInfo { hasNextPage endCursor }
                  }
              }
          }
        |}
      ~variables:
        (("after", CCOption.map_or ~default:`Null (fun after -> `String after) after) :: variables)
      ~of_yojson:Compare.of_yojson
      client
    >>= function
    | { Compare.repository = None } -> Abbs_fc.return_err `Not_found
    | { Compare.repository = Some { Compare.Repository.refs = { Compare.Refs.nodes; page_info } } }
      -> (
        match page_info with
        | _ when CCList.exists contains nodes -> Abbs_fc.return_ok true
        | { Compare.Page_info.has_next_page = false; end_cursor = _ } -> Abbs_fc.return_ok false
        | { Compare.Page_info.has_next_page = true; end_cursor = Some _ as after } ->
            compare_pages after
        | { Compare.Page_info.has_next_page = true; end_cursor = None } ->
            Abbs_fc.return_err (`Graphql_err [ "refs: a next page without a cursor" ]))
  in
  graphql
    ~query:
      {|
        query($owner: String!, $repo: String!, $commit_sha: GitObjectID!) {
            repository(owner: $owner, name: $repo) {
                object(oid: $commit_sha) { __typename }
            }
        }
      |}
    ~variables
    ~of_yojson:Lookup.of_yojson
    client
  >>= function
  | { Lookup.repository = None } -> Abbs_fc.return_err `Not_found
  | { Lookup.repository = Some { Lookup.Repository.object_ = `Null } } -> Abbs_fc.return_ok false
  | { Lookup.repository = Some { Lookup.Repository.object_ = _ } } -> compare_pages None

let react_to_comment ?(content = `Rocket) ~owner ~repo ~comment_id client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "react_to_comment");
  let open Abbs_fc.Infix_result_monad in
  call
    client
    Githubc2_reactions.Create_for_issue_comment.(
      make
        ~body:Request_body.(make Primary.(make ~content))
        Parameters.(make ~comment_id:(CCInt64.of_int comment_id) ~owner ~repo))
  >>? fun resp ->
  match Openapi.Response.value resp with
  | `OK _ | `Created _ -> Ok ()
  | `Unprocessable_entity _ as err -> Error err

(* The tree of a directory comes back with the paths of that directory only, thus the caller must
   put the path of the directory in front of each one. *)
let prefix_entries path entries =
  CCList.map
    (fun { Tree_entry.path = p; id } -> { Tree_entry.path = Filename.concat path p; id })
    entries

let rec get_tree ~owner ~repo ~sha client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "get_tree");
  let open Abbs_fc.Infix_result_monad in
  call
    client
    Githubc2_git.Get_tree.(
      make Parameters.(make ~recursive:(Some "true") ~owner ~repo ~tree_sha:sha ()))
  >>= fun resp ->
  match Openapi.Response.value resp with
  | `OK tree when Githubc2_components_git_tree.(tree.primary.Primary.truncated) -> (
      call client Githubc2_git.Get_tree.(make Parameters.(make ~owner ~repo ~tree_sha:sha ()))
      >>= fun resp ->
      match Openapi.Response.value resp with
      | `OK tree -> (
          let open Abb.Future.Infix_monad in
          (* In the case that the response is truncated, we need to preform
             the recursive calls ourselves.  We will do that in parallel, with
             maximum number of concurrent lookups per level being
             [max_get_tree_chunks]. *)
          let num_items = CCList.length Githubc2_components_git_tree.(tree.primary.Primary.tree) in
          let num_per_chunk =
            match num_items / max_get_tree_chunks with
            | 0 -> num_items
            | n -> n
          in
          let items =
            CCList.chunks num_per_chunk Githubc2_components_git_tree.(tree.primary.Primary.tree)
          in
          (* These branches share one client, so they interleave the pacing cell read and record. *)
          Abbs_fc.List.map_par
            ~f:(fun items ->
              let open Abbs_fc.Infix_result_monad in
              Abbs_fc.List_result.fold_left
                ~init:[]
                ~f:(fun files item ->
                  let module Items = Githubc2_components_git_tree.Primary.Tree.Items in
                  match item.Items.primary.Items.Primary.type_ with
                  | "tree" ->
                      get_tree ~owner ~repo ~sha:item.Items.primary.Items.Primary.sha client
                      >>| fun fs -> files @ prefix_entries item.Items.primary.Items.Primary.path fs
                  | "blob" ->
                      Abbs_fc.return_ok
                        ({
                           Tree_entry.path = item.Items.primary.Items.Primary.path;
                           id = item.Items.primary.Items.Primary.sha;
                         }
                        :: files)
                  | typ ->
                      Logs.err (fun m -> m "GET_TREE : UNKNOWN_TYPE : %s" typ);
                      Abbs_fc.return_ok files)
                items)
            items
          >>= fun res ->
          match CCResult.flatten_l res with
          | Ok files -> Abbs_fc.return_ok (CCList.flatten files)
          | Error _ as err -> Abb.Future.return err)
      | `Not_found _ as err -> Abbs_fc.return_err err
      | (`Unprocessable_entity _ | `Conflict _) as err -> Abbs_fc.return_err err)
  | `OK tree ->
      let tree = Githubc2_components_git_tree.(tree.primary.Primary.tree) in
      let files =
        tree
        |> CCList.filter_map (fun item ->
            let module Items = Githubc2_components_git_tree.Primary.Tree.Items in
            match item.Items.primary.Items.Primary.type_ with
            | "blob" ->
                Some
                  {
                    Tree_entry.path = item.Items.primary.Items.Primary.path;
                    id = item.Items.primary.Items.Primary.sha;
                  }
            | _ -> None)
      in
      Abbs_fc.return_ok files
  | `Not_found _ as err -> Abbs_fc.return_err err
  | (`Unprocessable_entity _ | `Conflict _) as err -> Abbs_fc.return_err err

let get_team_membership_in_org ~org ~team ~user client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "get_team_membership_in_org");
  let open Abbs_fc.Infix_result_monad in
  let module Team = Githubc2_components.Team_membership in
  call
    client
    Githubc2_teams.Get_membership_for_user_in_org.(
      make Parameters.(make ~org ~team_slug:team ~username:user))
  >>| fun resp ->
  match Openapi.Response.value resp with
  | `Not_found -> false
  | `OK Team.{ primary = Primary.{ state; _ }; _ } -> state = `Active

let get_repo_collaborator_permission ~org ~repo ~user client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "get_repo_collaborator_permission");
  let open Abbs_fc.Infix_result_monad in
  let module Permission = Githubc2_components.Repository_collaborator_permission in
  call
    client
    Githubc2_repos.Get_collaborator_permission_level.(
      make Parameters.(make ~owner:org ~repo ~username:user))
  >>| fun resp ->
  match Openapi.Response.value resp with
  | `Not_found _ -> None
  | `OK Permission.{ primary = Primary.{ role_name; _ }; _ } -> Some role_name

let get_org_membership ~org ~user client =
  Prmths.Counter.inc_one (Metrics.fn_call_total "get_org_membership");
  let open Abbs_fc.Infix_result_monad in
  let module Membership = Githubc2_components.Org_membership in
  call client Githubc2_orgs.Get_membership_for_user.(make Parameters.(make ~org ~username:user))
  >>| fun resp ->
  match Openapi.Response.value resp with
  | `Not_found _ -> None
  | `Forbidden _ -> None
  | `OK Membership.{ primary = Primary.{ role; state; _ }; _ } ->
      if state = `Active then Some (if role = `Admin then `Admin else `User) else None

module Commit_status = struct
  type create_err = Githubc2_abb.call_err [@@deriving show]

  type list_err =
    [ Githubc2_abb.call_err
    | `Error
    | `Moved_permanently of Githubc2_components.Basic_error.t
    ]
  [@@deriving show]

  module Create = struct
    module T = struct
      type t = {
        target_url : string option;
        description : string option;
        context : string option;
        state : Githubc2_repos.Create_commit_status.Request_body.Primary.State.t;
      }
      [@@deriving show]

      let make ?target_url ?description ?context ~state () =
        { target_url; description; context; state }
    end

    type t = T.t list
  end

  let create ~owner ~repo ~sha ~creates client =
    let max_parallel = 10 in
    let open Abb.Future.Infix_monad in
    (* These branches share one client, so they interleave the pacing cell read and record. *)
    Abbs_fc.List.map_par
      ~f:(fun creates ->
        Abbs_fc.List_result.iter
          ~f:(fun Create.T.{ target_url; description; context; state } ->
            Prmths.Counter.inc_one (Metrics.fn_call_total "commit_status_create");
            let open Abbs_fc.Infix_result_monad in
            call
              client
              Githubc2_repos.Create_commit_status.(
                make
                  ~body:
                    Request_body.(make Primary.(make ?context ~description ~state ~target_url ()))
                  Parameters.(make ~owner ~repo ~sha))
            >>| fun _ -> ())
          creates)
      (CCList.chunks (CCInt.max 1 (CCList.length creates / max_parallel)) creates)
    >>= fun res ->
    match CCResult.flatten_l res with
    | Ok _ -> Abbs_fc.return_ok ()
    | Error _ as err -> Abb.Future.return err

  let list ~owner ~repo ~sha client =
    Prmths.Counter.inc_one (Metrics.fn_call_total "commit_status_list");
    let open Abb.Future.Infix_monad in
    Abbs_fc.retry
      ~f:(fun () ->
        Githubc2_abb.collect_all
          client
          Githubc2_repos.List_commit_statuses_for_ref.(
            make Parameters.(make ~per_page:100 ~owner ~repo ~ref_:sha ())))
      ~while_:
        (Abbs_fc.finite_tries 3 (function
          (* Must precede the catch-all arm: [`Rate_limit_err] is a member of
             [Githubc2_abb.call_err], and retrying it would sleep for nothing. *)
          | Error `Rate_limit_err -> false
          | Ok _ -> false
          | _ -> true))
      ~betwixt:
        (Abbs_fc.series ~start:1.5 ~step:(( *. ) 1.5) (fun n _ ->
             Prmths.Counter.inc_one Metrics.call_retries_total;
             Abb.Sys.sleep n))
    >>= function
    | Ok _ as ret -> Abb.Future.return ret
    | Error #list_err as err -> Abb.Future.return err
end

module Status_check = struct
  type list_err = Githubc2_abb.call_err [@@deriving show]

  let list ~owner ~repo ~ref_ client =
    Prmths.Counter.inc_one (Metrics.fn_call_total "status_check_list");
    let open Abb.Future.Infix_monad in
    call
      client
      Githubc2_checks.List_for_ref.(make Parameters.(make ~per_page:100 ~owner ~repo ~ref_ ()))
    >>= function
    | Ok resp ->
        let module OK = Githubc2_checks.List_for_ref.Responses.OK in
        let (`OK OK.{ primary = Primary.{ check_runs; _ }; _ }) = Openapi.Response.value resp in
        Abbs_fc.return_ok check_runs
    | Error _ as err -> Abb.Future.return err
end

module Pull_request_reviews = struct
  type list_err =
    [ `Error
    | Githubc2_abb.call_err
    ]
  [@@deriving show]

  let list ~owner ~repo ~pull_number client =
    Prmths.Counter.inc_one (Metrics.fn_call_total "pull_request_reviews_list");
    Githubc2_abb.collect_all
      client
      Githubc2_pulls.List_reviews.(
        make Parameters.(make ~per_page:100 ~owner ~repo ~pull_number ()))
end

module Oauth = struct
  module Http = Abb_curl.Make (Abb)

  type authorize_err =
    [ `Authorize_err of string
    | Http.request_err
    ]
  [@@deriving show]

  type refresh_err =
    [ `Refresh_err of string
    | `Bad_refresh_token
    | Http.request_err
    ]
  [@@deriving show]

  module Response = struct
    type t = {
      access_token : string;
      scope : string;
      token_type : string;
      refresh_token : string option; [@default None]
      refresh_token_expires_in : int option; [@default None]
      expires_in : int option; [@default None]
    }
    [@@deriving of_yojson { strict = false }, show]
  end

  module Response_err = struct
    type t = {
      error : string;
      error_description : string;
    }
    [@@deriving of_yojson { strict = false }, show]
  end

  let authorize ~config code =
    let open Abb.Future.Infix_monad in
    let headers =
      Http.Headers.of_list
        [
          ("user-agent", "Terrateam");
          ("content-type", "application/json");
          ("accept", "application/vnd.github.v3+json");
        ]
    in
    let uri =
      Uri.of_string
        (Printf.sprintf
           "%s/login/oauth/access_token"
           (Uri.to_string (Terrat_config.Github.web_base_url config)))
    in
    let body =
      Yojson.Safe.to_string
        (`Assoc
           [
             ("client_id", `String (Terrat_config.Github.app_client_id config));
             ("client_secret", `String (Terrat_config.Github.app_client_secret config));
             ("code", `String code);
           ])
    in
    Http.post ~headers ~body uri
    >>| function
    | Ok (resp, body) when Http.Status.is_success (Http.Response.status resp) -> (
        match Response.of_yojson (Yojson.Safe.from_string body) with
        | Ok value -> Ok value
        | Error _ -> Error (`Authorize_err body))
    | Ok (_resp, body) -> Error (`Authorize_err body)
    | Error err -> Error err

  let refresh ~config refresh_token =
    let open Abb.Future.Infix_monad in
    let headers =
      Http.Headers.of_list
        [
          ("user-agent", "Terrateam");
          ("accept", "application/json");
          ("content-type", "application/json");
        ]
    in
    let uri =
      Uri.of_string
        (Printf.sprintf
           "%s/login/oauth/access_token"
           (Uri.to_string (Terrat_config.Github.web_base_url config)))
    in
    let body =
      Yojson.Safe.to_string
        (`Assoc
           [
             ("client_id", `String (Terrat_config.Github.app_client_id config));
             ("client_secret", `String (Terrat_config.Github.app_client_secret config));
             ("grant_type", `String "refresh_token");
             ("refresh_token", `String refresh_token);
           ])
    in
    Http.post ~headers ~body uri
    >>| function
    | Ok (resp, body) when Http.Status.is_success (Http.Response.status resp) -> (
        match Response.of_yojson (Yojson.Safe.from_string body) with
        | Ok value -> Ok value
        | Error _ -> (
            match Response_err.of_yojson (Yojson.Safe.from_string body) with
            | Ok { Response_err.error = "bad_refresh_token"; _ } -> Error `Bad_refresh_token
            | _ -> Error (`Refresh_err body)))
    | Ok (_resp, body) -> Error (`Refresh_err body)
    | Error err -> Error err
end

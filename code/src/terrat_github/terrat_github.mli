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

module Commit_status : sig
  type create_err = Githubc2_abb.call_err [@@deriving show]

  type list_err =
    [ Githubc2_abb.call_err
    | `Error
    | `Moved_permanently of Githubc2_components.Basic_error.t
    ]
  [@@deriving show]

  module Create : sig
    module T : sig
      type t [@@deriving show]

      val make :
        ?target_url:string ->
        ?description:string ->
        ?context:string ->
        state:Githubc2_repos.Create_commit_status.Request_body.Primary.State.t ->
        unit ->
        t
    end

    type t = T.t list
  end

  val create :
    owner:string ->
    repo:string ->
    sha:string ->
    creates:Create.t ->
    Githubc2_abb.t ->
    (unit, [> create_err ]) result Abb.Future.t

  val list :
    owner:string ->
    repo:string ->
    sha:string ->
    Githubc2_abb.t ->
    (Githubc2_components.Status.t list, [> list_err ]) result Abb.Future.t
end

module Status_check : sig
  type list_err = Githubc2_abb.call_err [@@deriving show]

  val list :
    owner:string ->
    repo:string ->
    ref_:string ->
    Githubc2_abb.t ->
    (Githubc2_components.Check_run.t list, [> list_err ]) result Abb.Future.t
end

module Pull_request_reviews : sig
  type list_err =
    [ `Error
    | Githubc2_abb.call_err
    ]
  [@@deriving show]

  val list :
    owner:string ->
    repo:string ->
    pull_number:int ->
    Githubc2_abb.t ->
    (Githubc2_components.Pull_request_review.t list, [> list_err ]) result Abb.Future.t
end

(** [create config auth] builds a GitHub client from the settings in [config]. A supplied [io] is
    forwarded unchanged; a cached IO from {!Githubc2_abb.make_io} binds one installation at
    construction. An omitted [io] creates the uncached transport, which revalidates nothing. See
    [Openapic.Make.create] for the rule that the client applies when [io] is omitted. *)
val create :
  ?io:Githubc2_abb.Transport.t ->
  Terrat_config.Github.t ->
  Githubc2_abb.Authorization.t ->
  Githubc2_abb.t

(** [with_client config auth f] builds a client with [create] and applies [f] to it. A supplied [io]
    is forwarded unchanged to [create]; a cached IO from {!Githubc2_abb.make_io} binds one
    installation at construction. An omitted [io] creates the uncached transport, which revalidates
    nothing. See [Openapic.Make.create] for the rule that [create] applies when [io] is omitted. *)
val with_client :
  ?io:Githubc2_abb.Transport.t ->
  Terrat_config.Github.t ->
  Githubc2_abb.Authorization.t ->
  (Githubc2_abb.t -> 'a Abb.Future.t) ->
  'a Abb.Future.t

(** Perform a call. A response that reports a server fault (a 5xx status, or a [Missing_response]
    whose status is 5xx) is tried again up to [tries] times, waiting 1.5, 3.0 then 4.5 seconds
    between attempts. A rate-limit refusal is never retried: the client computed a pause beyond its
    ceiling and gave up on purpose without sleeping, so another attempt would only wait again.
    [`Rate_limit_err] means exactly that. *)
val call :
  ?tries:int ->
  Githubc2_abb.t ->
  'a Openapi.Request.t ->
  ('a Openapi.Response.t, [> Githubc2_abb.call_err ]) result Abb.Future.t

val user :
  config:Terrat_config.Github.t ->
  access_token:string ->
  unit ->
  (Githubc2_users.Get_authenticated.Responses.OK.t, [> user_err ]) result Abb.Future.t

val get_installation_access_token :
  ?expiration_sec:float ->
  ?permissions:Githubc2_components.App_permissions.t ->
  Terrat_config.Github.t ->
  int ->
  (string, [> get_installation_access_token_err ]) result Abb.Future.t

(** [app_installation_exists config installation_id] asks GitHub, as the app, for the installation:
    [true] when GitHub has it, [false] when GitHub answers 404. *)
val app_installation_exists :
  Terrat_config.Github.t -> int -> (bool, [> app_installation_exists_err ]) result Abb.Future.t

val fetch_repo :
  owner:string ->
  repo:string ->
  Githubc2_abb.t ->
  (Githubc2_components.Full_repository.t, [> fetch_repo_err ]) result Abb.Future.t

val fetch_branch :
  owner:string ->
  repo:string ->
  branch:string ->
  Githubc2_abb.t ->
  (Githubc2_components.Branch_with_protection.t, [> fetch_branch_err ]) result Abb.Future.t

(** The newest commits of [branch], newest first, at most one page. The page is what bounds how far
    back a caller can test a lineage. *)
val fetch_branch_commits :
  owner:string ->
  repo:string ->
  branch:string ->
  Githubc2_abb.t ->
  (Githubc2_components.Commit.t list, [> fetch_branch_commits_err ]) result Abb.Future.t

val fetch_file :
  owner:string ->
  repo:string ->
  ref_:string ->
  path:string ->
  Githubc2_abb.t ->
  (Githubc2_components.Content_file.t option, [> fetch_file_err ]) result Abb.Future.t

val fetch_directory :
  owner:string ->
  repo:string ->
  ref_:string ->
  path:string ->
  Githubc2_abb.t ->
  (Githubc2_components.Content_directory.t option, [> fetch_directory_err ]) result Abb.Future.t

val fetch_pull_request_files :
  owner:string ->
  repo:string ->
  pull_number:int ->
  Githubc2_abb.t ->
  (Githubc2_components.Diff_entry.t list, [> Githubc2_abb.call_err | `Error ]) result Abb.Future.t

val fetch_pull_request :
  owner:string ->
  repo:string ->
  pull_number:int ->
  Githubc2_abb.t ->
  (Githubc2_components.Pull_request.t, [> fetch_pull_request_err ]) result Abb.Future.t

val fetch_diff_files :
  owner:string ->
  repo:string ->
  base_ref:string ->
  branch_ref:string ->
  Githubc2_abb.t ->
  (Githubc2_components.Diff_entry.t list, [> fetch_diff_files_err | `Error ]) result Abb.Future.t

val get_user_installations :
  Githubc2_abb.t ->
  (Githubc2_components.Installation.t list, [> get_user_installations_err ]) result Abb.Future.t

val get_installation_repos :
  Githubc2_abb.t ->
  (Githubc2_components.Repository.t list, [> get_installation_repos_err ]) result Abb.Future.t

(** The workflow files the engine dispatches, in preference order. A workflow matches by its path or
    by one of [names]. *)
module Workflow : sig
  type t = {
    names : string list;
    path : string;
  }

  val stategraph : t
  val terrateam : t
  val known : t list

  (** The first workflow, by [known] order, that matches. With [override_path], the workflow at that
      path alone. *)
  val select : ?override_path:string -> ('a * string * string) list -> ('a * string * string) option
end

(** The optional inputs of a dispatch, which a workflow uses in its [run-name] to say what a run
    does. GitHub refuses a dispatch that carries an input the workflow does not declare, thus a
    field goes out only when the workflow declares it. *)
module Dispatch_inputs : sig
  type field =
    [ `Dirspaces
    | `Pr_number
    | `Pr_title
    | `Run_kind
    | `Run_type
    ]

  (** The input name of [field]. *)
  val name : field -> string

  (** The fields a workflow file, decoded from YAML, declares under [on.workflow_dispatch.inputs].
      Empty when it declares none of them. *)
  val declared : Yojson.Safe.t -> field list

  (** The [dirspaces] value: each directory, with [:workspace] after it when the workspace is not
      [default], joined by [", "]. Past [limit] dirspaces the rest is counted as [" +N more"]. *)
  val dirspaces : ?limit:int -> Terrat_dirspace.t list -> string
end

(** The path of the first [Workflow.known] file present on [ref_], fetched in [known] order. *)
val find_known_workflow_file :
  owner:string ->
  repo:string ->
  ref_:string ->
  Githubc2_abb.t ->
  (string option, [> fetch_file_err ]) result Abb.Future.t

val find_workflow_file :
  owner:string ->
  repo:string ->
  Githubc2_abb.t ->
  (string option, [> get_installation_access_token_err ]) result Abb.Future.t

(** The id and the path of the workflow the engine dispatches. *)
val load_workflow :
  ?override_path:string ->
  owner:string ->
  repo:string ->
  Githubc2_abb.t ->
  ((int * string) option, [> get_installation_access_token_err ]) result Abb.Future.t

val list_workflows :
  owner:string ->
  repo:string ->
  Githubc2_abb.t ->
  ((int * string * string) list, [> get_installation_access_token_err ]) result Abb.Future.t

(** Every tag of the repository [owner/repo], over all pages, in the order GitHub lists them. *)
val list_tags :
  owner:string ->
  repo:string ->
  Githubc2_abb.t ->
  (Githubc2_components.Tag.t list, [> list_tags_err ]) result Abb.Future.t

(** Whether a branch of the repository [owner/repo] contains the commit [commit_sha]. [false] also
    when the repository has no such commit. One call looks the commit up, and one call compares it
    with each 100 branches, until a branch contains it. *)
val branches_contain_commit :
  owner:string ->
  repo:string ->
  commit_sha:string ->
  Githubc2_abb.t ->
  (bool, [> branches_contain_commit_err ]) result Abb.Future.t

val publish_comment :
  owner:string ->
  repo:string ->
  pull_number:int ->
  body:string ->
  Githubc2_abb.t ->
  (int, [> publish_comment_err ]) result Abb.Future.t

val delete_comment :
  owner:string ->
  repo:string ->
  comment_id:int ->
  Githubc2_abb.t ->
  (unit, [> delete_comment_err ]) result Abb.Future.t

val minimize_comment :
  owner:string ->
  repo:string ->
  comment_id:int ->
  Githubc2_abb.t ->
  (unit, [> minimize_comment_err ]) result Abb.Future.t

val update_comment :
  owner:string ->
  repo:string ->
  comment_id:int ->
  body:string ->
  Githubc2_abb.t ->
  (unit, [> update_comment_err ]) result Abb.Future.t

(** GitHub's [PullRequest.reviewDecision], which is its own verdict on the target branch's
    required-review rule, CODEOWNERS included. [None] means GitHub returned [null], which happens
    when the branch requires no reviews at all. *)
val fetch_pull_request_review_decision :
  owner:string ->
  repo:string ->
  pull_number:int ->
  Githubc2_abb.t ->
  (string option, [> fetch_pull_request_review_decision_err ]) result Abb.Future.t

val react_to_comment :
  ?content:Githubc2_reactions.Create_for_issue_comment.Request_body.Primary.Content.t ->
  owner:string ->
  repo:string ->
  comment_id:int ->
  Githubc2_abb.t ->
  (unit, [> publish_reaction_err ]) result Abb.Future.t

(** One file of a tree. [id] names the contents of the file: two files with the same contents carry
    the same id, and a file whose contents change gets a new one. *)
module Tree_entry : sig
  type t = {
    path : string;
    id : string;
  }
  [@@deriving show]
end

(** Every file of the tree at [sha], with the path relative to the root of the repository. A
    directory is not in the result; its files are, with the path of the directory in front. *)
val get_tree :
  owner:string ->
  repo:string ->
  sha:string ->
  Githubc2_abb.t ->
  (Tree_entry.t list, [> get_tree_err ]) result Abb.Future.t

val get_team_membership_in_org :
  org:string ->
  team:string ->
  user:string ->
  Githubc2_abb.t ->
  (bool, [> get_team_membership_in_org_err ]) result Abb.Future.t

val get_repo_collaborator_permission :
  org:string ->
  repo:string ->
  user:string ->
  Githubc2_abb.t ->
  (string option, [> get_repo_collaborator_permission_err ]) result Abb.Future.t

val get_org_membership :
  org:string ->
  user:string ->
  Githubc2_abb.t ->
  ([ `Admin | `User ] option, [> get_org_membership_err ]) result Abb.Future.t

(** GitHub does not include Oauth operations in their JSON schema, so implementing here. *)
module Oauth : sig
  type authorize_err =
    [ `Authorize_err of string
    | Abb_curl.Make(Abb).request_err
    ]
  [@@deriving show]

  type refresh_err =
    [ `Refresh_err of string
    | `Bad_refresh_token
    | Abb_curl.Make(Abb).request_err
    ]
  [@@deriving show]

  module Response : sig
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

  val authorize :
    config:Terrat_config.Github.t -> string -> (Response.t, [> authorize_err ]) result Abb.Future.t

  val refresh :
    config:Terrat_config.Github.t -> string -> (Response.t, [> refresh_err ]) result Abb.Future.t
end

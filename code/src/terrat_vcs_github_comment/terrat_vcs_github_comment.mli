module Api = Terrat_vcs_api_github
module Scope = Terrat_scope.Scope

module S : sig
  type t = {
    account_status : Terrat_vcs_provider2.Account_status.t;
    tier_runs : Terrat_tier.Check.runs_per_month option;
    client : Api.Client.t;
    config : Api.Config.t;
    db : Pgsql_io.t;
    is_layered_run : bool;
    hooks : (Scope.t * Terrat_api_components_workflow_step_output.t list) list;
    pull_request : unit Api.Pull_request.t;
    request_id : string;
    brand : Terrat_brand.t;
    num_remaining_layers : int;
    result : Terrat_api_components_work_manifest_tf_operation_result2.t;
    repo_config : Terrat_base_repo_config_v1.derived Terrat_base_repo_config_v1.t;
    stale : Terrat_vcs_provider2.Work_manifest_stale.t option;
    broadcasts : Terrat_broadcast.t list;
        (** The commits of the run moved and its files changed (RFD 2356). The comment shows a
            warning, thus the user does not use a stale output. *)
    fail_if_set : string list;
        (** The names of this run's parameters that the configuration declares [fail_if_set]. The
            provider computes them, because the comment library does not depend on the evaluator. *)
    synthesized_config : Terrat_change_match3.Config.t;
    work_manifest : (Api.Account.t, unit) Terrat_work_manifest3.Existing.t;
  }

  type el = {
    applied : bool;
    compact : bool;
    dirspace : Terrat_dirspace.t;
    steps : Terrat_api_components_workflow_step_output.t list;
    strategy : Terrat_vcs_comment.Strategy.t;
    work_manifest_id : Uuidm.t;
  }
  [@@deriving show]

  type comment_id = Api.Comment.Id.t [@@deriving ord, show]

  (** One rendered comment body with the elements it reports. A caller measures it and posts it
      without rendering it again. *)
  type rendered = {
    els : el list;  (** The elements the body reports, which the tracking row records. *)
    body : string;
    length : int;  (** The length the VCS measures: the body as a JSON string. *)
  }

  module Cmp : sig
    type t = bool * bool * Terrat_dirspace.t [@@deriving ord]
  end

  val create_el :
    t ->
    ?applied:bool ->
    work_manifest_id:Uuidm.t ->
    Terrat_dirspace.t ->
    Terrat_api_components_workflow_step_output.t list ->
    el option

  val query_comment_id : t -> el -> (comment_id option, [> `Error ]) result Abb.Future.t
  val query_els_for_comment_id : t -> comment_id -> (el list, [> `Error ]) result Abb.Future.t
  val upsert_comment_id : t -> el list -> comment_id -> (unit, [> `Error ]) result Abb.Future.t
  val delete_comment : t -> comment_id -> (unit, [> `Error ]) result Abb.Future.t
  val minimize_comment : t -> comment_id -> (unit, [> `Error ]) result Abb.Future.t
  val post_comment : t -> rendered -> (comment_id, [> `Error ]) result Abb.Future.t

  (** [mark t name f] runs [f] and reports how long it took, for the diagnostic log of this
      provider. It changes nothing else. *)
  val mark : t -> string -> (unit -> 'a Abb.Future.t) -> 'a Abb.Future.t

  val render : t -> el list -> rendered
  val rendered_length : rendered -> int
  val dirspace : el -> Terrat_dirspace.t
  val strategy : el -> Terrat_vcs_comment.Strategy.t
  val compact : el -> el
  val compare_el : el -> el -> int
  val max_comment_length : int
end

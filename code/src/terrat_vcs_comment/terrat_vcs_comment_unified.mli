(** Maintains a single "unified" summary comment for a pull request. Unlike {!Terrat_vcs_comment},
    which tracks and consolidates the comments of individual work manifest results, this module
    recomputes the state of every dirspace of the pull request from persistent storage on each
    refresh and renders it into one comment which is updated in place. *)

module Status : sig
  (** The lifecycle state of a dirspace in the pull request, ordered by urgency: failures sort
      before anything else, then stale runs that must be planned again, then plans awaiting an
      apply, then runs in flight (a plan first, then an apply), then dirspaces that have not run
      yet, then successfully applied ones.

      The two states in flight are named for the run that is in flight, because they mean different
      things to a reader: [Plan_running] has produced nothing for the dirspace yet, while
      [Apply_running] applies a plan that is already there. [Pending] is neither -- the dirspace
      belongs to the pull request and nothing has run for it. [Stale] has run, but the commits moved
      during the run and changed its files, or an unlock came after the run (RFD 2356): the run is
      not valid, and the dirspace must be planned again. *)
  type t =
    | Failed
    | Stale
    | Planned
    | Plan_running
    | Apply_running
    | Pending
    | Applied
  [@@deriving ord, show]

  val rank : t -> int

  (** Whether the row of a dirspace in this state shows the resource counts of its plan. A dirspace
      that is planned, applied, or whose apply runs, shows the counts of the plan it has. A stale
      dirspace shows the counts of its stale run, thus the user sees what the run did. A dirspace
      whose plan runs, or that waits for a plan, has no plan to show. The total of the comment adds
      only the counts that the rows show, thus the two always agree. *)
  val shows_counts : t -> bool
end

module Tier : sig
  (** How much of the elements to render, from richest to most compact. [Details n] renders the
      summary table plus inline output details for the first [n] elements in sorted order. [Table]
      renders only the summary table. [Truncated n] renders only the first [n] table rows plus a
      truncation notice. *)
  type t =
    | Details of int
    | Table
    | Truncated of int
  [@@deriving ord, show]
end

module Fence : sig
  (** The two fields of one state row that decide a write. [dirty] counts the results that still owe
      a render of the comment, and [version] is the generation of the mark, which every result that
      marks the comment bumps. *)
  type mark = {
    dirty : int64;
    version : int64;
  }

  (** What one publish attempt does with the row it re-read under the publisher lock. [Apply] writes
      the comment and clears the mark, [Satisfied] finds nothing owed so it writes nothing, and
      [Refused] found a mark that a newer result made, so it writes nothing and leaves that mark
      owed. *)
  type outcome =
    | Apply
    | Satisfied
    | Refused
  [@@deriving ord, show]

  (** [decide ~gathered ~locked] answers what a gather may do with the row it re-read under the
      publisher lock, where [gathered] is the version the gather read. The version test runs first,
      so a version that a result bumped while the gather ran refuses the publish whatever the mark
      says; only an unchanged version is decided by the mark. *)
  val decide : gathered:int64 -> locked:mark -> outcome
end

module type S = sig
  type t
  type el [@@deriving ord, show]
  type comment_id [@@deriving ord, show]

  (** Recompute the current state of every dirspace of the pull request. An empty result means the
      state could not be established (for example the window between a new push and its run being
      created) and the comment must be left untouched. *)
  val query_els : t -> (el list, [> `Error ]) result Abb.Future.t

  val render : t -> Tier.t -> el list -> string

  (** Whether inline output details may render at all. When [false], only the table and truncation
      tiers are used. *)
  val output_details : t -> bool

  (** [`Not_found] means the comment does not exist anymore (for example a user deleted it) and a
      new one should be posted. *)
  val update_comment :
    t -> comment_id -> string -> (unit, [> `Not_found | `Error ]) result Abb.Future.t

  val post_comment : t -> string -> (comment_id, [> `Error ]) result Abb.Future.t
  val upsert_comment_id : t -> comment_id -> (unit, [> `Error ]) result Abb.Future.t

  (** Element accessors used for sorting *)
  val dirspace : el -> Terrat_dirspace.t

  val status : el -> Status.t
  val has_changes : el -> bool

  (** Constraints *)

  (** Upper bound on a rendered comment, measured as {!Stdlib.String.length} of the string {!render}
      returns. The functor measures the raw string, so an adapter whose VCS charges against a
      different unit — GitHub counts the JSON-escaped body — has to absorb the difference into this
      bound itself. *)
  val max_comment_length : int
end

module Make (M : S) : sig
  (** Sort elements by (status rank, has changes, dirspace). Exposed for the renderer so the table
      and the details sections agree on the order. *)
  val sort_els : M.el list -> M.el list

  (** What one publish attempt writes: the rendered body, or [Nothing] when the pull request has no
      dirspace to show, in which case {!apply} writes nothing. *)
  type prepared =
    | Nothing
    | Body of string

  (** Render the comment body: the element query, the sort and the largest tier that fits. It takes
      no lock, writes no row and makes no external call, so a caller may run it outside the
      transaction that serializes the publishers of one pull request. *)
  val prepare : M.t -> (prepared, [> `Error ]) result Abb.Future.t

  (** Write the prepared body: post a fresh comment when [comment_id] is [None], replace the comment
      [comment_id] otherwise, and record the id of a posted comment. A [comment_id] that the caller
      recorded but that no longer exists is reposted. *)
  val apply :
    comment_id:M.comment_id option -> M.t -> prepared -> (unit, [> `Error ]) result Abb.Future.t
end

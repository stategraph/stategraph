(** The decision a staleness comparison takes about one commit whose stored tree it needs (RFD
    2356).

    The comparison reads stored trees and nothing else, so a tree that is not stored is either read
    from the forge and stored, or the comparison gives up. Giving up is always safe: it answers
    [None], and every caller turns [None] into a stale verdict. *)
type t =
  | Use  (** The tree the comparison may read is stored. *)
  | Fetch  (** The tree is not stored and the caller must read it from the forge and store it. *)
  | Give_up  (** The tree is not stored and this call must answer now. *)
[@@deriving eq, show]

(** [decide ~missing_tree ~tree_builder ~built] is the decision for one commit.

    [built] is [true] when the tree the comparison may read is stored. [missing_tree] is the
    caller's policy for a tree that is not stored: [`Fetch] allows a read from the forge, and
    [`Unknown] does not. [tree_builder] is the tree builder setting of the repository: with the tree
    builder on, the trees the comparison reads are the ones the script made, thus a tree read from
    the forge does not answer, and no tree is read. *)
val decide : missing_tree:[ `Fetch | `Unknown ] -> tree_builder:bool -> built:bool -> t

(** Where the store of a tree that was read from the forge runs. The store is a part of the
    transaction of the evaluation, and a statement that fails leaves that transaction aborted. *)
type store =
  | In_transaction
      (** The store is a plain part of the transaction. A store that fails makes the transaction
          fail, which is what a caller that gives the error back needs. *)
  | In_savepoint
      (** The store runs in a savepoint. A store that fails discards only its own rows, and the
          transaction stays usable for a caller that goes on without the tree. *)
[@@deriving eq, show]

(** [store_scope ~fetch_failure] is where the store runs for the caller's policy: [`Fail] stores
    [In_transaction], and [`Give_up] stores [In_savepoint]. *)
val store_scope : fetch_failure:[ `Fail | `Give_up ] -> store

(** [after_fetch ~fetch_failure fetched] is the decision for a commit after the [Fetch] decision was
    carried out. [fetched] is the result of the read from the forge and of the store together.

    A tree that was read and stored is used. [fetch_failure] is the caller's policy for a read or a
    store that failed: [`Fail] gives the error back, and [`Give_up] treats the tree as not stored,
    for a caller that has a safe answer without the tree.

    {v
    after_fetch ~fetch_failure:`Give_up (Ok ())    = Ok Use
    after_fetch ~fetch_failure:`Give_up (Error e)  = Ok Give_up
    after_fetch ~fetch_failure:`Fail    (Error e)  = Error e
    v} *)
val after_fetch : fetch_failure:[ `Fail | `Give_up ] -> (unit, 'err) result -> (t, 'err) result

(** [dest_head_to_store ~dest_head pairs] is the commit whose tree the intra-PR rule stores before
    it compares [pairs], if there is one.

    [dest_head] is the head of the destination branch of a merged pull request, and [None] for a
    pull request that is not merged. Each pair is the commit of a run and the commit it is compared
    with. The run of a pull request stores the tree of the commit it runs on, thus the tree of every
    other commit of a pair is stored already. The destination head is the exception: only the push
    event of that commit stores its tree, and the apply after the merge can compare before that
    event is done. A pair of one commit with itself reads no tree.

    With a plan that ran at [c1], a head [h] and a merge commit [m]:

    {v
    dest_head_to_store ~dest_head:(Some m) [ (c1, m); (h, h) ] = Some m
    dest_head_to_store ~dest_head:(Some m) [ (h, h) ]          = None
    dest_head_to_store ~dest_head:None     [ (c1, h) ]         = None
    v} *)
val dest_head_to_store : dest_head:string option -> (string * string) list -> string option

(** Whether one evaluation has tried to store the tree of the destination head. *)
type prefetch =
  | Not_attempted
  | Attempted
[@@deriving eq, show]

(** [dest_head_to_prefetch prefetch ~dest_head pairs] is the commit whose tree the intra-PR rule
    stores now: {!dest_head_to_store} on the first attempt of an evaluation, and [None] after it.
    The rule runs more than one time in an evaluation, and an attempt that failed is not made again:
    the pair it left without an answer keeps that answer for the evaluation.

    {v
    dest_head_to_prefetch Not_attempted ~dest_head:(Some m) [ (c1, m) ] = Some m
    dest_head_to_prefetch Attempted     ~dest_head:(Some m) [ (c1, m) ] = None
    v} *)
val dest_head_to_prefetch :
  prefetch -> dest_head:string option -> (string * string) list -> string option

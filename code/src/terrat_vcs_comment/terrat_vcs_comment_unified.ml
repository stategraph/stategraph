module Status = struct
  (* The two states in flight are named for the run that is in flight, because they mean different
     things to a reader: [Plan_running] has produced nothing for the dirspace yet, while
     [Apply_running] applies a plan that is already in the table, so what is in flight is the change
     to the infrastructure.  [Pending] is neither -- the dirspace belongs to the pull request and
     nothing has run for it.  [Stale] has run, but the commits moved during the run and changed its
     files, or an unlock came after the run (RFD 2356). *)
  type t =
    | Failed
    | Stale
    | Planned
    | Plan_running
    | Apply_running
    | Pending
    | Applied
  [@@deriving ord, show]

  let rank = function
    | Failed -> 0
    | Stale -> 1
    | Planned -> 2
    | Plan_running -> 3
    | Apply_running -> 4
    | Pending -> 5
    | Applied -> 6

  let shows_counts = function
    | Failed | Stale | Planned | Apply_running | Applied -> true
    | Plan_running | Pending -> false
end

module Tier = struct
  type t =
    | Details of int
    | Table
    | Truncated of int
  [@@deriving ord, show]
end

module Fence = struct
  (* The two fields of one state row that decide a write: [dirty] counts the results that still owe
     a render of the comment, and [version] is the generation of the mark, which every result that
     marks the comment bumps. *)
  type mark = {
    dirty : int64;
    version : int64;
  }

  (* [Apply] writes and clears the mark, [Satisfied] finds nothing owed and writes nothing, and
     [Refused] found a mark that a newer result made, so this publish must write nothing. *)
  type outcome =
    | Apply
    | Satisfied
    | Refused
  [@@deriving ord, show]

  (* [gathered] is the version the gather read, and [locked] the row it re-read under the publisher
     lock.  The version test runs first, so a version that a result bumped while we gathered refuses
     this publish whatever the mark says.  An unchanged version leaves the mark to decide: an owed
     mark applies and a cleared mark is already satisfied. *)
  let decide ~gathered ~locked =
    if Int64.compare locked.version gathered > 0 then Refused
    else if Int64.compare locked.dirty 0L > 0 then Apply
    else Satisfied
end

module type S = sig
  type t
  type el [@@deriving ord, show]
  type comment_id [@@deriving ord, show]

  val query_els : t -> (el list, [> `Error ]) result Abb.Future.t
  val render : t -> Tier.t -> el list -> string

  (* Whether inline output details may render at all.  When [false], only the
     table and truncation tiers are used. *)
  val output_details : t -> bool

  val update_comment :
    t -> comment_id -> string -> (unit, [> `Not_found | `Error ]) result Abb.Future.t

  val post_comment : t -> string -> (comment_id, [> `Error ]) result Abb.Future.t
  val upsert_comment_id : t -> comment_id -> (unit, [> `Error ]) result Abb.Future.t
  val dirspace : el -> Terrat_dirspace.t
  val status : el -> Status.t
  val has_changes : el -> bool
  val max_comment_length : int
end

module Make (M : S) = struct
  let compare_el el1 el2 =
    let module Cmp = struct
      type t = int * bool * Terrat_dirspace.t [@@deriving ord]
    end in
    (* [not has_changes] so elements with changes sort first within a status *)
    let key el = (Status.rank (M.status el), not (M.has_changes el), M.dirspace el) in
    Cmp.compare (key el1) (key el2)

  let sort_els els = CCList.sort compare_el els

  (* Tiers from richest to most compact.  The last tier is used unconditionally
     if nothing else fits, so it must always be renderable: a handful of table
     rows plus a truncation notice. *)
  let tiers t els =
    let n = CCList.length els in
    let details = M.output_details t in
    CCList.filter_map
      CCFun.id
      [
        (if details then Some (Tier.Details n) else None);
        (if details && n > 20 then Some (Tier.Details 20) else None);
        (if details && n > 5 then Some (Tier.Details 5) else None);
        Some Tier.Table;
        (if n > 100 then Some (Tier.Truncated 100) else None);
        (if n > 50 then Some (Tier.Truncated 50) else None);
        Some (Tier.Truncated 10);
      ]

  (* What one publish attempt has to write: the rendered body, or nothing when the pull request has
     no dirspace to show. *)
  type prepared =
    | Nothing
    | Body of string

  let fit t els =
    let rec first_fit = function
      | [] -> assert false
      | [ tier ] -> M.render t tier els
      | tier :: rest ->
          let body = M.render t tier els in
          if CCString.length body < M.max_comment_length then body else first_fit rest
    in
    first_fit (tiers t els)

  (* The expensive half of a publish: the element query, the sort and the render, with no lock, no
     write and no external effect, so a caller can run it outside the transaction that serializes
     the publishers of the pull request. *)
  let prepare t =
    let open Abbs_fc.Infix_result_monad in
    M.query_els t
    >>= function
    | [] ->
        (* Nothing to say about the pull request (for example the window
           between a push and its run being created): leave the existing
           comment untouched rather than publishing an empty table. *)
        Abbs_fc.return_ok Nothing
    | els -> Abbs_fc.return_ok (Body (fit t (sort_els els)))

  (* The write half.  [comment_id] is the comment the caller read under the publisher lock, and
     [None] posts a fresh one. *)
  let apply ~comment_id t prepared =
    let open Abbs_fc.Infix_result_monad in
    let post_fresh body () =
      M.post_comment t body >>= fun comment_id -> M.upsert_comment_id t comment_id
    in
    (* A comment the caller recorded but that no longer exists is reposted, so [`Not_found] must not
       escape into the result type. *)
    match prepared with
    | Nothing -> Abbs_fc.return_ok ()
    | Body body -> (
        match comment_id with
        | None -> post_fresh body ()
        | Some comment_id -> (
            let open Abb.Future.Infix_monad in
            M.update_comment t comment_id body
            >>= function
            | Ok () -> Abbs_fc.return_ok ()
            | Error `Not_found -> post_fresh body ()
            | Error `Error -> Abbs_fc.return_err `Error))
end

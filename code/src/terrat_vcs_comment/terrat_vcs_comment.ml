module Strategy = struct
  type t =
    | Append
    | Delete
    | Minimize
  [@@deriving ord, show]
end

module type S = sig
  type t
  type el [@@deriving ord, show]
  type comment_id [@@deriving ord, show]
  type rendered

  val query_comment_id : t -> el -> (comment_id option, [> `Error ]) result Abb.Future.t
  val query_els_for_comment_id : t -> comment_id -> (el list, [> `Error ]) result Abb.Future.t
  val upsert_comment_id : t -> el list -> comment_id -> (unit, [> `Error ]) result Abb.Future.t
  val delete_comment : t -> comment_id -> (unit, [> `Error ]) result Abb.Future.t
  val minimize_comment : t -> comment_id -> (unit, [> `Error ]) result Abb.Future.t
  val render : t -> el list -> rendered
  val post_comment : t -> rendered -> (comment_id, [> `Error ]) result Abb.Future.t
  val mark : t -> string -> (unit -> 'a Abb.Future.t) -> 'a Abb.Future.t
  val rendered_length : rendered -> int
  val dirspace : el -> Terrat_dirspace.t
  val strategy : el -> Strategy.t
  val compact : el -> el
  val max_comment_length : int
end

module Make (M : S) = struct
  module By_strategy = Terrat_data.Group_by (struct
    type t = M.el
    type key = Strategy.t

    let key = M.strategy
    let compare = Strategy.compare
  end)

  module Id_set = CCSet.Make (struct
    type t = M.comment_id

    let compare = M.compare_comment_id
  end)

  module El_set = CCSet.Make (struct
    type t = M.el

    let compare el1 el2 = Terrat_dirspace.compare (M.dirspace el1) (M.dirspace el2)
  end)

  (* A comment to remove before the new bodies go up: a superseded comment is minimized, and a
     comment of an element that went away is deleted. *)
  type removal =
    | Delete
    | Minimize

  (* One rendered body with the elements it reports, the two that the tracking row records. *)
  type body = {
    els : M.el list;
    rendered : M.rendered;
  }

  type step =
    | Remove of removal * M.comment_id
    | Post of body

  type plan = step list

  let partition_by_strategy els = By_strategy.group els

  let compact t e =
    if M.rendered_length (M.render t [ e ]) < M.max_comment_length then e else M.compact e

  let find_existing_comments_for_el t els =
    let open Abbs_fc.Infix_result_monad in
    let module Alr = Abbs_fc.List_result in
    Alr.filter_map ~f:(fun el -> M.query_comment_id t el) els
    >>| fun cids ->
    let uniq = Id_set.of_list cids |> Id_set.to_list in
    uniq

  let find_all_els_from t comment_ids =
    let open Abbs_fc.Infix_result_monad in
    let module Alr = Abbs_fc.List_result in
    Alr.map ~f:(M.query_els_for_comment_id t) comment_ids
    >>| fun elss ->
    let flat = CCList.flatten elss in
    let set = El_set.of_list flat in
    let list = El_set.to_list set in
    list

  let split_by_size t els =
    let group curr_acc rendered =
      match rendered with
      | Some rendered -> { els = CCList.rev curr_acc; rendered }
      | None ->
          let els = CCList.rev curr_acc in
          { els; rendered = M.render t els }
    in
    let step (groups, curr_acc, rendered) el =
      let candidate = M.render t (CCList.rev (el :: curr_acc)) in
      if CCList.is_empty curr_acc || M.rendered_length candidate < M.max_comment_length then
        (groups, el :: curr_acc, Some candidate)
      else (group curr_acc rendered :: groups, [ el ], None)
    in
    match CCList.fold_left step ([], [], None) els with
    | groups, [], _ -> CCList.rev groups
    | groups, curr_acc, rendered -> CCList.rev (group curr_acc rendered :: groups)

  let append_plan t els =
    let open Abbs_fc.Infix_result_monad in
    M.mark t "COMPACT" (fun () -> Abbs_fc.return_ok (CCList.map (compact t) els))
    >>= fun compressed ->
    M.mark t "SORT" (fun () -> Abbs_fc.return_ok (CCList.sort M.compare_el compressed))
    >>= fun sorted ->
    M.mark t "SIZE_SPLIT" (fun () -> Abbs_fc.return_ok (split_by_size t sorted))
    >>| fun split -> CCList.map (fun body -> Post body) split

  let removal_plan removal t els =
    let open Abbs_fc.Infix_result_monad in
    M.mark t "ELEMENT_SELECT" (fun () -> find_existing_comments_for_el t els)
    >>= fun comment_ids ->
    find_all_els_from t comment_ids
    >>= fun els' ->
    (* Do not confuse "els" with "els'", the first being new changes and the
       latter being "every element that may be related to the new" stuff.

       When assembling a new comment we need to make sure we are not forgetting
       old outputs as well. So even if you do a "terrateam plan dir:tf1", we
       we also need to pull off old plans for 'dir:tf2' and 'dir:tf2' (example)
       and add them back to the new VCS comment. *)
    let og_els = El_set.of_list els in
    let union =
      CCList.fold_left
        (fun acc el -> if El_set.mem el acc then acc else El_set.add el acc)
        og_els
        els'
    in
    M.mark t "COMPACT" (fun () -> Abbs_fc.return_ok (El_set.map (compact t) union))
    >>= fun compressed ->
    M.mark t "SORT" (fun () ->
        Abbs_fc.return_ok (CCList.sort M.compare_el (El_set.to_list compressed)))
    >>= fun sorted ->
    M.mark t "SIZE_SPLIT" (fun () -> Abbs_fc.return_ok (split_by_size t sorted))
    >>| fun split ->
    CCList.map (fun comment_id -> Remove (removal, comment_id)) comment_ids
    @ CCList.map (fun body -> Post body) split

  let plan_of_group t = function
    | Strategy.Append, els -> append_plan t els
    | Strategy.Delete, els -> removal_plan Delete t els
    | Strategy.Minimize, els -> removal_plan Minimize t els

  let prepare t els =
    let open Abbs_fc.Infix_result_monad in
    match partition_by_strategy els with
    | [] -> Abbs_fc.return_ok [ Post { els = []; rendered = M.render t [] } ]
    | groups -> Abbs_fc.List_result.map ~f:(plan_of_group t) groups >>| CCList.flatten

  let apply_step t = function
    | Remove (Delete, comment_id) -> M.delete_comment t comment_id
    | Remove (Minimize, comment_id) -> M.minimize_comment t comment_id
    | Post { els; rendered } ->
        let open Abbs_fc.Infix_result_monad in
        M.post_comment t rendered >>= fun comment_id -> M.upsert_comment_id t els comment_id

  let apply t plan = Abbs_fc.List_result.iter ~f:(apply_step t) plan

  let run t els =
    let open Abbs_fc.Infix_result_monad in
    prepare t els >>= apply t
end

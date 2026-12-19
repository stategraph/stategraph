type t =
  | Use
  | Fetch
  | Give_up
[@@deriving eq, show]

let decide ~missing_tree ~tree_builder ~built =
  match built with
  | true -> Use
  | false -> (
      match missing_tree with
      | `Unknown -> Give_up
      | `Fetch when tree_builder -> Give_up
      | `Fetch -> Fetch)

type store =
  | In_transaction
  | In_savepoint
[@@deriving eq, show]

let store_scope ~fetch_failure =
  match fetch_failure with
  | `Fail -> In_transaction
  | `Give_up -> In_savepoint

let after_fetch ~fetch_failure fetched =
  match (fetched, fetch_failure) with
  | Ok (), (`Fail | `Give_up) -> Ok Use
  | Error err, `Fail -> Error err
  | Error _, `Give_up -> Ok Give_up

let dest_head_to_store ~dest_head pairs =
  CCOption.filter
    (fun dest_head ->
      CCList.exists
        (fun (from_sha, to_sha) ->
          (not (CCString.equal from_sha to_sha))
          && (CCString.equal from_sha dest_head || CCString.equal to_sha dest_head))
        pairs)
    dest_head

type prefetch =
  | Not_attempted
  | Attempted
[@@deriving eq, show]

let dest_head_to_prefetch prefetch ~dest_head pairs =
  match prefetch with
  | Not_attempted -> dest_head_to_store ~dest_head pairs
  | Attempted -> None

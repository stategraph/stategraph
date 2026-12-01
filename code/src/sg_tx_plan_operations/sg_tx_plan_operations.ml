type operation =
  | Create
  | Update
  | Replace
  | Destroy

let operation_to_string = function
  | Create -> "create"
  | Update -> "update"
  | Replace -> "replace"
  | Destroy -> "destroy"

(* Inverse of [operation_to_string]; every reader of the persisted strings goes
   through here. The CHECK constraint in migrations/2026-08-10-add-tx-detail.sql
   admits the same four strings, so [None] means the SQL is wrong, not the
   data. *)
let operation_of_string = function
  | "create" -> Some Create
  | "update" -> Some Update
  | "replace" -> Some Replace
  | "destroy" -> Some Destroy
  | _ -> None

(* Terraform's action arrays, mapped to the persisted four: ["delete"] in either position of a
   replacement is a replacement, and the actions terraform does not act on (["read"] included) and
   anything unrecognised are excluded, matching terraform's own tally. *)
let operation_of_actions actions =
  match Tf_plan_actions.classify actions with
  | Some Tf_plan_actions.Create -> Some Create
  | Some Tf_plan_actions.Update -> Some Update
  | Some Tf_plan_actions.Delete -> Some Destroy
  | Some (Tf_plan_actions.Create_delete | Tf_plan_actions.Delete_create) -> Some Replace
  | Some (Tf_plan_actions.Read | Tf_plan_actions.No_op) | None -> None

let of_plan_json plan_json =
  let assoc k = function
    | `Assoc fields -> Sln_list.String.assoc_opt k fields
    | _ -> None
  in
  match assoc "resource_changes" plan_json with
  | Some (`List entries) ->
      CCList.filter_map
        (fun entry ->
          match (assoc "mode" entry, assoc "address" entry, assoc "change" entry) with
          | Some (`String "managed"), Some (`String address), Some change -> (
              match assoc "actions" change with
              | Some (`List actions) ->
                  CCOption.map (fun op -> (address, op)) (operation_of_actions actions)
              | Some _ | None -> None)
          | _ -> None)
        entries
  | Some _ | None -> []

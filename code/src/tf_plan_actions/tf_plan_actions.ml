type t =
  | Create
  | Delete
  | Update
  | Delete_create
  | Create_delete
  | Read
  | No_op

let classify actions =
  match
    CCOption.sequence_l
      (CCList.map
         (function
           | `String s -> Some s
           | _ -> None)
         actions)
  with
  | Some [ "create" ] -> Some Create
  | Some [ "delete" ] -> Some Delete
  | Some [ "update" ] -> Some Update
  | Some [ "delete"; "create" ] -> Some Delete_create
  | Some [ "create"; "delete" ] -> Some Create_delete
  | Some [ "read" ] -> Some Read
  | Some [ "no-op" ] -> Some No_op
  | Some _ | None -> None

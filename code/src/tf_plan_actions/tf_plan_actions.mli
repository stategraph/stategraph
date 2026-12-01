(** The action of one resource change, over the whole terraform vocabulary.

    [Read] and [No_op] are load-bearing for rendering. [Delete_create] and [Create_delete] keep the
    order that terraform wrote. *)
type t =
  | Create
  | Delete
  | Update
  | Delete_create
  | Create_delete
  | Read
  | No_op

(** [classify actions] is the action that a terraform `actions` array names. It is [None] when the
    array does not name one of the actions above, and when an element of the array is no string.

    {[
      classify [ `String "create" ] = Some Create
      classify [ `String "delete"; `String "create" ] = Some Delete_create
      classify [ `String "read" ] = Some Read
      classify [ `String "flarb" ] = None
    ]} *)
val classify : Yojson.Safe.t list -> t option

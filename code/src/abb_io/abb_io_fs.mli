module Make (Abb : Abb_intf.S) : sig
  (** [rm_rf path] removes [path] and all its entries without following symbolic links. If [path]
      does not exist, the operation succeeds. Other filesystem errors cause the future to fail.
      Removal runs on a worker thread so it does not block the scheduler. *)
  val rm_rf : string -> unit Abb.Future.t
end

module Strategy : sig
  type t =
    | Append
    | Delete
    | Minimize
  [@@deriving ord, show]
end

(** Primitive operations *)
module type S = sig
  (** Contains DB connection, API-related data, whatever we need to communicate with external
      systems *)
  type t

  (** Corresponds to the actual content of an output like workspaces, dirspaces, metadata, etc. *)
  type el [@@deriving ord, show]

  (** The Id that we are going to get from the VCS, on GitHub this is an uint64. *)
  type comment_id [@@deriving ord, show]

  (** One comment body, rendered once. A caller measures it and posts it without rendering it again.
  *)
  type rendered

  (** DB/Persistence operations *)
  val query_comment_id : t -> el -> (comment_id option, [> `Error ]) result Abb.Future.t

  val query_els_for_comment_id : t -> comment_id -> (el list, [> `Error ]) result Abb.Future.t
  val upsert_comment_id : t -> el list -> comment_id -> (unit, [> `Error ]) result Abb.Future.t

  (** Modify existing comments from a VCS provider *)
  val delete_comment : t -> comment_id -> (unit, [> `Error ]) result Abb.Future.t

  val minimize_comment : t -> comment_id -> (unit, [> `Error ]) result Abb.Future.t

  (** Render one comment body. *)
  val render : t -> el list -> rendered

  (** Post one rendered body. A provider that the VCS refuses because the body is too big renders a
      smaller body itself. *)
  val post_comment : t -> rendered -> (comment_id, [> `Error ]) result Abb.Future.t

  (** [mark t name f] runs [f] and reports how long it took, for the diagnostic log of the provider
      that implements this signature. It changes nothing else. *)
  val mark : t -> string -> (unit -> 'a Abb.Future.t) -> 'a Abb.Future.t

  (** Element primitives *)
  val rendered_length : rendered -> int

  val dirspace : el -> Terrat_dirspace.t
  val strategy : el -> Strategy.t

  (** When an el is too big to fit in a comment, compact formats it in a way that redirects people
      to our UI. Instead of working within the limitations of certain version control systems. *)
  val compact : el -> el

  (** Constraints *)
  val max_comment_length : int
end

module Make (M : S) : sig
  (** The comment bodies a run publishes, with the removals that come before them. A plan holds no
      write and no external effect: a caller builds it before it takes the rows that the publish
      writes under. *)
  type plan

  (** Read the comments that the elements already report and build every body the run publishes.
      [prepare] writes nothing and posts nothing. *)
  val prepare : M.t -> M.el list -> (plan, [> `Error ]) result Abb.Future.t

  (** Remove the superseded comments of a plan and post its bodies, recording the id of each one. *)
  val apply : M.t -> plan -> (unit, [> `Error ]) result Abb.Future.t

  (** [run] prepares the comment of a run and applies it. *)
  val run : M.t -> M.el list -> (unit, [> `Error ]) result Abb.Future.t
end

(** The provider's stable id for a user, as a sign-in's session has it ([Oauth2_htp_session.t]'s
    [user]): OIDC's [sub] claim, or GitHub's numeric user id. *)

type t [@@deriving eq, show]

val of_string : string -> t
val to_string : t -> string

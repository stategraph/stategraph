(** What a read of the groups, without the user, answered. ['state] is the state of the replacement
    credential: a provider answers a plain one, which a caller seals before it stores it. *)

type 'state t =
  | Groups of {
      groups : string list;  (** As the session of a sign-in has them. *)
      credential : 'state Oauth2_htp_secret.t option;
          (** The credential that replaces the one used, when the provider rotated it. *)
    }
  | Refused
      (** The provider no longer vouches for the user: it refuses the credential, or would refuse a
          sign-in of the user. *)

(** A secret, such as a renewal credential, plain or sealed. The phantom ['state] tells which:
    {!Oauth2_htp.seal} takes a plain secret and gives a sealed one, {!Oauth2_htp.unseal} takes a
    sealed one and gives the plain one back, and only a sealed secret has a text to store. *)

type plain
type sealed
type 'state t

val plain : string -> plain t
val reveal : plain t -> string

(** A sealed secret read from storage. {!Oauth2_htp.unseal} checks it. *)
val of_stored : string -> sealed t

(** The text of a sealed secret, for storage. *)
val to_stored : sealed t -> string

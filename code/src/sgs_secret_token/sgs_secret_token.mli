(** Secrets that the server shows once and stores only as a hash. *)

(** [mint ~prefix] is [prefix] and 256 random bits in URL-safe base64 without padding, 43
    characters: [mint ~prefix:"sgr_" = "sgr_3q2-7wEAAQ..."]. The random generator must be seeded. *)
val mint : prefix:string -> string

(** The SHA-256 of a secret, as 32 raw bytes. *)
val hash : string -> string

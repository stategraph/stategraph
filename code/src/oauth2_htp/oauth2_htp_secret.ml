(* Both states are the text: the plain secret, and the text of its seal. *)
type plain
type sealed
type 'state t = string

let plain secret = secret
let reveal secret = secret
let of_stored sealed = sealed
let to_stored sealed = sealed

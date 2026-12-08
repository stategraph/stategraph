(* The rule is a value transformation and a tag: no IO, no provider and no configuration, so the
   unit test needs none.  [answer] is given the provider's answer by the seam that publishes, and
   [announced] is applied by a handler that has just attempted the announcement, so that the nested
   handlers above it do not announce the same failure again. *)

type t = [ `Publish_failure ]

let operation = "PUBLISH_COMMENT"

let answer = function
  | Ok v -> Ok v
  | Error `Error -> Error `Publish_failure

let announced = function
  | `Publish_failure -> `Silent_failure

(* The rule is a value transformation and a tag: no IO, no provider and no configuration, so the
   unit test needs none.  [answer] is given the provider's answer by the seam that publishes, and
   [announced] is applied by a handler that has just attempted the announcement. *)

type t = [ `Publish_failure ]

let operation = "PUBLISH_COMMENT"

let answer = function
  | Ok v -> Ok v
  | Error `Error -> Error `Publish_failure

let announced ~attempt err =
  match (attempt, err) with
  | Ok (), _ | Error _, `Publish_failure -> `Silent_failure
  | Error _, err -> err

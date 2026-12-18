(** The decision a comment that did not reach the forge makes.

    One function makes the decision for every publish of the evaluator, so that a caller that
    inspects the outcome sees that the comment, not the evaluation, is what failed. *)

(** A publish that did not complete. *)
type t = [ `Publish_failure ]

(** The tag the failure is reported under, on the operation-failed comment surface that already
    exists. It names the operation, the way every [`Vcs_api_err] tag names the call that failed. *)
val operation : string

(** [answer r] is [r] with a failed publish named: the provider gives every refusal the one
    [`Error], and only the seam that publishes knows that the call was a publish. The success value
    passes through unchanged, so the answer is polymorphic in it: the classic prepare that routes
    through the same seam answers a [Classic_comment.t], not [unit]. *)
val answer : ('a, [ `Error ]) result -> ('a, [> t ]) result

(** The error a handler answers after it has tried to tell the user about an error. The handlers are
    nested, and each one tells the user about the error it gets, so an error that was told continues
    up as [`Silent_failure]. An error whose comment failed stays as it is, for the handler above to
    try again. A failed publish is not tried again: a comment that the forge refuses would fail in
    each handler.

    {[
      announced ~attempt:(Ok ()) `Error = `Silent_failure
      announced ~attempt:(Error e) `Error = `Error
      announced ~attempt:(Error e) `Publish_failure = `Silent_failure
    ]} *)
val announced : attempt:(unit, 'e) result -> ([> t | `Silent_failure ] as 'err) -> 'err

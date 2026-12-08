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

(** The error a handler answers after it has tried to tell the user about this failure. An
    announcement is attempted once per pass, and a job whose comment did not land does not complete,
    so the failure continues up as [`Silent_failure]. *)
val announced : t -> [ `Silent_failure ]

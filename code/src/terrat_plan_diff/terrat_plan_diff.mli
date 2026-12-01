(** Rewrite a plan output to be a diff format *)

(** [transform_line line] is the diff form of one plan line: the plan marker swaps with the leading
    whitespace run and comes to column 0, then a leading [~] becomes [!]. The whitespace run may
    hold any of a space, a tab, a vertical tab, a form feed, a carriage return or a newline. *)
val transform_line : string -> string

(** [transform plan] is [transform_line] over every line of [plan], joined by a newline. *)
val transform : string -> string

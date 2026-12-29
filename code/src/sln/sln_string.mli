(** [is_whitespace c] is [true] iff [c] is one of [' '], ['\t'], ['\n'], ['\r']. This is the
    ASCII-whitespace predicate used by {!words} and {!take_words}. *)
val is_whitespace : char -> bool

(** [is_digit c] is [true] iff [c] is one of ['0'] .. ['9']. *)
val is_digit : char -> bool

(** [is_alphanum c] is [true] iff [c] is an ASCII letter or digit. *)
val is_alphanum : char -> bool

(** [not (CCString.is_empty s)]: [is_non_empty "a" = true] and [is_non_empty "" = false]. *)
val is_non_empty : string -> bool

(** Split [s] on runs of ASCII whitespace ([' '], ['\t'], ['\n'], ['\r']) and return the resulting
    non-empty words in order. Leading, trailing, and consecutive whitespace produce no empty
    elements.

    Equivalent to Haskell's
    {{:https://hackage.haskell.org/package/base/docs/Prelude.html#v:words} [Prelude.words]}.

    Examples:
    - [words "  WITH foo bar  "] = [["WITH"; "foo"; "bar"]]
    - [words "WITH\nclear_old AS"] = [["WITH"; "clear_old"; "AS"]]
    - [words ""] = [[]]
    - [words "   "] = [[]] *)
val words : string -> string list

(** [take_words ~max_nb_words s] is the same as {!words} except scanning stops as soon as
    [max_nb_words] words have been collected. This bounds the work to roughly
    [O(input prefix consumed)] regardless of the total length of [s], which is useful when only the
    leading few words are needed (e.g. classifying a SQL statement by operation and target table).

    [max_nb_words <= 0] returns the empty list. If the input has fewer non-whitespace tokens than
    [max_nb_words], the result has length less than [max_nb_words].

    Examples:
    - [take_words ~max_nb_words:2 "WITH foo bar baz"] = [["WITH"; "foo"]]
    - [take_words ~max_nb_words:5 "a b"] = [["a"; "b"]]
    - [take_words ~max_nb_words:0 "anything"] = [[]] *)
val take_words : max_nb_words:int -> string -> string list

(** Split [s] on every [by], trim each piece with [CCString.trim], and return the non-empty pieces
    in order.

    Examples:
    - [separated ~by:',' " acme, ,acme-labs "] = [["acme"; "acme-labs"]]
    - [separated ~by:' ' " openid  email "] = [["openid"; "email"]]
    - [separated ~by:',' " , "] = [[]] *)
val separated : by:char -> string -> string list

(** Variable substitution with repeated passes. *)
module Substitute : sig
  type err =
    [ `Missing_env_var_err of string
    | `Invalid_placeholder_err of string
    | `Cyclic_substitution_err of string
    | `Too_many_substitutions_err of string
    ]
  [@@deriving show]

  (** Replace [$name] and [${name}] from the map until the output stops changing. Names start with
      an ASCII letter or [_], followed by ASCII letters, digits or [_]. [$$] becomes [$] on each
      pass; later passes can interpret that [$] as a placeholder. A repeated string is a cycle
      error. After 1000 changing passes, return a limit error. Both errors carry the current string.

      Strict mode is the default. It reports the first missing name or invalid placeholder from left
      to right. An invalid-placeholder error carries the suffix from its [$]. With [strict:false],
      missing names and invalid placeholders stay unchanged. *)
  val replace_vars : ?strict:bool -> string -> string Sln_map.String.t -> (string, [> err ]) result
end

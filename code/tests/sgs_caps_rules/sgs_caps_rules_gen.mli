(** Shared QCheck2 generators for {!Sgs_caps_rules} values, reused across test suites. *)

(** A group pattern/name string: a short token over a small alphabet, optionally suffixed with [*].
*)
val group_str_gen : string QCheck2.Gen.t

(** A bounded-depth [cond] tree, biased toward [Group] leaves so the [Any]/[All] nesting terminates.
*)
val cond_gen : Sgs_caps_rules.cond QCheck2.Gen.t

(** A rule's grant: a whole capability set with a generated [read-sensitive] field in it, so that a
    property over {!eval} draws rules that carry a read_sensitive grant instead of only ones that
    hold none. {!Sgs_caps_rules.eval} takes {!Sg_caps.t}, which is what this generator produces. *)
val grant : Sg_caps.t QCheck2.Gen.t

module R = Sgs_caps_rules
module Q = QCheck2

(* [group_str_gen] draws a short pattern over a small alphabet with an optional trailing [*], so both
   plain and glob group names are exercised.  [cond_gen] builds a bounded-depth tree, biased toward
   [Group] leaves (weight 2 vs 1) so the [Any]/[All] nesting terminates. *)
let group_str_gen =
  let open Q.Gen in
  map2
    (fun body star -> if star then body ^ "*" else body)
    (string_size ~gen:(oneof_list [ 'a'; 'e'; 'n'; 'g'; '-'; 's'; 'r' ]) (int_range 1 5))
    bool

(* A rule's grant: an otherwise empty capability set whose [read-sensitive] field is generated.
   Rebuilding the record around {!Sg_caps_gen.read_sensitive_grant} rather than drawing
   {!Sg_caps_gen.caps} whole keeps a property over {!eval} about the grant the rules carry, and
   not about an [admin] or a [preview] that the fixture never meant to vary. *)
let grant =
  Q.Gen.map
    (fun read_sensitive -> { Sg_caps.empty with Sg_caps.read_sensitive })
    Sg_caps_gen.read_sensitive_grant

let cond_gen =
  Q.Gen.fix
    (fun self depth ->
      let open Q.Gen in
      let leaf = map (fun s -> R.Group s) group_str_gen in
      if depth <= 0 then leaf
      else
        oneof_weighted
          [
            (2, leaf);
            (1, map (fun cs -> R.Any cs) (list_size (int_bound 3) (self (depth - 1))));
            (1, map (fun cs -> R.All cs) (list_size (int_bound 3) (self (depth - 1))));
          ])
    3

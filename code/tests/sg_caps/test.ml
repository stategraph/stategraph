(* Tests of [Sg_caps]. The judgment is [entails]: two capability sets are the same when each entails
   the other, which is what [equivalent] asks. Each property test comes right after a unit test
   that shows examples of the same property. *)

module C = Sg_caps
module R = Sg_caps_reach
module Scope = Sg_caps_trie_scope
module Q = QCheck2
module Gen = Sg_caps_gen

let reach ~tenants ~states ~addresses =
  let scope texts = Oth.Assert.ok (Scope.of_strings texts) in
  R.make ~tenants:(scope tenants) ~states:(scope states) ~addresses:(scope addresses)

let scope texts = Oth.Assert.ok (Scope.of_strings texts)

(* A [read_sensitive] grant over one tenant, naming one state. *)
let reads ~tenant ~state =
  {
    C.empty with
    C.read_sensitive =
      Sg_caps_read_sensitive_grant.make ~tenants:(scope [ tenant ]) ~states:(scope [ state ]);
  }

let reads_sensitive caps ~tenant ~state = C.authorizes caps (C.Read_sensitive { tenant; state })
let admin tenants = { C.empty with C.admin = scope tenants }
let users_manage tenants = { C.empty with C.users_manage = scope tenants }
let freeze tenants = { C.empty with C.freeze = scope tenants }
let sudo users = { C.empty with C.sudo = scope users }
let commit reach = { C.empty with C.commit = { C.modified = reach; pulled_in = reach } }
let preview reach = { C.empty with C.preview = { C.modified = reach; pulled_in = reach } }

(* The judgment: [left] and [right] allow the same atoms. *)
let check_equivalent left right = Oth.Assert.true_ (C.equivalent left right)
let print_caps caps = Format.asprintf "%a" C.pp caps
let print_reach reach = Format.asprintf "%a" R.pp reach

let starts_with_the_star_rule = function
  | (Sg_caps_trie.Pattern.Prefix "", _) :: _ -> true
  | _ -> false

let count = 500

let check ~name ~print gen prop =
  Q.Test.check_exn ~rand:(Random.State.make_self_init ()) (Q.Test.make ~count ~name ~print gen prop)

(* Three capability sets that overlap without containing each other. *)
let a = admin [ "t1" ]

let b =
  commit
    (reach
       ~tenants:[ "t1"; "t2" ]
       ~states:[ "s2" ]
       ~addresses:[ "aws_instance.*"; "!aws_instance.db.*" ])

let c =
  C.union
    (users_manage [ "t3" ])
    (C.union (sudo [ "u1" ]) (preview (reach ~tenants:[ "t2" ] ~states:[ "*" ] ~addresses:[ "*" ])))

(* [web] refuses a part of what it allows, and [dba] allows exactly that part. They reach the same
   tenant and the same states, so only the address decides. *)
let web =
  commit
    (reach ~tenants:[ "t1" ] ~states:[ "*" ] ~addresses:[ "aws_instance.*"; "!aws_instance.db.*" ])

let dba = commit (reach ~tenants:[ "t1" ] ~states:[ "*" ] ~addresses:[ "aws_instance.db.*" ])

let commits caps address =
  C.authorizes
    caps
    (C.Act { action = `Commit; axis = `Modified; tenant = "t1"; state = "s1"; address })

(* {1 union} *)

let union_commutative_examples =
  Oth.test ~name:"union_commutative_examples" (fun _ ->
      check_equivalent (C.union a b) (C.union b a);
      check_equivalent (C.union b c) (C.union c b);
      let authorizes_commit caps ~tenant ~state ~address =
        C.authorizes caps (C.Act { action = `Commit; axis = `Modified; tenant; state; address })
      in
      Oth.Assert.true_
        (authorizes_commit (C.union a b) ~tenant:"t1" ~state:"s9" ~address:"anything");
      Oth.Assert.true_
        (authorizes_commit (C.union a b) ~tenant:"t2" ~state:"s2" ~address:"aws_instance.web");
      Oth.Assert.not_true
        (authorizes_commit (C.union a b) ~tenant:"t2" ~state:"s9" ~address:"aws_instance.web");
      ())

let union_negation_in_pattern =
  Oth.test ~name:"union_negation_in_pattern" (fun _ ->
      Oth.Assert.not_true (commits web "aws_instance.db.main");
      Oth.Assert.true_ (commits dba "aws_instance.db.main");
      let web_union_dba = C.union web dba in
      (* The refusal written in [web] does not cancel what [dba] allows. *)
      Oth.Assert.true_ (commits web_union_dba "aws_instance.db.main");
      Oth.Assert.true_ (commits web_union_dba "aws_instance.web");
      Oth.Assert.not_true (commits web_union_dba "google_sql.db");
      ())

let prop_union_commutative =
  Oth.test ~name:"prop_union_commutative" (fun _ ->
      check
        ~name:"union a b and union b a allow the same"
        ~print:(Q.Print.pair print_caps print_caps)
        (Q.Gen.pair Gen.caps Gen.caps)
        (fun (a, b) -> C.equivalent (C.union a b) (C.union b a));
      ())

let union_associative_examples =
  Oth.test ~name:"union_associative_examples" (fun _ ->
      check_equivalent (C.union (C.union a b) c) (C.union a (C.union b c));
      ())

let prop_union_associative =
  Oth.test ~name:"prop_union_associative" (fun _ ->
      check
        ~name:"union (union a b) c is equivalent to union a (union b c)"
        ~print:(Q.Print.triple print_caps print_caps print_caps)
        (Q.Gen.triple Gen.caps Gen.caps Gen.caps)
        (fun (a, b, c) -> C.equivalent (C.union (C.union a b) c) (C.union a (C.union b c)));
      ())

let union_neutral_examples =
  Oth.test ~name:"union_neutral_examples" (fun _ ->
      check_equivalent a (C.union a C.empty);
      check_equivalent a (C.union C.empty a);
      check_equivalent C.empty (C.union C.empty C.empty);
      ())

let prop_union_neutral =
  Oth.test ~name:"prop_union_neutral" (fun _ ->
      check ~name:"empty is the neutral element of union" ~print:print_caps Gen.caps (fun a ->
          C.equivalent (C.union a C.empty) a && C.equivalent (C.union C.empty a) a);
      ())

(* {1 inter} *)

let inter_commutative_examples =
  Oth.test ~name:"inter_commutative_examples" (fun _ ->
      check_equivalent (C.inter a b) (C.inter b a);
      check_equivalent (C.inter b c) (C.inter c b);
      ())

let inter_negation_in_pattern =
  Oth.test ~name:"inter_negation_in_pattern" (fun _ ->
      let web_inter_dba = C.inter web dba in
      (* Intersection keeps only what both allow, which is nothing here: [web] refuses every address
         [dba] allows, and [dba] reaches no other address. *)
      Oth.Assert.not_true (commits web_inter_dba "aws_instance.db.main");
      Oth.Assert.not_true (commits web_inter_dba "aws_instance.web");
      (* The refusal is what empties the meet: the same grant without it keeps what [dba] allows. *)
      let everything_under_aws =
        commit (reach ~tenants:[ "t1" ] ~states:[ "*" ] ~addresses:[ "aws_instance.*" ])
      in
      Oth.Assert.true_ (commits (C.inter everything_under_aws dba) "aws_instance.db.main");
      ())

let prop_inter_commutative =
  Oth.test ~name:"prop_inter_commutative" (fun _ ->
      check
        ~name:"inter a b and inter b a allow the same"
        ~print:(Q.Print.pair print_caps print_caps)
        (Q.Gen.pair Gen.caps Gen.caps)
        (fun (a, b) -> C.equivalent (C.inter a b) (C.inter b a));
      ())

let inter_associative_examples =
  Oth.test ~name:"inter_associative_examples" (fun _ ->
      check_equivalent (C.inter (C.inter a b) c) (C.inter a (C.inter b c));
      ())

let prop_inter_associative =
  Oth.test ~name:"prop_inter_associative" (fun _ ->
      check
        ~name:"the two groupings of inter allow the same"
        ~print:(Q.Print.triple print_caps print_caps print_caps)
        (Q.Gen.triple Gen.caps Gen.caps Gen.caps)
        (fun (a, b, c) -> C.equivalent (C.inter (C.inter a b) c) (C.inter a (C.inter b c)));
      ())

let inter_empty_examples =
  Oth.test ~name:"inter_empty_examples" (fun _ ->
      (* [empty] allows nothing, so meeting it allows nothing: it absorbs, where it is neutral for
         union. *)
      check_equivalent C.empty (C.inter a C.empty);
      check_equivalent C.empty (C.inter C.empty a);
      check_equivalent a (C.inter a a);
      ())

let prop_inter_empty =
  Oth.test ~name:"prop_inter_empty" (fun _ ->
      check
        ~name:"empty absorbs inter, and inter of a capability set with itself allows the same"
        ~print:print_caps
        Gen.caps
        (fun a ->
          C.equivalent (C.inter a C.empty) C.empty
          && C.equivalent (C.inter C.empty a) C.empty
          && C.equivalent (C.inter a a) a);
      ())

let inter_keeps_admin_apart_examples =
  Oth.test ~name:"inter_keeps_admin_apart_examples" (fun _ ->
      (* [a] commits in t1 through [admin] only. Meeting it with [everything] must not write that
         implied commit into the commit grant: once t1 is taken out of [admin], the commit goes too,
         as it does on [a] itself. See https://github.com/stategraph/mono/pull/2340#issuecomment-5716558886 *)
      let m = C.inter a C.everything in
      let revoke caps = { caps with C.admin = Scope.empty } in
      Oth.Assert.true_ (commits a "aws_instance.web");
      Oth.Assert.true_ (commits m "aws_instance.web");
      Oth.Assert.not_true (commits (revoke a) "aws_instance.web");
      Oth.Assert.not_true (commits (revoke m) "aws_instance.web");
      (* A commit the meet owes to neither side's [admin] is kept. *)
      let explicit = C.inter web C.everything in
      Oth.Assert.true_ (commits (revoke explicit) "aws_instance.web");
      ())

let prop_inter_keeps_admin_apart =
  Oth.test ~name:"prop_inter_keeps_admin_apart" (fun _ ->
      check
        ~name:"taking a tenant out of the admin of an inter takes away the actions it implied"
        ~print:(Q.Print.pair (Q.Print.pair print_caps print_caps) Q.Print.string)
        (Q.Gen.pair (Q.Gen.pair Gen.caps Gen.caps) Gen.text)
        (fun ((a, b), tenant) ->
          let m = C.inter a b in
          let revoked = { m with C.admin = Scope.empty } in
          let act action axis =
            C.Act { action; axis; tenant; state = "any state"; address = "any address" }
          in
          (not (Scope.mem m.C.admin tenant))
          || not
               (C.authorizes revoked (act `Commit `Modified)
               || C.authorizes revoked (act `Commit `Pulled_in)
               || C.authorizes revoked (act `Preview `Modified)
               || C.authorizes revoked (act `Preview `Pulled_in)
               || C.authorizes revoked (C.Freeze tenant)));
      ())

(* {1 freeze} *)

let freeze_examples =
  Oth.test ~name:"freeze_examples" (fun _ ->
      (* An [admin] grant over a tenant answers for freezing there, and a [freeze] grant allows
         nothing else. *)
      Oth.Assert.true_ (C.authorizes (admin [ "t1" ]) (C.Freeze "t1"));
      Oth.Assert.not_true (C.authorizes (admin [ "t1" ]) (C.Freeze "t2"));
      Oth.Assert.true_ (C.authorizes (freeze [ "t2" ]) (C.Freeze "t2"));
      Oth.Assert.not_true (C.authorizes (freeze [ "t2" ]) (C.Admin "t2"));
      Oth.Assert.not_true (commits (freeze [ "t1" ]) "aws_instance.web");
      Oth.Assert.true_ (C.entails (admin [ "t1" ]) (freeze [ "t1" ]));
      Oth.Assert.not_true (C.entails (freeze [ "t1" ]) (admin [ "t1" ]));
      Oth.Assert.not_true (C.entails (freeze [ "t1" ]) (freeze [ "t1"; "t2" ]));
      (* The freeze an [inter] owes to [admin] goes with it, as the actions do. *)
      let m = C.inter (admin [ "t1" ]) C.everything in
      Oth.Assert.true_ (C.authorizes m (C.Freeze "t1"));
      Oth.Assert.not_true (C.authorizes { m with C.admin = Scope.empty } (C.Freeze "t1"));
      Oth.Assert.true_ (C.authorizes (C.inter (freeze [ "t1" ]) C.everything) (C.Freeze "t1"));
      ())

(* {1 everything} *)

let everything_examples =
  Oth.test ~name:"everything_examples" (fun _ ->
      (* [everything] allows every atom, whatever it names. *)
      Oth.Assert.true_ (C.authorizes C.everything (C.Admin "any tenant"));
      Oth.Assert.true_ (C.authorizes C.everything (C.Sudo "any user"));
      Oth.Assert.true_
        (C.authorizes
           C.everything
           (C.Act
              {
                action = `Preview;
                axis = `Pulled_in;
                tenant = "any tenant";
                state = "any state";
                address = "any address";
              }));
      check_equivalent a (C.inter a C.everything);
      check_equivalent a (C.inter C.everything a);
      check_equivalent C.everything (C.union a C.everything);
      Oth.Assert.true_ (C.entails C.everything a);
      Oth.Assert.not_true (C.entails a C.everything);
      ())

let prop_everything =
  Oth.test ~name:"prop_everything" (fun _ ->
      check
        ~name:"everything is the neutral element of inter, absorbs union, and entails anything"
        ~print:print_caps
        Gen.caps
        (fun a ->
          C.equivalent (C.inter a C.everything) a
          && C.equivalent (C.inter C.everything a) a
          && C.equivalent (C.union a C.everything) C.everything
          && C.entails C.everything a);
      ())

(* {1 entails} *)

let entails_transitive_examples =
  Oth.test ~name:"entails_transitive_examples" (fun _ ->
      let a_union_b = C.union a b in
      let a_union_b_union_c = C.union a_union_b c in
      Oth.Assert.true_ (C.entails a_union_b_union_c a_union_b);
      Oth.Assert.true_ (C.entails a_union_b a);
      Oth.Assert.true_ (C.entails a_union_b_union_c a);
      (* And it does not hold the other way round. *)
      Oth.Assert.not_true (C.entails a a_union_b);
      ())

let prop_entails_transitive =
  Oth.test ~name:"prop_entails_transitive" (fun _ ->
      check
        ~name:"entails a b and entails b c imply entails a c"
        ~print:(Q.Print.triple print_caps print_caps print_caps)
        (Q.Gen.triple Gen.caps Gen.caps Gen.caps)
        (fun (a, b, c) ->
          (* The generated triples rarely entail each other, so the unions below build a chain. *)
          let a_union_b = C.union a b in
          let a_union_b_union_c = C.union (C.union a b) c in
          ((not (C.entails a b && C.entails b c)) || C.entails a c)
          && C.entails a_union_b_union_c a_union_b
          && C.entails a_union_b a
          && C.entails a_union_b_union_c a);
      ())

(* {1 equivalent} *)

let equivalent_examples =
  Oth.test ~name:"equivalent_examples" (fun _ ->
      (* The same triples, written as one product or as the union of two. *)
      let one = commit (reach ~tenants:[ "t1" ] ~states:[ "s1"; "s2" ] ~addresses:[ "*" ]) in
      let two =
        C.union
          (commit (reach ~tenants:[ "t1" ] ~states:[ "s1" ] ~addresses:[ "*" ]))
          (commit (reach ~tenants:[ "t1" ] ~states:[ "s2" ] ~addresses:[ "*" ]))
      in
      Oth.Assert.true_ (C.equivalent one two);
      Oth.Assert.true_ (C.equivalent one one);
      Oth.Assert.true_ (C.equivalent two one);
      Oth.Assert.not_true (C.equivalent one (C.union one b));
      ())

let prop_equivalent =
  Oth.test ~name:"prop_equivalent" (fun _ ->
      check
        ~name:"equivalent is reflexive, symmetric and transitive"
        ~print:(Q.Print.triple print_caps print_caps print_caps)
        (Q.Gen.triple Gen.caps Gen.caps Gen.caps)
        (fun (a, b, c) ->
          C.equivalent a a
          && CCBool.equal (C.equivalent a b) (C.equivalent b a)
          && ((not (C.equivalent a b && C.equivalent b c)) || C.equivalent a c)
          (* A chain the generators do reach: unions of the same sets, grouped differently. *)
          && C.equivalent (C.union a (C.union b c)) (C.union (C.union a b) c));
      ())

(* {1 read-sensitive} *)

(* An administrator of a tenant reads its sensitive values without a stored grant, over every state
   of that tenant and no other. *)
let read_sensitive_admin_widening_examples =
  Oth.test ~name:"read_sensitive_admin_widening_examples" (fun _ ->
      let admin_t1 = admin [ "t1" ] in
      Oth.Assert.true_ (reads_sensitive admin_t1 ~tenant:"t1" ~state:"s1");
      Oth.Assert.true_ (reads_sensitive admin_t1 ~tenant:"t1" ~state:"anything");
      Oth.Assert.not_true (reads_sensitive admin_t1 ~tenant:"t2" ~state:"s1");
      (* An installation-wide admin reads every state of every tenant. *)
      Oth.Assert.true_ (reads_sensitive (admin [ "*" ]) ~tenant:"t9" ~state:"s9");
      (* [empty] grants nothing anywhere, which is the new-user posture. *)
      Oth.Assert.not_true (reads_sensitive C.empty ~tenant:"t1" ~state:"s1");
      (* [everything] is the grant that refuses nothing. *)
      Oth.Assert.true_ (reads_sensitive C.everything ~tenant:"t1" ~state:"s1");
      ())

(* A named state rule grants that state alone; ["*"] grants the states no other rule names. *)
let read_sensitive_star_versus_named_examples =
  Oth.test ~name:"read_sensitive_star_versus_named_examples" (fun _ ->
      let named = reads ~tenant:"t1" ~state:"s1" in
      Oth.Assert.true_ (reads_sensitive named ~tenant:"t1" ~state:"s1");
      Oth.Assert.not_true (reads_sensitive named ~tenant:"t1" ~state:"s2");
      (* A ["*"] state rule is the answer for every state the grant does not name. *)
      let every_state =
        {
          C.empty with
          C.read_sensitive =
            Sg_caps_read_sensitive_grant.make ~tenants:(scope [ "t1" ]) ~states:Scope.full;
        }
      in
      Oth.Assert.true_ (reads_sensitive every_state ~tenant:"t1" ~state:"s1");
      Oth.Assert.true_ (reads_sensitive every_state ~tenant:"t1" ~state:"s2");
      Oth.Assert.not_true (reads_sensitive every_state ~tenant:"t2" ~state:"s1");
      ())

(* A refusal is an ordinary rule of the states scope, stored as one and read back as one: the
   tenant rule answers a scope that allows every state but the refusals it names, and [to_rules]
   writes that scope back with no redundant rule beside the refusal. *)
let read_sensitive_refusal_is_a_scope_rule_examples =
  Oth.test ~name:"read_sensitive_refusal_is_a_scope_rule_examples" (fun _ ->
      let grant =
        {
          C.empty with
          C.read_sensitive =
            Sg_caps_read_sensitive_grant.make
              ~tenants:(scope [ "*" ])
              ~states:(scope [ "*"; "!s2" ]);
        }
      in
      Oth.Assert.true_ (reads_sensitive grant ~tenant:"t1" ~state:"s1");
      Oth.Assert.not_true (reads_sensitive grant ~tenant:"t1" ~state:"s2");
      let print_rule fmt (tenant, states) =
        Format.fprintf
          fmt
          "%s -> [%s]"
          (Sg_caps_trie.Pattern.to_string tenant)
          (CCString.concat ", " (Scope.to_strings states))
      in
      Oth.Assert.Eq.list
        ~eq:(fun (p1, s1) (p2, s2) -> Sg_caps_trie.Pattern.equal p1 p2 && Scope.equal s1 s2)
        ~pp:print_rule
        ~expected:[ (Oth.Assert.ok (Sg_caps_trie.Pattern.of_string "t1"), scope [ "*"; "!s2" ]) ]
        ~actual:
          (Sg_caps_read_sensitive_grant.to_rules
             (Sg_caps_read_sensitive_grant.make
                ~tenants:(scope [ "t1" ])
                ~states:(scope [ "*"; "!s2" ])));
      ())

(* Two grants over the same tenant: [union] allows a pair when either does, [inter] only when both
   do. *)
let read_sensitive_union_and_inter_examples =
  Oth.test ~name:"read_sensitive_union_and_inter_examples" (fun _ ->
      let one = reads ~tenant:"t1" ~state:"s1" in
      let other = reads ~tenant:"t1" ~state:"s2" in
      let joined = C.union one other in
      Oth.Assert.true_ (reads_sensitive joined ~tenant:"t1" ~state:"s1");
      Oth.Assert.true_ (reads_sensitive joined ~tenant:"t1" ~state:"s2");
      (* Meeting them keeps only the pairs both name, and they name none in common. *)
      Oth.Assert.not_true (reads_sensitive (C.inter one other) ~tenant:"t1" ~state:"s1");
      Oth.Assert.not_true (reads_sensitive (C.inter one other) ~tenant:"t1" ~state:"s2");
      Oth.Assert.true_ (reads_sensitive (C.inter one one) ~tenant:"t1" ~state:"s1");
      ())

(* A ceiling that names no state takes the grant away; one that names it keeps it. This is what stops
   a token reading more widely than the user's own capabilities do. *)
let read_sensitive_ceiling_examples =
  Oth.test ~name:"read_sensitive_ceiling_examples" (fun _ ->
      let user = reads ~tenant:"t1" ~state:"s1" in
      Oth.Assert.not_true (reads_sensitive (C.inter user C.empty) ~tenant:"t1" ~state:"s1");
      Oth.Assert.true_ (reads_sensitive (C.inter user user) ~tenant:"t1" ~state:"s1");
      (* A ceiling naming another state narrows the grant to the pair both name. *)
      let other_state = reads ~tenant:"t1" ~state:"s2" in
      Oth.Assert.not_true (reads_sensitive (C.inter user other_state) ~tenant:"t1" ~state:"s1");
      (* An admin ceiling covers every state of its tenant, so it narrows nothing there. *)
      Oth.Assert.true_ (reads_sensitive (C.inter user (admin [ "t1" ])) ~tenant:"t1" ~state:"s1");
      ())

(* The ceiling rule of [inter] keeps [admin] apart here too: meeting with a set that owes everything
   to [admin] does not write the implied read into the stored grant, so revoking the admin takes it
   away. *)
let read_sensitive_ceiling_keeps_admin_apart_examples =
  Oth.test ~name:"read_sensitive_ceiling_keeps_admin_apart_examples" (fun _ ->
      let m = C.inter (admin [ "t1" ]) C.everything in
      let revoke caps = { caps with C.admin = Scope.empty } in
      Oth.Assert.true_ (reads_sensitive m ~tenant:"t1" ~state:"s1");
      Oth.Assert.not_true (reads_sensitive (revoke m) ~tenant:"t1" ~state:"s1");
      ())

(* The [Read_sensitive] atom answers whether the sensitive values of a pair may be read, so
   [missing] and [entails] cover the grant along with every other atom. *)
let read_sensitive_atom_examples =
  Oth.test ~name:"read_sensitive_atom_examples" (fun _ ->
      let one = reads ~tenant:"t1" ~state:"s1" in
      let atom = C.Read_sensitive { tenant = "t1"; state = "s1" } in
      Oth.Assert.true_ (C.authorizes one atom);
      Oth.Assert.not_true (C.authorizes C.empty atom);
      Oth.Assert.true_ (C.authorizes (admin [ "t1" ]) atom);
      (* A set that reads more does not entail one that reads less, and the reverse holds. *)
      let two = C.union one (reads ~tenant:"t1" ~state:"s2") in
      Oth.Assert.not_true (C.entails one two);
      Oth.Assert.true_ (C.entails two one);
      Oth.Assert.true_ (CCList.mem ~eq:CCEqual.poly `Read_sensitive (C.missing one two));
      Oth.Assert.List.empty (C.missing two one);
      ())

(* {1 state_rules} *)

let state_rules_examples =
  Oth.test ~name:"state_rules_examples" (fun _ ->
      let one_state = reach ~tenants:[ "t1" ] ~states:[ "s1" ] ~addresses:[ "aws_instance.*" ] in
      (* The rule for the states no other rule names is written even where it reaches nothing, so
         reading the rules of a tenant never leaves what happens outside them to the reader. *)
      Oth.Assert.true_ (starts_with_the_star_rule (R.state_rules one_state ~tenant:"t1"));
      Oth.Assert.true_ (starts_with_the_star_rule (R.state_rules one_state ~tenant:"t2"));
      Oth.Assert.true_ (starts_with_the_star_rule (R.state_rules R.empty ~tenant:"t1"));
      Oth.Assert.true_ (starts_with_the_star_rule (R.state_rules R.everything ~tenant:"t1"));
      (* A refusal is where that rule carries the grant rather than restating a denial: it answers
         for every state the refusal does not name, and the named rule is the exception. Read the
         rules without it and "every state but s1" becomes "no state at all". *)
      let all_but_s1 =
        reach ~tenants:[ "t1" ] ~states:[ "*"; "!s1" ] ~addresses:[ "aws_instance.*" ]
      in
      (match R.state_rules all_but_s1 ~tenant:"t1" with
      | [
       (Sg_caps_trie.Pattern.Prefix "", every_other_state);
       (Sg_caps_trie.Pattern.Literal "s1", refused);
      ] ->
          Oth.Assert.String_list.eq
            ~expected:[ "aws_instance.*" ]
            ~actual:(Scope.to_strings every_other_state);
          Oth.Assert.true_ (Scope.is_empty refused)
      | rules ->
          Oth.Assert.false_
            (Format.asprintf
               "expected the [*] rule and the refusal of s1, got %d rule(s)"
               (CCList.length rules)));
      (* [to_rules] is where that rule is left out when it reaches nothing, which is what makes the
         two disagree on the same tenant. *)
      match R.to_rules one_state with
      | [ (_, states) ] -> Oth.Assert.not_true (starts_with_the_star_rule states)
      | rules ->
          Oth.Assert.false_
            (Printf.sprintf "expected one tenant rule, got %d" (CCList.length rules)))

let prop_state_rules_starts_with_the_star_rule =
  Oth.test ~name:"prop_state_rules_starts_with_the_star_rule" (fun _ ->
      check
        ~name:"the state rules of a tenant start with the rule for the states no other rule names"
        ~print:(Q.Print.pair print_reach Q.Print.string)
        (Q.Gen.pair Gen.reach Gen.text)
        (fun (reach, tenant) -> starts_with_the_star_rule (R.state_rules reach ~tenant));
      ())

(* {1 How a read_sensitive grant resolves}

   These are the resolution properties of the grant: that one pair has one answer however the rules
   reaching it are written, that a ceiling cannot widen a grant, and that a grant joined with nothing
   keeps itself. Group rules joining their grants into a session is asserted where the join lives, in
   [code/tests/sgs_caps_rules/test.ml]. *)

(* The strings a generated pattern stands for: its own text for a literal, and its prefix plus one
   character more for a rule about families. Drawing the pairs below from these means they are the
   strings the rules mention, which is where a wildcard entry and a named entry meet. *)
let strings_from_pattern pattern =
  match pattern with
  | Sg_caps_trie.Pattern.Literal text -> [ text ]
  | Sg_caps_trie.Pattern.Prefix text -> [ text; text ^ "c" ]

let print_strings texts = Format.asprintf "[%s]" (CCString.concat ", " texts)

let print_patterns patterns =
  Format.asprintf "[%s]" (CCString.concat ", " (CCList.map Sg_caps_trie.Pattern.to_string patterns))

(* Every (tenant, state) pair whose two halves are drawn from patterns the generators drew: up to
   three rule lists on each side, and the strings each of them stands for. *)
let generated_tenants_and_states =
  Q.Gen.map
    (fun (tenants, states) ->
      ( CCList.flatten (CCList.map strings_from_pattern tenants),
        CCList.flatten (CCList.map strings_from_pattern states) ))
    (Q.Gen.pair
       (Q.Gen.list_size (Q.Gen.int_bound 3) Gen.pattern)
       (Q.Gen.list_size (Q.Gen.int_bound 3) Gen.pattern))

(* The refusal rules a grant is written from, kept as the patterns they were drawn from: a refusal
   about a family refuses every string of it, so its written text is not the name it answers for.
   The pattern that names every string is left out, because a refusal of it is not an exception to
   the wildcard the fixture appends -- it is the same rule, and the last one written would decide. *)
let generated_refusals =
  Q.Gen.map
    (CCList.filter (function
      | Sg_caps_trie.Pattern.Prefix "" -> false
      | _ -> true))
    (Q.Gen.list_size (Q.Gen.int_bound 3) Gen.pattern)

(* The rules a grant is written from, as text: the form a codec reads untrusted input as. A bad
   pattern stops the case with the text it rejected. *)
let read_sensitive_of_rules rules =
  Sg_caps_read_sensitive_grant.of_rules
    (CCList.map
       (fun (tenant, states) ->
         ( Oth.Assert.ok (Sg_caps_trie.Pattern.of_string tenant),
           Scope.of_rules
             (CCList.map
                (fun (state, read) -> (Oth.Assert.ok (Sg_caps_trie.Pattern.of_string state), read))
                states) ))
       rules)

(* A wildcard entry reading every string, and named entries refusing a few of them. Written as rules
   rather than through {!make}, because that is the shape a family grant takes on the wire. *)
let grant_refusing refusals =
  let read_sensitive = read_sensitive_of_rules [ ("*", refusals @ [ ("*", true) ]) ] in
  { C.empty with C.read_sensitive }

(* A wildcard entry and a named entry cannot disagree with the trie. Every named refusal holds only
   for the exact string it names; a family entry answers for every other string in the tenant, and
   the strings drawn from the generators straddle both. *)
let read_sensitive_wildcard_versus_named_examples =
  Oth.test ~name:"read_sensitive_wildcard_versus_named_examples" (fun _ ->
      (* A family rule with one named exception: the exception decides on its own terms instead of
         falling through to the family that covers it. *)
      let all_but_s2 = grant_refusing [ ("s2", false) ] in
      Oth.Assert.true_ (reads_sensitive all_but_s2 ~tenant:"t1" ~state:"s1");
      Oth.Assert.not_true (reads_sensitive all_but_s2 ~tenant:"t1" ~state:"s2");
      (* A rule about a family matches on the prefix, so a longer string is inside it. *)
      Oth.Assert.true_ (reads_sensitive all_but_s2 ~tenant:"t1" ~state:"s2x");
      (* Named first, family after: the answer does not move, because the most specific rule decides
         whichever order the two were written in. *)
      Oth.Assert.true_ (C.equivalent all_but_s2 (grant_refusing [ ("*", true); ("s2", false) ]));
      ())

(* Same claim as properties: whatever the generated rules refuse and what they leave to the wildcard,
   the answer for a pair depends only on the strings, never on how the grant spells them. *)
let prop_read_sensitive_agrees_across_wildcard_and_named_entries =
  Oth.test ~name:"prop_read_sensitive_agrees_across_wildcard_and_named_entries" (fun _ ->
      check
        ~name:"a named refusal reaches its own string alone, and the wildcard answers the rest"
        ~print:(Q.Print.triple print_patterns Q.Print.string Q.Print.string)
        (Q.Gen.triple generated_refusals Gen.text Gen.text)
        (fun (patterns, tenant, state) ->
          let refusals = CCList.map (fun p -> (Sg_caps_trie.Pattern.to_string p, false)) patterns in
          (* Only a string the generated patterns stand for is judged: a name the rules never
             mention cannot carry the claim by accident. *)
          let stands_for text =
            CCList.exists
              (fun pattern -> Sln_list.String.mem text (strings_from_pattern pattern))
              patterns
          in
          (not (stands_for state))
          ||
          let named =
            CCList.exists
              (fun pattern -> Sln_list.String.mem state (strings_from_pattern pattern))
              patterns
          in
          let asked = reads_sensitive (grant_refusing refusals) ~tenant ~state in
          (named && not asked) || ((not named) && asked));
      ())

(* Whatever the meet allows, both operands allow too. Asserted over pairs rather than over the
   whole set, because an [admin] grant answers read_sensitive over the tenants it names by itself,
   so a whole-set claim would rest on admin alone and prove nothing about the stored grant. *)
let read_sensitive_ceiling_never_widens_examples =
  Oth.test ~name:"read_sensitive_ceiling_never_widens_examples" (fun _ ->
      let user = reads ~tenant:"t1" ~state:"s1" in
      Oth.Assert.true_ (reads_sensitive (C.inter user user) ~tenant:"t1" ~state:"s1");
      (* A ceiling naming another state takes the pair away. *)
      Oth.Assert.not_true
        (reads_sensitive (C.inter user (reads ~tenant:"t1" ~state:"s2")) ~tenant:"t1" ~state:"s1");
      (* An admin ceiling covers every state of its tenant, so it narrows nothing there. *)
      Oth.Assert.true_ (reads_sensitive (C.inter user (admin [ "t1" ])) ~tenant:"t1" ~state:"s1");
      (* And it takes nothing from another tenant's grant, which is what makes that claim worth
         pinning: the ceiling reached no state of t1 at all. *)
      Oth.Assert.not_true (reads_sensitive (C.inter user (admin [ "t2" ])) ~tenant:"t1" ~state:"s1");
      ())

let prop_inter_reads_what_both_operands_read =
  Oth.test ~name:"prop_inter_reads_what_both_operands_read" (fun _ ->
      check
        ~name:"every pair the meet allows, both operands read it"
        ~print:
          (Q.Print.pair
             (Q.Print.pair print_caps print_caps)
             (Q.Print.pair print_strings print_strings))
        (Q.Gen.pair (Q.Gen.pair Gen.caps Gen.caps) generated_tenants_and_states)
        (fun ((a, b), (tenant_texts, state_texts)) ->
          let met = C.inter a b in
          CCList.for_all
            (fun tenant ->
              CCList.for_all
                (fun state ->
                  let asked = reads_sensitive met ~tenant ~state in
                  (not asked)
                  || (reads_sensitive a ~tenant ~state && reads_sensitive b ~tenant ~state))
                state_texts)
            tenant_texts);
      ())

(* Joining a grant with nothing leaves it alone, down to the answer for each pair. *)
let prop_union_empty_is_neutral =
  Oth.test ~name:"prop_union_empty_is_neutral" (fun _ ->
      check
        ~name:"union with empty leaves the grant and its read answers alone"
        ~print:(Q.Print.pair print_caps (Q.Print.pair print_strings print_strings))
        (Q.Gen.pair Gen.caps generated_tenants_and_states)
        (fun (caps, (tenant_texts, state_texts)) ->
          C.equivalent (C.union caps C.empty) caps
          && CCList.for_all
               (fun tenant ->
                 CCList.for_all
                   (fun state ->
                     let asked = reads_sensitive caps ~tenant ~state in
                     asked = reads_sensitive (C.union caps C.empty) ~tenant ~state
                     && asked = reads_sensitive (C.union C.empty caps) ~tenant ~state)
                   state_texts)
               tenant_texts);
      ())

(* Two grants written from different texts, judged only on strings their rules stand for. Built
   through rule texts because a grant on paper is a rule text, and the claim below is about the
   strings the rules reach. *)
let caps_with_read_sensitive_of texts =
  {
    C.empty with
    C.read_sensitive = read_sensitive_of_rules [ ("*", CCList.map (fun t -> (t, true)) texts) ];
  }

(* One capability set that reads both pairs, and a stored grant that reads only the first.
   [entails a b] asks whether every pair [b] reads, [a] reads too. *)
let read_sensitive_entails_examples =
  Oth.test ~name:"read_sensitive_entails_examples" (fun _ ->
      let wide =
        C.union (caps_with_read_sensitive_of [ "s1"; "s2" ]) (reads ~tenant:"t1" ~state:"s2")
      in
      let narrow = reads ~tenant:"t1" ~state:"s1" in
      Oth.Assert.true_ (C.entails wide narrow);
      (* The reverse claim fails on the pair only the wider side reads. *)
      Oth.Assert.not_true (C.entails narrow wide);
      ())

(* A stored grant that reads the generated strings in the one tenant the pairs name, and no other
   string: its read set is the domain the claim below judges. *)
let stored_grant state_texts =
  {
    C.empty with
    C.read_sensitive =
      Sg_caps_read_sensitive_grant.make ~tenants:(scope [ "t1" ]) ~states:(scope state_texts);
  }

(* A capability set answers a [Read_sensitive] atom through its read-sensitive grant or through the
   tenants its [admin] grant names, which is what [Sg_caps.effective_read_sensitive] puts together.
   Neither [entails], [union] nor [inter] appears here, so the oracle cannot agree with the product
   by construction. *)
let wider_reads caps ~tenant ~state =
  C.authorizes caps (C.Read_sensitive { tenant; state }) || Scope.mem caps.C.admin tenant

(* Asking [entails] must give the same answer as asking the pairs one at a time. The stored grant
   reads exactly the judged strings, so [entails] asks whether [caps] reads all of them. *)
let prop_read_sensitive_entails_agrees_with_answering_pairs =
  Oth.test ~name:"prop_read_sensitive_entails_agrees_with_answering_pairs" (fun _ ->
      check
        ~name:
          "a capability set entails a stored grant exactly when it reads every pair the grant reads"
        ~print:(Q.Print.pair print_caps print_strings)
        (Q.Gen.pair Gen.caps generated_tenants_and_states
        |> Q.Gen.map (fun (caps, (_, state_texts)) -> (caps, state_texts)))
        (fun (caps, state_texts) ->
          let stored = stored_grant state_texts in
          C.entails caps stored
          = CCList.for_all (fun state -> wider_reads caps ~tenant:"t1" ~state) state_texts);
      ())

(* A set reads every state of a tenant it holds [admin] over without a stored grant, so a
   comparison of two sets is judged on that read too. *)
let read_sensitive_comparison_reads_the_admin_grant_examples =
  Oth.test ~name:"read_sensitive_comparison_reads_the_admin_grant_examples" (fun _ ->
      let token = admin [ "t1" ] in
      Oth.Assert.true_ (reads_sensitive token ~tenant:"t1" ~state:"s1");
      Oth.Assert.not_true (C.entails C.empty token);
      Oth.Assert.true_ (CCList.mem ~eq:CCEqual.poly `Read_sensitive (C.missing C.empty token));
      (* A ceiling that holds the same [admin] covers every state the token reads. *)
      Oth.Assert.List.empty (C.missing (admin [ "t1" ]) token);
      (* The whole tenant, not one state of it: a ceiling over one state still misses the rest. *)
      Oth.Assert.true_
        (CCList.mem
           ~eq:CCEqual.poly
           `Read_sensitive
           (C.missing (reads ~tenant:"t1" ~state:"s1") token));
      ())

let test =
  Oth.parallel
    [
      union_commutative_examples;
      union_negation_in_pattern;
      prop_union_commutative;
      union_associative_examples;
      prop_union_associative;
      union_neutral_examples;
      prop_union_neutral;
      inter_commutative_examples;
      inter_negation_in_pattern;
      prop_inter_commutative;
      inter_associative_examples;
      prop_inter_associative;
      inter_empty_examples;
      prop_inter_empty;
      inter_keeps_admin_apart_examples;
      prop_inter_keeps_admin_apart;
      freeze_examples;
      everything_examples;
      prop_everything;
      entails_transitive_examples;
      prop_entails_transitive;
      equivalent_examples;
      prop_equivalent;
      state_rules_examples;
      prop_state_rules_starts_with_the_star_rule;
      read_sensitive_admin_widening_examples;
      read_sensitive_refusal_is_a_scope_rule_examples;
      read_sensitive_star_versus_named_examples;
      read_sensitive_union_and_inter_examples;
      read_sensitive_ceiling_examples;
      read_sensitive_ceiling_keeps_admin_apart_examples;
      read_sensitive_atom_examples;
      read_sensitive_wildcard_versus_named_examples;
      prop_read_sensitive_agrees_across_wildcard_and_named_entries;
      read_sensitive_ceiling_never_widens_examples;
      prop_inter_reads_what_both_operands_read;
      prop_union_empty_is_neutral;
      read_sensitive_entails_examples;
      prop_read_sensitive_entails_agrees_with_answering_pairs;
      read_sensitive_comparison_reads_the_admin_grant_examples;
    ]

let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> test)

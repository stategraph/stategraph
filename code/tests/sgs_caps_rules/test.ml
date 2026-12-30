(* Unit tests for the pure part of the group-rules engine: condition matching, the single-key JSON
   (de)serialization of [cond], grant evaluation (union of matching rules), and validation.  The
   storage functions ([list_alive]/[add]/[soft_delete]) need a database and are exercised by the
   integration suite, not here. *)

module R = Sgs_caps_rules
module C = Sg_caps
module Q = QCheck2

(* File-local extension of [Oth]: [include] the real runner/assertions, then add domain shorthands
   for the [R.matches] boolean so the rest of the file reads better. *)
module Oth = struct
  include Oth

  let matches cond ~groups = Assert.true_ (R.matches cond ~groups)
  let doesnt_match cond ~groups = Assert.not_true (R.matches cond ~groups)
end

let uid = CCOption.get_exn_or "bad uuid" (Uuidm.of_string "00000000-0000-0000-0000-000000000000")

let rule condition grant =
  let tenant_id = uid in
  let created_at = "" in
  { R.id = uid; tenant_id; created_at; created_by = uid; description = None; condition; grant }

let admin_grant = { C.empty with C.admin = Sg_caps_trie_scope.full }

(* A grant that reads one state of one tenant, for the rules below to carry. *)
let reads tenant state =
  let scope texts = Oth.Assert.ok (Sg_caps_trie_scope.of_strings texts) in
  {
    C.empty with
    C.read_sensitive =
      Sg_caps_read_sensitive_grant.make ~tenants:(scope [ tenant ]) ~states:(scope [ state ]);
  }

let preview_grant =
  {
    C.empty with
    C.preview = { C.modified = Sg_caps_reach.everything; pulled_in = Sg_caps_reach.everything };
  }

(* Whether the sensitive values of that state of that tenant may be read. *)
let reads_sensitive caps ~tenant ~state = C.authorizes caps (C.Read_sensitive { tenant; state })

let cond_matches =
  Oth.test ~name:"cond_matches" (fun _ ->
      Oth.matches (R.Group "eng-*") ~groups:[ "eng-web"; "x" ];
      Oth.doesnt_match (R.Group "sre") ~groups:[ "eng-web" ];
      Oth.matches (R.Group "sre") ~groups:[ "sre" ];
      Oth.matches (R.Any [ R.Group "sre"; R.Group "eng-*" ]) ~groups:[ "eng-web" ];
      Oth.doesnt_match (R.Any [ R.Group "sre"; R.Group "ops" ]) ~groups:[ "eng-web" ];
      Oth.matches
        (R.All [ R.Group "eng-*"; R.Group "contractor" ])
        ~groups:[ "eng-web"; "contractor" ];
      Oth.doesnt_match (R.All [ R.Group "eng-*"; R.Group "contractor" ]) ~groups:[ "eng-web" ];
      Oth.doesnt_match (R.Any []) ~groups:[ "eng-web" ];
      Oth.matches (R.All []) ~groups:[ "eng-web" ];
      ())

(* Property: for any generated [cond], decoding its encoding reproduces it exactly.  This pins the
   two hand-written serializers as mutual inverses over arbitrary trees (the guarantee we forgo by
   not using [@@deriving yojson] (see the module's design note)). *)
let prop_json_roundtrip =
  Oth.test ~name:"prop_json_roundtrip" (fun _ ->
      Q.Test.check_exn
        (Q.Test.make
           ~count:1000
           ~name:"cond json roundtrip: of_yojson (to_yojson c) = Ok c"
           ~print:R.show_cond
           Sgs_caps_rules_gen.cond_gen
           (fun c -> R.cond_of_yojson (R.cond_to_yojson c) = Ok c)))

(* Negative decode cases the round-trip property cannot reach: a wrong operator key and a non-object
   must both be rejected rather than silently accepted. *)
let json_decode_rejects =
  Oth.test ~name:"json_decode_rejects" (fun _ ->
      Oth.Assert.error_pp ~pp:R.pp_cond (R.cond_of_yojson (`Assoc [ ("bogus", `String "x") ]))
      |> ignore;
      Oth.Assert.error_pp ~pp:R.pp_cond (R.cond_of_yojson (`String "nope")) |> ignore)

let eval_union =
  Oth.test ~name:"eval_union" (fun _ ->
      let rules = [ rule (R.Group "platform") admin_grant; rule (R.Group "eng-*") preview_grant ] in
      let reaches_something actions =
        not (Sg_caps_reach.is_empty actions.C.modified && Sg_caps_reach.is_empty actions.C.pulled_in)
      in
      let e_eng = R.eval rules ~groups:[ "eng-web" ] in
      Oth.Assert.all_true
        [ reaches_something e_eng.C.preview; Sg_caps_trie_scope.is_empty e_eng.C.admin ];
      let e_plat = R.eval rules ~groups:[ "platform" ] in
      Oth.Assert.true_ (Sg_caps_trie_scope.is_full e_plat.C.admin);
      Oth.Assert.not_true (reaches_something e_plat.C.preview);
      let e_none = R.eval rules ~groups:[ "random" ] in
      Oth.Assert.true_ (Sg_caps_trie_scope.is_empty e_none.C.admin);
      Oth.Assert.not_true (reaches_something e_none.C.preview);
      (* The join does not depend on the order the rules come in, whatever the grants are. *)
      let both = [ "eng-web"; "platform" ] in
      let fwd = R.eval rules ~groups:both in
      let rev = R.eval (CCList.rev rules) ~groups:both in
      Oth.Assert.true_ (Sg_caps_trie_scope.is_full fwd.C.admin && reaches_something fwd.C.preview);
      Oth.Assert.true_ (C.equivalent fwd rev);
      ())

(* Every matching rule adds its [read-sensitive] grant to the join, and no matching rule can take
   one away. This is the route by which a group grant enters a session. *)
let eval_unions_read_sensitive =
  Oth.test ~name:"eval_unions_read_sensitive" (fun _ ->
      let first = reads "t1" "s1" in
      let second = reads "t1" "s2" in
      let rules = [ rule (R.Group "eng-*") first; rule (R.Group "sre-*") second ] in
      (* Two groups whose conditions match, each granting one state: the join reads both. *)
      let both = R.eval rules ~groups:[ "eng-web"; "sre-oncall" ] in
      Oth.Assert.all_true
        [
          reads_sensitive both ~tenant:"t1" ~state:"s1";
          reads_sensitive both ~tenant:"t1" ~state:"s2";
        ];
      Oth.Assert.not_true (reads_sensitive both ~tenant:"t1" ~state:"s3");
      (* One of the two matches, so only its state is read. *)
      let one = R.eval rules ~groups:[ "eng-web" ] in
      Oth.Assert.true_ (reads_sensitive one ~tenant:"t1" ~state:"s1");
      Oth.Assert.not_true (reads_sensitive one ~tenant:"t1" ~state:"s2");
      (* A condition that matches nothing confers nothing: there is no refusal path here, because a
         non-matching rule contributes nothing rather than subtracting what another added. *)
      let none = R.eval rules ~groups:[ "contractor" ] in
      Oth.Assert.not_true (reads_sensitive none ~tenant:"t1" ~state:"s1");
      Oth.Assert.List.all
        ~pp:(fun fmt r -> R.pp_cond fmt r.R.condition)
        (fun r -> not (R.matches r.R.condition ~groups:[ "x" ]))
        rules;
      ())

let print_caps caps = Format.asprintf "%a" C.pp caps

(* The same join as a property, over grants the generator drew rather than over two hand-written
   ones: [eval] of two matching rules is the union of their grants, and a rule whose condition
   does not match adds nothing to it. The generated grants carry an [read-sensitive] field, so
   the claim is about a grant and not about the fields that answer the same way for every rule. *)
let prop_eval_unions_read_sensitive =
  Oth.test ~name:"prop_eval_unions_read_sensitive" (fun _ ->
      let condition = R.Group "eng-web" in
      let groups = [ "eng-web" ] in
      Q.Test.check_exn
        (Q.Test.make
           ~count:200
           ~name:
             "two matching rules join their grants with union, and a non-matching one adds nothing"
           ~print:(Q.Print.pair print_caps print_caps)
           (Q.Gen.pair Sgs_caps_rules_gen.grant Sgs_caps_rules_gen.grant)
           (fun (first, second) ->
             let alone = R.eval [ rule condition first ] ~groups in
             let joined = R.eval [ rule condition first; rule condition second ] ~groups in
             let unmatched = R.eval [ rule condition first; rule (R.Group "sre") second ] ~groups in
             C.equivalent alone first
             && C.equivalent joined (C.union first second)
             && C.equivalent unmatched first)))

let validate =
  Oth.test ~name:"validate" (fun _ ->
      Oth.Assert.error_pp
        ~pp:(fun fmt () -> Format.pp_print_string fmt "ok")
        (R.validate_cond (R.All [ R.Group "ok"; R.Group "a**" ]))
      |> ignore;
      Oth.Assert.ok_pp
        ~pp:Format.pp_print_string
        (R.validate_cond (R.Any [ R.Group "eng-*"; R.Group "sre" ]));
      ())

let test =
  Oth.parallel
    [
      cond_matches;
      prop_json_roundtrip;
      json_decode_rejects;
      eval_union;
      eval_unions_read_sensitive;
      prop_eval_unions_read_sensitive;
      validate;
    ]

let () =
  Random.self_init ();
  Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> test)

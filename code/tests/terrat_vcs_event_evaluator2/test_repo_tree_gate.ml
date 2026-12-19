(* The decision a staleness comparison takes about a commit whose stored tree it needs (RFD 2356).
   The comparison reads only stored trees, thus with the tree builder on a tree read from the forge
   does not answer, and a caller that must answer now gives up instead of fetching. *)

module Gate = Terrat_vcs_event_evaluator2.Repo_tree_gate

(* [label] says what the case is.  [Oth.Assert.eq] prints both values when they differ, and the
   label goes on the line before them. *)
let assert_decision label expected ~missing_tree ~tree_builder ~built =
  let actual = Gate.decide ~missing_tree ~tree_builder ~built in
  if not (Gate.equal expected actual) then Format.eprintf "%s@." label;
  Oth.Assert.eq ~eq:Gate.equal ~pp:Gate.pp expected actual

let test_rows =
  Oth.test
    ~name:"tree gate: a stored tree is used, and a missing one either fetches or gives up"
    (fun _ ->
      assert_decision
        "a stored tree is used"
        Gate.Use
        ~missing_tree:`Fetch
        ~tree_builder:true
        ~built:true;
      assert_decision
        "a stored tree is used with the tree builder off"
        Gate.Use
        ~missing_tree:`Fetch
        ~tree_builder:false
        ~built:true;
      assert_decision
        "`Unknown gives up on a missing tree"
        Gate.Give_up
        ~missing_tree:`Unknown
        ~tree_builder:false
        ~built:false;
      assert_decision
        "the tree builder gives up on a missing tree"
        Gate.Give_up
        ~missing_tree:`Fetch
        ~tree_builder:true
        ~built:false;
      assert_decision
        "the forge answers a missing tree with the tree builder off"
        Gate.Fetch
        ~missing_tree:`Fetch
        ~tree_builder:false
        ~built:false;
      ())

let assert_dest_head label expected ~dest_head pairs =
  let eq = CCOption.equal CCString.equal in
  let actual = Gate.dest_head_to_store ~dest_head pairs in
  if not (eq expected actual) then Format.eprintf "%s@." label;
  Oth.Assert.eq ~eq ~pp:(CCOption.pp Format.pp_print_string) expected actual

(* A pull request plans two dirspaces at [c1], its last push [h] changes one of them, and it merges
   as [m].  The plan that ran at [h] is compared with [h], and the plan carried from [c1] is
   compared with [m].  Only the push event of [m] stores the tree of [m], and the apply after the
   merge compares before that event is done. *)
let c1 = "c1c1c1c"
let h = "hhhhhhh"
let m = "mmmmmmm"

let test_merged_carried_plan =
  Oth.test
    ~name:"tree gate: the carried plan of a merged pull request reads the tree of the merge commit"
    (fun _ ->
      assert_dest_head
        "the carried plan is compared with the merge commit"
        (Some m)
        ~dest_head:(Some m)
        [ (c1, m); (h, h) ];
      assert_decision
        "the apply after the merge reads the tree the push event did not store yet"
        Gate.Fetch
        ~missing_tree:`Fetch
        ~tree_builder:false
        ~built:false;
      assert_decision
        "the tree the push event stored is used"
        Gate.Use
        ~missing_tree:`Fetch
        ~tree_builder:false
        ~built:true;
      assert_decision
        "with the tree builder on the apply does not wait for a tree"
        Gate.Give_up
        ~missing_tree:`Fetch
        ~tree_builder:true
        ~built:false;
      ())

let test_dest_head_not_stored =
  Oth.test ~name:"tree gate: no tree is stored when no pair reads the destination head" (fun _ ->
      assert_dest_head
        "every plan of the merged pull request ran at its head"
        None
        ~dest_head:(Some m)
        [ (h, h) ];
      assert_dest_head
        "a run at the destination head is compared with itself"
        None
        ~dest_head:(Some m)
        [ (m, m) ];
      assert_dest_head
        "an open pull request has no destination head to compare with"
        None
        ~dest_head:None
        [ (c1, h) ];
      assert_dest_head "no run, no pair" None ~dest_head:(Some m) [];
      ())

let test_dest_head_from_side =
  Oth.test ~name:"tree gate: the destination head is stored on either side of a pair" (fun _ ->
      assert_dest_head
        "a pair that starts at the destination head"
        (Some m)
        ~dest_head:(Some m)
        [ (m, h) ];
      ())

let assert_after_fetch label expected ~fetch_failure fetched =
  let eq = CCResult.equal ~err:CCString.equal Gate.equal in
  let actual = Gate.after_fetch ~fetch_failure fetched in
  if not (eq expected actual) then Format.eprintf "%s@." label;
  Oth.Assert.eq ~eq ~pp:(CCResult.pp' Gate.pp Format.pp_print_string) expected actual

(* The apply after a merge reads the tree of the merge commit before it compares.  When that read
   or the store fails, the tree is not stored: the pair is not compared, which is the safe answer,
   and the evaluation goes on.  Any other caller gets the error. *)
let test_after_fetch =
  Oth.test ~name:"tree gate: a fetch that failed gives up or fails, as the caller says" (fun _ ->
      assert_after_fetch
        "a tree that was read and stored is used"
        (Ok Gate.Use)
        ~fetch_failure:`Give_up
        (Ok ());
      assert_after_fetch
        "a tree that was read and stored is used by a caller that fails too"
        (Ok Gate.Use)
        ~fetch_failure:`Fail
        (Ok ());
      assert_after_fetch
        "the tree of the merge commit was not read: the pair is not compared"
        (Ok Gate.Give_up)
        ~fetch_failure:`Give_up
        (Error "forge");
      assert_after_fetch
        "any other caller gets the error"
        (Error "forge")
        ~fetch_failure:`Fail
        (Error "forge");
      ())

(* A caller that goes on after a store that failed needs the transaction of the evaluation to
   stay usable, thus its store runs in a savepoint.  A caller that gives the error back fails
   the transaction, and its store stays a plain part of it. *)
let test_store_scope =
  Oth.test
    ~name:"tree gate: the store runs in a savepoint only for a caller that gives up"
    (fun _ ->
      let check expected ~fetch_failure =
        Oth.Assert.eq
          ~eq:Gate.equal_store
          ~pp:Gate.pp_store
          expected
          (Gate.store_scope ~fetch_failure)
      in
      check Gate.In_savepoint ~fetch_failure:`Give_up;
      check Gate.In_transaction ~fetch_failure:`Fail;
      ())

(* The selection runs more than one time in an evaluation: the apply path asks for it twice.  The
   tree of the merge commit is read at most one time, and an attempt that failed is not made
   again. *)
let test_prefetch_once =
  Oth.test ~name:"tree gate: an evaluation tries to store the destination head one time" (fun _ ->
      let check label expected prefetch ~dest_head pairs =
        let eq = CCOption.equal CCString.equal in
        let actual = Gate.dest_head_to_prefetch prefetch ~dest_head pairs in
        if not (eq expected actual) then Format.eprintf "%s@." label;
        Oth.Assert.eq ~eq ~pp:(CCOption.pp Format.pp_print_string) expected actual
      in
      check
        "the first selection stores the tree of the merge commit"
        (Some m)
        Gate.Not_attempted
        ~dest_head:(Some m)
        [ (c1, m); (h, h) ];
      check
        "the second selection does not try again"
        None
        Gate.Attempted
        ~dest_head:(Some m)
        [ (c1, m); (h, h) ];
      check
        "a first selection with no pair that reads the merge commit tries nothing"
        None
        Gate.Not_attempted
        ~dest_head:(Some m)
        [ (h, h) ];
      check "an open pull request tries nothing" None Gate.Not_attempted ~dest_head:None [ (c1, h) ];
      ())

let test =
  Oth.parallel
    [
      test_store_scope;
      test_prefetch_once;
      test_rows;
      test_merged_carried_plan;
      test_dest_head_not_stored;
      test_dest_head_from_side;
      test_after_fetch;
    ]

let () =
  Random.self_init ();
  Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> test)

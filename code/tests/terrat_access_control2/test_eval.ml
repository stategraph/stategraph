(* Tests of the policy evaluation of [Terrat_access_control2.Make]. The provider is a stub: a
   client says how each user answers each rule, and records each rule the engine asks. A real
   provider asks the VCS, which takes about 0.3 seconds on GitHub for a team or a role, so the
   number of rules asked is the cost of an evaluation. *)

module Oth_abb = Oth_abb.Make (Abb)
module Ac = Terrat_base_repo_config_v1.Access_control
module Ac2 = Terrat_access_control2
module V1 = Terrat_base_repo_config_v1

module Client = struct
  type t = {
    answer : string -> Ac.Match.t -> (bool, [ `Error ]) result;
    asked : string list ref;
  }
end

module Engine = Ac2.Make (struct
  type client = Client.t
  type repo = unit

  let query ~request_id:_ client () user rule =
    client.Client.asked := (user ^ " " ^ Ac.Match.to_string rule) :: !(client.Client.asked);
    match client.Client.answer user rule with
    | Ok answer -> Abbs_fc.return_ok answer
    | Error `Error -> Abbs_fc.return_err `Error

  let is_ci_changed ~request_id:_ _ () _ = Abbs_fc.return_ok false
end)

let config =
  lazy
    (Oth.Assert.ok_show
       ~show:Terrat_config.show_err
       (Terrat_config.of_env (fun key ->
            Sln_list.String.assoc_opt
              key
              [
                ("DB_HOST", "localhost");
                ("DB_NAME", "terrateam");
                ("DB_PASS", "terrateam");
                ("DB_USER", "terrateam");
                ("TERRAT_API_BASE", "https://app.example.com/api");
                ("TERRAT_PYTHON_EXEC", "/usr/bin/python3");
                ("TERRAT_UI_BASE", "https://app.example.com");
              ])))

let ctx client user =
  Engine.Ctx.make ~request_id:"test" ~client ~config:(Lazy.force config) ~repo:() ~user ()

let dir_of change = change.Terrat_change_match3.Dirspace_config.dirspace.Terrat_dirspace.dir

(* The dirspace configs of [dirs], a list of (directory, tags), each directory with one Terraform
   file, sorted by directory. *)
let dirspace_configs dirs =
  let files = CCList.map (fun (dir, _) -> dir ^ "/main.tf") dirs in
  let raw =
    Oth.Assert.ok
      (V1.of_version_1_json
         (`Assoc
            [
              ( "dirs",
                `Assoc
                  (CCList.map
                     (fun (dir, tags) ->
                       (dir, `Assoc [ ("tags", `List (CCList.map (fun tag -> `String tag) tags)) ]))
                     dirs) );
            ]))
  in
  let derived =
    Oth.Assert.ok
      (V1.derive
         ~ctx:(V1.Ctx.make ~dest_branch:"main" ~branch:"main" ())
         ~index:V1.Index.empty
         ~file_list:files
         raw)
  in
  let config =
    Oth.Assert.ok (Terrat_change_match3.synthesize_config ~index:V1.Index.empty derived)
  in
  Terrat_change_match3.match_diff_list
    config
    (CCList.map (fun filename -> Terrat_change.Diff.Change { filename }) files)
  |> CCList.flatten
  |> CCList.sort (fun a b -> CCString.compare (dir_of a) (dir_of b))

let policy tag_query policy =
  { Ac2.Policy.tag_query = Oth.Assert.ok (Terrat_tag_query.of_string tag_query); policy }

let denied { Ac2.R.Deny.change_match; policy } =
  match policy with
  | Some policy ->
      dir_of change_match ^ " " ^ CCString.concat "," (CCList.map Ac.Match.to_string policy)
  | None -> dir_of change_match ^ " no policy"

let eval client user policies changes =
  let open Abb.Future.Infix_monad in
  Engine.eval (ctx client user) policies changes >>| Oth.Assert.ok_pp ~pp:Ac2.pp_err

(* alice is in no team and maintains the repository. *)
let alice _user = function
  | Ac.Match.Team _ -> Ok false
  | Ac.Match.(User _ | Role _ | Any) -> Ok true

let test_each_rule_is_asked_once =
  Oth_abb.test ~name:"each rule is asked once, whatever the number of directories" (fun () ->
      let client = { Client.answer = alice; asked = ref [] } in
      let changes =
        dirspace_configs (CCList.init 400 (fun i -> (Printf.sprintf "envs/e%03d" i, [])))
      in
      let open Abb.Future.Infix_monad in
      eval client "alice" [ policy "" Ac.Match.[ Team "platform"; Role "maintain" ] ] changes
      >>| fun { Ac2.R.pass; deny } ->
      Oth.Assert.List.length ~expected:400 pass;
      Oth.Assert.List.empty deny;
      Oth.Assert.String_list.eq
        ~expected:[ "alice team:platform"; "alice role:maintain" ]
        ~actual:(CCList.rev !(client.Client.asked));
      ())

let test_first_matching_policy_decides =
  Oth_abb.test
    ~name:"the first policy whose tag query matches decides, and no match denies"
    (fun () ->
      let client = { Client.answer = alice; asked = ref [] } in
      let changes =
        dirspace_configs
          [
            ("envs/a", [ "prod" ]);
            ("envs/b", [ "staging" ]);
            ("envs/c", []);
            ("envs/d", [ "prod"; "staging" ]);
          ]
      in
      let open Abb.Future.Infix_monad in
      eval
        client
        "alice"
        [ policy "prod" Ac.Match.[ Team "sre" ]; policy "staging" Ac.Match.[ Role "write" ] ]
        changes
      >>| fun { Ac2.R.pass; deny } ->
      Oth.Assert.String_list.eq ~expected:[ "envs/b" ] ~actual:(CCList.map dir_of pass);
      Oth.Assert.String_list.eq
        ~expected:[ "envs/d team:sre"; "envs/c no policy"; "envs/a team:sre" ]
        ~actual:(CCList.map denied deny);
      ())

let test_a_passing_rule_ends_the_list =
  Oth_abb.test ~name:"the rules after the first one that passes are not asked" (fun () ->
      let client = { Client.answer = alice; asked = ref [] } in
      let changes = dirspace_configs [ ("envs/a", []) ] in
      let open Abb.Future.Infix_monad in
      eval client "alice" [ policy "" Ac.Match.[ User "alice"; Team "platform" ] ] changes
      >>| fun { Ac2.R.pass; deny } ->
      Oth.Assert.String_list.eq ~expected:[ "envs/a" ] ~actual:(CCList.map dir_of pass);
      Oth.Assert.List.empty deny;
      Oth.Assert.String_list.eq
        ~expected:[ "alice user:alice" ]
        ~actual:(CCList.rev !(client.Client.asked));
      ())

let test_an_error_fails_the_evaluation =
  Oth_abb.test ~name:"a rule that cannot be answered fails the evaluation" (fun () ->
      let client =
        {
          Client.answer =
            (fun _user -> function
              | Ac.Match.Team _ -> Error `Error
              | Ac.Match.(User _ | Role _ | Any) -> Ok true);
          asked = ref [];
        }
      in
      let changes = dirspace_configs [ ("envs/a", []); ("envs/b", []) ] in
      let open Abb.Future.Infix_monad in
      Engine.eval (ctx client "alice") [ policy "" Ac.Match.[ Team "platform" ] ] changes
      >>| fun result ->
      let `Error = Oth.Assert.error result in
      Oth.Assert.String_list.eq
        ~expected:[ "alice team:platform" ]
        ~actual:(CCList.rev !(client.Client.asked));
      ())

let test =
  Oth_abb.parallel
    [
      test_each_rule_is_asked_once;
      test_first_matching_policy_decides;
      test_a_passing_rule_ends_the_list;
      test_an_error_fails_the_evaluation;
    ]

let () =
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Abbs_fc.return_ok ())
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () -> test)

let selected ?override_path workflows =
  CCOption.map (fun (id, _, _) -> id) (Terrat_github.Workflow.select ?override_path workflows)

(* A compile-only proof that [create] accepts a supplied [io]. The partial application is
   intentional: [Terrat_config.Github.t] is abstract and this suite holds no config or
   authorization value, so the remaining positional arguments stay unapplied. *)
let _io =
  Terrat_github.create
    ~io:
      (Githubc2_abb.make_io
         ~cache:
           (Githubc2_abb.Api_cache.create
              ~capacity_mb:1
              ~capacity_404_kb:1024
              ~ttl_404_seconds:60
              ())
         ~installation_id:1
         ())

let assert_selected ~expected actual = Oth.Assert.true_ (CCOption.equal CCInt.equal expected actual)
let terrateam = (1, "Terrateam Workflow", ".github/workflows/terrateam.yml")
let stategraph = (2, "Stategraph", ".github/workflows/stategraph.yml")
let unrelated = (3, "CI", ".github/workflows/ci.yml")

let test_workflow_old_name =
  Oth.test ~name:"the Terrateam workflow name matches" (fun _ ->
      assert_selected
        ~expected:(Some 1)
        (selected [ unrelated; (1, "Terrateam Workflow", ".github/workflows/other.yml") ]);
      ())

let test_workflow_old_path =
  Oth.test ~name:"the terrateam.yml path matches" (fun _ ->
      assert_selected
        ~expected:(Some 1)
        (selected [ unrelated; (1, "Other", ".github/workflows/terrateam.yml") ]);
      ())

let test_workflow_new_name =
  Oth.test ~name:"the Stategraph workflow name matches" (fun _ ->
      assert_selected
        ~expected:(Some 2)
        (selected [ unrelated; (2, "Stategraph", ".github/workflows/other.yml") ]);
      assert_selected
        ~expected:(Some 2)
        (selected [ terrateam; (2, "Stategraph", ".github/workflows/other.yml") ]);
      ())

let test_workflow_new_path =
  Oth.test ~name:"the stategraph.yml path matches" (fun _ ->
      assert_selected
        ~expected:(Some 2)
        (selected [ unrelated; (2, "Other", ".github/workflows/stategraph.yml") ]);
      ())

let test_workflow_neither =
  Oth.test ~name:"an unrelated workflow does not match" (fun _ ->
      assert_selected ~expected:None (selected [ unrelated ]);
      ())

let test_workflow_prefers_stategraph =
  Oth.test ~name:"the Stategraph workflow wins when both are present" (fun _ ->
      assert_selected ~expected:(Some 2) (selected [ terrateam; stategraph ]);
      assert_selected ~expected:(Some 2) (selected [ stategraph; terrateam ]);
      ())

let test_workflow_override_path =
  Oth.test ~name:"an override path selects that path alone" (fun _ ->
      assert_selected
        ~expected:(Some 1)
        (selected ~override_path:".github/workflows/terrateam.yml" [ stategraph; terrateam ]);
      assert_selected
        ~expected:None
        (selected ~override_path:".github/workflows/custom.yml" [ stategraph; terrateam ]);
      ())

module Di = Terrat_github.Dispatch_inputs

let declared_of_yaml yaml =
  match Jsonu.of_yaml_string yaml with
  | Ok json -> CCList.map Di.name (Di.declared json)
  | Error (`Yaml_decode_err err) -> Oth.Assert.false_ ("yaml did not decode: " ^ err)

let assert_names ~expected actual = Oth.Assert.String_list.eq ~expected ~actual

let workflow_with_inputs =
  {|name: 'Terrateam Workflow'
run-name: '${{ inputs.run-type }} ${{ inputs.dirspaces }}'
on:
  workflow_dispatch:
    inputs:
      work-token:
        required: true
      api-base-url:
        description: 'API Base URL'
      run-type:
        default: ''
      dirspaces:
        default: ''
jobs:
  terrateam:
    runs-on: ubuntu-latest
    steps: []
|}

let test_declared_reads_dispatch_inputs =
  Oth.test ~name:"declared reads the title inputs of workflow_dispatch" (fun _ ->
      assert_names ~expected:[ "run-type"; "dirspaces" ] (declared_of_yaml workflow_with_inputs);
      ())

let test_declared_without_inputs =
  Oth.test ~name:"declared is empty without workflow_dispatch inputs" (fun _ ->
      assert_names ~expected:[] (declared_of_yaml "on: workflow_dispatch\njobs: {}\n");
      assert_names ~expected:[] (declared_of_yaml "on: [push, workflow_dispatch]\njobs: {}\n");
      assert_names ~expected:[] (declared_of_yaml "on:\n  workflow_dispatch:\njobs: {}\n");
      assert_names ~expected:[] (declared_of_yaml "name: x\njobs: {}\n");
      ())

let test_declared_ignores_other_inputs =
  Oth.test ~name:"declared ignores inputs that are not title inputs" (fun _ ->
      assert_names
        ~expected:[]
        (declared_of_yaml
           "on:\n\
           \  workflow_dispatch:\n\
           \    inputs:\n\
           \      work-token:\n\
           \      environment:\n\
            jobs: {}\n");
      ())

let dirspace ?(workspace = "default") dir = { Terrat_dirspace.dir; workspace }

let test_dirspaces_format =
  Oth.test ~name:"dirspaces names dirs, non-default workspaces and the rest" (fun _ ->
      assert_names ~expected:[ "" ] [ Di.dirspaces [] ];
      assert_names
        ~expected:[ "dev/app, prod/app:blue" ]
        [ Di.dirspaces [ dirspace "dev/app"; dirspace ~workspace:"blue" "prod/app" ] ];
      assert_names
        ~expected:[ "a, b, c +2 more" ]
        [ Di.dirspaces (CCList.map dirspace [ "a"; "b"; "c"; "d"; "e" ]) ];
      assert_names ~expected:[ "a, b, c" ] [ Di.dirspaces (CCList.map dirspace [ "a"; "b"; "c" ]) ];
      ())

let () =
  Oth.run
    ~file:__FILE__
    ~setup:(fun () -> Ok ())
    ~teardown:(fun _ -> ())
    (fun _ ->
      Oth.serial
        [
          test_workflow_old_name;
          test_workflow_old_path;
          test_workflow_new_name;
          test_workflow_new_path;
          test_workflow_neither;
          test_workflow_prefers_stategraph;
          test_workflow_override_path;
          test_declared_reads_dispatch_inputs;
          test_declared_without_inputs;
          test_declared_ignores_other_inputs;
          test_dirspaces_format;
        ])

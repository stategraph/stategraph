(* Tests of [Terrat_change_match3.roots] against its definition: a dirspace is a root when its
   matcher accepts one of the files. The roots come in the order of the name of the first directory
   that holds such a file, then in the order of the dirspace, and the list is in the reverse of that
   order. *)

module Q = QCheck2
module Dirspace_config = Terrat_change_match3.Dirspace_config

let ctx = Terrat_base_repo_config_v1.Ctx.make ~dest_branch:"main" ~branch:"main" ()

(* The configuration of [dirs], a list of (directory, file patterns), for a repository of [files]. *)
let config dirs files =
  let module V1 = Terrat_base_repo_config_v1 in
  let raw =
    Oth.Assert.ok
      (V1.of_version_1_json
         (`Assoc
            [
              ( "dirs",
                `Assoc
                  (CCList.map
                     (fun (dir, patterns) ->
                       ( dir,
                         `Assoc
                           [
                             ( "when_modified",
                               `Assoc
                                 [
                                   ( "file_patterns",
                                     `List (CCList.map (fun pattern -> `String pattern) patterns) );
                                 ] );
                           ] ))
                     dirs) );
            ]))
  in
  let derived =
    Oth.Assert.ok_pp
      ~pp:V1.pp_derive_err
      (V1.derive ~ctx ~index:V1.Index.empty ~file_list:files raw)
  in
  Oth.Assert.ok (Terrat_change_match3.synthesize_config ~index:V1.Index.empty derived)

let diff files = CCList.map (fun filename -> Terrat_change.Diff.Change { filename }) files

let roots config files =
  CCList.map
    (fun dirspace_config -> dirspace_config.Dirspace_config.dirspace)
    (Terrat_change_match3.roots config (diff files))

let expected_roots config files =
  Terrat_change_match3.Config.dirspace_configs config
  |> Terrat_data.Dirspace_map.to_list
  |> CCList.filter_map (fun (dirspace, dirspace_config) ->
      files
      |> CCList.filter dirspace_config.Dirspace_config.file_pattern_matcher
      |> CCList.map Filename.dirname
      |> Sln_list.String.sort
      |> CCList.head_opt
      |> CCOption.map (fun dir -> (dir, dirspace)))
  |> CCList.sort (fun a b -> CCOrd.pair CCString.compare Terrat_dirspace.compare b a)
  |> CCList.map snd

let show_dirspaces dirspaces = CCString.concat " " (CCList.map Terrat_dirspace.show dirspaces)

let test_roots_example =
  Oth.test ~name:"roots come by their first directory, then by dirspace, last first" (fun _ ->
      (* envs/dev holds no Terraform file, so only its module pattern makes it a root, in
         modules/net.  modules/net holds a Terraform file, so it is a dirspace too. *)
      let files = [ "envs/dev/README.md"; "envs/prod/main.tf"; "modules/net/main.tf" ] in
      let config =
        config
          [
            ("envs/dev", [ "${DIR}/*.tf"; "modules/net/**/*.tf" ]); ("envs/prod", [ "${DIR}/*.tf" ]);
          ]
          files
      in
      Oth.Assert.Eq.string
        ~expected:(show_dirspaces (expected_roots config files))
        ~actual:(show_dirspaces (roots config files));
      Oth.Assert.String_list.eq
        ~expected:[ "modules/net"; "envs/dev"; "envs/prod" ]
        ~actual:(CCList.map (fun ds -> ds.Terrat_dirspace.dir) (roots config files));
      ())

module Gen = struct
  (* Segments that start one another, so that the files and the patterns often share the start of
     a directory without sharing the directory. *)
  let segment = Q.Gen.oneof_list [ "a"; "ab"; "b" ]
  let dir = Q.Gen.map (CCString.concat "/") (Q.Gen.list_size (Q.Gen.int_range 1 3) segment)

  let file =
    Q.Gen.map2
      (fun dirs name -> CCString.concat "/" (dirs @ [ name ]))
      (Q.Gen.list_size (Q.Gen.int_bound 3) segment)
      (Q.Gen.oneof_list [ "main.tf"; "x.tfvars"; "README.md"; "ab.tf" ])

  let pattern =
    Q.Gen.oneof
      [
        Q.Gen.oneof_list [ "${DIR}/*.tf"; "${DIR}/**/*.tf"; "**/*.md"; "*.tf"; "a*" ];
        Q.Gen.map (fun dir -> dir ^ "/**") dir;
        Q.Gen.map (fun dir -> dir ^ "/*.tf") dir;
        Q.Gen.map (fun dir -> dir ^ "*") dir;
        Q.Gen.map (fun dir -> dir ^ "/main.tf") dir;
        Q.Gen.map (fun dir -> "!" ^ dir ^ "/x.tfvars") dir;
        Q.Gen.map (fun dir -> "!" ^ dir ^ "/**") dir;
      ]

  let dirs =
    Q.Gen.map
      (CCList.sort_uniq ~cmp:(fun (a, _) (b, _) -> CCString.compare a b))
      (Q.Gen.list_size
         (Q.Gen.int_bound 6)
         (Q.Gen.pair dir (Q.Gen.list_size (Q.Gen.int_bound 4) pattern)))

  let files = Q.Gen.list_size (Q.Gen.int_bound 12) file
end

let test_roots_definition =
  Oth.test
    ~name:"roots are the dirspaces that accept a file, in the order of the definition"
    (fun _ ->
      Q.Test.check_exn
        ~rand:(Random.State.make_self_init ())
        (Q.Test.make
           ~count:2000
           ~name:"roots"
           ~print:Q.Print.(pair (list (pair string (list string))) (list string))
           (Q.Gen.pair Gen.dirs Gen.files)
           (fun (dirs, files) ->
             let config = config dirs files in
             CCList.equal Terrat_dirspace.equal (expected_roots config files) (roots config files)));
      ())

let test = Oth.parallel [ test_roots_example; test_roots_definition ]
let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> test)

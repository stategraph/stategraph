let with_temp_dir = Abb_test_tmpdir.with_temp_dir
let write_script = Abb_test_tmpdir.write_script

let assert_search ~expected actual =
  Oth.Assert.eq ~eq:Abb_spawn.Path_search.equal ~pp:Abb_spawn.Path_search.pp expected actual

let test_search_reads_the_child_environment =
  Oth.test
    ~name:"the search reads the PATH of the child environment and finds its program"
    (fun _ ->
      with_temp_dir "abb-spawn-search-child" (fun dir ->
          write_script dir "abb_spawn_search_prog" "#!/bin/sh\n";
          assert_search
            ~expected:
              {
                Abb_spawn.Path_search.path = "/abb-spawn-nonexistent:" ^ dir;
                source = Abb_spawn.Path_search.Child_env;
                hit = Abb_spawn.Path_search.Executable (Filename.concat dir "abb_spawn_search_prog");
              }
            (Abb_spawn.Path_search.run
               ~env:(Some [ ("PATH", "/abb-spawn-nonexistent:" ^ dir) ])
               ~dir:"/"
               "abb_spawn_search_prog")))

let test_search_of_a_child_environment_without_path =
  Oth.test ~name:"the search of a child environment without PATH reads the default PATH" (fun _ ->
      assert_search
        ~expected:
          {
            Abb_spawn.Path_search.path = "/bin:/usr/bin";
            source = Abb_spawn.Path_search.Default;
            hit = Abb_spawn.Path_search.Not_found;
          }
        (Abb_spawn.Path_search.run
           ~env:(Some [ ("ABB_SPAWN_TEST", "1") ])
           ~dir:"/"
           "abb_spawn_nonexistent_prog"))

let test_search_without_a_child_environment =
  Oth.test ~name:"the search without a child environment reads the PATH of this process" (fun _ ->
      let path = Oth.Assert.some ~fail_msg:"PATH must be set" (Sys.getenv_opt "PATH") in
      assert_search
        ~expected:
          {
            Abb_spawn.Path_search.path;
            source = Abb_spawn.Path_search.Process_env;
            hit = Abb_spawn.Path_search.Not_found;
          }
        (Abb_spawn.Path_search.run ~env:None ~dir:"/" "abb_spawn_nonexistent_prog"))

let test_search_reports_a_file_without_the_execute_bit =
  Oth.test ~name:"the search reports a file on PATH without the execute bit" (fun _ ->
      with_temp_dir "abb-spawn-search-noexec" (fun dir ->
          write_script dir "abb_spawn_search_prog" "#!/bin/sh\n";
          Unix.chmod (Filename.concat dir "abb_spawn_search_prog") 0o644;
          assert_search
            ~expected:
              {
                Abb_spawn.Path_search.path = dir;
                source = Abb_spawn.Path_search.Child_env;
                hit =
                  Abb_spawn.Path_search.Not_executable (Filename.concat dir "abb_spawn_search_prog");
              }
            (Abb_spawn.Path_search.run
               ~env:(Some [ ("PATH", dir) ])
               ~dir:"/"
               "abb_spawn_search_prog")))

let test_spawn_error_of_a_prog_with_a_slash =
  Oth.test ~name:"the spawn error of a program with a slash holds no PATH search" (fun _ ->
      Oth.Assert.eq
        ~eq:Abb_spawn.Spawn_error.equal
        ~pp:Abb_spawn.Spawn_error.pp
        {
          Abb_spawn.Spawn_error.errno = Unix.ENOENT;
          prog = "./abb_spawn_prog";
          cwd = Some "/work";
          search = None;
        }
        (Abb_spawn.Spawn_error.make
           ~errno:Unix.ENOENT
           ~prog:"./abb_spawn_prog"
           ~env:(Some [ ("PATH", "/bin") ])
           ~cwd:(Some "/work")))

let test_spawn_error_text =
  Oth.test ~name:"the text of a spawn error names the PATH search and the cwd" (fun _ ->
      let found =
        {
          Abb_spawn.Spawn_error.errno = Unix.ENOENT;
          prog = "git";
          cwd = Some "/work/repo";
          search =
            Some
              {
                Abb_spawn.Path_search.path = "/usr/local/bin:/opt/homebrew/bin";
                source = Abb_spawn.Path_search.Child_env;
                hit = Abb_spawn.Path_search.Executable "/opt/homebrew/bin/git";
              };
        }
      in
      Oth.Assert.Eq.string
        ~expected:
          {|spawn of "git" failed: No such file or directory; PATH search (PATH of the child environment: /usr/local/bin:/opt/homebrew/bin): found /opt/homebrew/bin/git; cwd=/work/repo|}
        ~actual:(Printexc.to_string (Abb_spawn.Spawn_failed found));
      Oth.Assert.Eq.string
        ~expected:
          {|spawn of "git" failed: No such file or directory; PATH search (no PATH, the default: /bin:/usr/bin): not found; cwd=the directory of this process|}
        ~actual:
          (Abb_spawn.Spawn_error.to_string
             {
               found with
               Abb_spawn.Spawn_error.cwd = None;
               search =
                 Some
                   {
                     Abb_spawn.Path_search.path = "/bin:/usr/bin";
                     source = Abb_spawn.Path_search.Default;
                     hit = Abb_spawn.Path_search.Not_found;
                   };
             });
      Oth.Assert.Eq.string
        ~expected:
          "spawn of \"/opt/git\" failed: Permission denied; not searched on PATH; cwd=/work/repo"
        ~actual:
          (Abb_spawn.Spawn_error.to_string
             {
               found with
               Abb_spawn.Spawn_error.errno = Unix.EACCES;
               prog = "/opt/git";
               search = None;
             }))

(* G1: the search of a bare program, and the two failures it raises. The suite had covered
   [Path_search.run] and [Spawn_error] only. *)
let test_find_on_path_answers_the_executable =
  Oth.test ~name:"find_on_path answers the executable file of a PATH entry" (fun _ ->
      with_temp_dir "abb-spawn-find" (fun dir ->
          write_script dir "abb_spawn_find_prog" "#!/bin/sh\n";
          Oth.Assert.Eq.string
            ~expected:(Filename.concat dir "abb_spawn_find_prog")
            ~actual:
              (Abb_spawn.find_on_path
                 ~env:(Some [ ("PATH", dir) ])
                 ~cwd:(Some "/")
                 "abb_spawn_find_prog")))

let test_find_on_path_raises_enoent =
  Oth.test
    ~name:"find_on_path raises ENOENT on execve for a program that no PATH entry holds"
    (fun _ ->
      with_temp_dir "abb-spawn-find-none" (fun dir ->
          match
            Abb_spawn.find_on_path
              ~env:(Some [ ("PATH", dir) ])
              ~cwd:(Some "/")
              "abb_spawn_find_none"
          with
          | file -> Oth.Assert.false_ ("expected ENOENT on execve, got " ^ file)
          | exception Unix.Unix_error (Unix.ENOENT, "execve", p) ->
              Oth.Assert.Eq.string ~expected:"abb_spawn_find_none" ~actual:p
          | exception exn ->
              Oth.Assert.false_ ("expected ENOENT on execve, got " ^ Printexc.to_string exn)))

let test_find_on_path_raises_eacces =
  Oth.test ~name:"find_on_path raises EACCES on execve for a file without the execute bit" (fun _ ->
      with_temp_dir "abb-spawn-find-noexec" (fun dir ->
          write_script dir "abb_spawn_find_prog" "#!/bin/sh\n";
          Unix.chmod (Filename.concat dir "abb_spawn_find_prog") 0o644;
          match
            Abb_spawn.find_on_path
              ~env:(Some [ ("PATH", dir) ])
              ~cwd:(Some "/")
              "abb_spawn_find_prog"
          with
          | file -> Oth.Assert.false_ ("expected EACCES on execve, got " ^ file)
          | exception Unix.Unix_error (Unix.EACCES, "execve", p) ->
              Oth.Assert.Eq.string ~expected:(Filename.concat dir "abb_spawn_find_prog") ~actual:p
          | exception exn ->
              Oth.Assert.false_ ("expected EACCES on execve, got " ^ Printexc.to_string exn)))

let test_find_on_path_answers_a_prog_with_a_slash =
  Oth.test ~name:"find_on_path answers a prog with a slash unchanged and searches nothing" (fun _ ->
      Oth.Assert.Eq.string
        ~expected:"/abb-spawn-no-such-file/prog"
        ~actual:
          (Abb_spawn.find_on_path
             ~env:(Some [ ("PATH", "/abb-spawn-no-such-dir") ])
             ~cwd:(Some "/")
             "/abb-spawn-no-such-file/prog"))

(* Q2: a directory of this process that is gone raises [Sys_error] on [Sys.getcwd]. The search
   explains a failure, so it must answer [ENOENT] instead, never [Sys_error]. *)
let test_find_on_path_of_a_gone_directory =
  Oth.test ~name:"find_on_path in a directory of this process that is gone raises ENOENT" (fun _ ->
      let here = Sys.getcwd () in
      with_temp_dir "abb-spawn-gone" (fun dir ->
          let nested = Filename.concat dir "nested" in
          Unix.mkdir nested 0o700;
          Fun.protect
            ~finally:(fun () -> Sys.chdir here)
            (fun () ->
              Sys.chdir nested;
              Unix.rmdir nested;
              match
                Abb_spawn.find_on_path
                  ~env:(Some [ ("PATH", "/abb-spawn-nonexistent") ])
                  ~cwd:None
                  "abb_spawn_gone_prog"
              with
              | file -> Oth.Assert.false_ ("expected ENOENT on execve, got " ^ file)
              | exception Unix.Unix_error (Unix.ENOENT, "execve", _) -> ()
              | exception exn ->
                  Oth.Assert.false_ ("expected ENOENT on execve, got " ^ Printexc.to_string exn))))

let tests =
  Oth.serial
    [
      test_search_reads_the_child_environment;
      test_search_of_a_child_environment_without_path;
      test_search_without_a_child_environment;
      test_search_reports_a_file_without_the_execute_bit;
      test_spawn_error_of_a_prog_with_a_slash;
      test_spawn_error_text;
      test_find_on_path_answers_the_executable;
      test_find_on_path_raises_enoent;
      test_find_on_path_raises_eacces;
      test_find_on_path_answers_a_prog_with_a_slash;
      test_find_on_path_of_a_gone_directory;
    ]

let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> tests)

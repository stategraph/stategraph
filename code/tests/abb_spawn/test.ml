(* Spawn [prog] with [cwd] and [env], capture stdout, and return the output
   together with the exit status. *)
let spawn_capture ?env ~cwd prog args =
  let read_end, write_end = Unix.pipe ~cloexec:true () in
  let pid =
    match
      Abb_spawn.create_process
        ~cwd
        ~prog
        ~args:(Array.of_list (prog :: args))
        ~env
        ~stdin:Unix.stdin
        ~stdout:write_end
        ~stderr:Unix.stderr
        ()
    with
    | pid -> pid
    | exception exn ->
        Unix.close read_end;
        Unix.close write_end;
        raise exn
  in
  Unix.close write_end;
  let buffer = Buffer.create 128 in
  let bytes = Bytes.create 1024 in
  let rec read_all () =
    match Unix.read read_end bytes 0 (Bytes.length bytes) with
    | 0 -> ()
    | n ->
        Buffer.add_subbytes buffer bytes 0 n;
        read_all ()
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> read_all ()
  in
  read_all ();
  Unix.close read_end;
  let _, status = Unix.waitpid [] pid in
  (Buffer.contents buffer, status)

let exit_code_of_unix = function
  | Unix.WEXITED code -> Abb_intf.Process.Exit_code.Exited code
  | Unix.WSIGNALED signal ->
      Abb_intf.Process.Exit_code.Signaled (Abb_intf.Process.Signal.Num signal)
  | Unix.WSTOPPED signal -> Abb_intf.Process.Exit_code.Stopped (Abb_intf.Process.Signal.Num signal)

let assert_exit_zero name status =
  Oth_abb.Assert.Exit_code.zero ~fail_msg:name (exit_code_of_unix status)

(* Runs [f] with a private empty directory that is removed afterwards. *)
let with_temp_dir name f =
  let dir =
    Filename.concat (Filename.get_temp_dir_name ()) (name ^ "-" ^ string_of_int (Unix.getpid ()))
  in
  Unix.mkdir dir 0o700;
  Fun.protect
    ~finally:(fun () ->
      Sys.readdir dir |> Array.iter (fun file -> Unix.unlink (Filename.concat dir file));
      Unix.rmdir dir)
    (fun () -> f dir)

let write_script dir name contents =
  let path = Filename.concat dir name in
  let fd = Unix.openfile path [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL ] 0o755 in
  let bytes = Bytes.of_string contents in
  let rec write_all offset =
    if offset < Bytes.length bytes then
      write_all (offset + Unix.write fd bytes offset (Bytes.length bytes - offset))
  in
  write_all 0;
  Unix.close fd

let test_cwd_is_honoured =
  Oth.test ~name:"cwd is honoured" (fun _ ->
      with_temp_dir "abb-spawn-cwd" (fun dir ->
          let out, status = spawn_capture ~cwd:None "pwd" [ "-P" ] in
          assert_exit_zero "pwd (cwd=None)" status;
          Oth.Assert.Eq.string ~expected:(Sys.getcwd ()) ~actual:(CCString.trim out);
          let out_dir, status = spawn_capture ~cwd:(Some dir) "pwd" [ "-P" ] in
          assert_exit_zero "pwd (cwd=Some dir)" status;
          Oth.Assert.Eq.string ~expected:(Unix.realpath dir) ~actual:(CCString.trim out_dir)))

let test_path_of_child_environment =
  Oth.test
    ~name:"a prog reachable only through the child env PATH runs with cwd elsewhere"
    (fun _ ->
      with_temp_dir "abb-spawn-path" (fun dir ->
          write_script dir "abb_spawn_probe_prog" "#!/bin/sh\necho probe-ok\n";
          with_temp_dir "abb-spawn-cwd2" (fun cwd ->
              let check ~cwd =
                let out, status =
                  spawn_capture ~env:[ ("PATH", dir) ] ~cwd "abb_spawn_probe_prog" []
                in
                assert_exit_zero "probe (child env PATH)" status;
                Oth.Assert.Eq.string ~expected:"probe-ok" ~actual:(CCString.trim out)
              in
              check ~cwd:(Some cwd);
              check ~cwd:None)))

let test_path_of_parent_environment =
  Oth.test ~name:"a prog reachable only through the parent PATH runs with cwd elsewhere" (fun _ ->
      match Sys.getenv_opt "PATH" with
      | None -> Oth.Assert.false_ "PATH must be set in the parent environment"
      | Some _ ->
          with_temp_dir "abb-spawn-cwd3" (fun cwd ->
              match spawn_capture ~cwd:(Some cwd) "true" [] with
              | _, status -> assert_exit_zero "true (parent PATH)" status
              | exception Unix.Unix_error (Unix.ENOENT, "execve", _) ->
                  Oth.Assert.false_ "the parent PATH search must find /usr/bin/true"))

let test_bare_prog_never_runs_from_cwd =
  Oth.test
    ~name:"a bare prog that no PATH entry holds does not run from the working directory"
    (fun _ ->
      with_temp_dir "abb-spawn-prog" (fun dir ->
          write_script dir "abb_spawn_probe_prog" "#!/bin/sh\necho probe-ok\n";
          with_temp_dir "abb-spawn-cwd4" (fun cwd ->
              match
                spawn_capture
                  ~env:[ ("PATH", "/abb-spawn-nonexistent") ]
                  ~cwd:(Some cwd)
                  "abb_spawn_probe_prog"
                  []
              with
              | _, _status ->
                  Oth.Assert.false_ "a prog outside PATH must not run from the working directory"
              | exception Unix.Unix_error (Unix.ENOENT, "execve", _) -> ())))

let test_cwd_none_resolves_relative_prog =
  Oth.test ~name:"relative prog without cwd resolves on PATH" (fun _ ->
      let _, status = spawn_capture ~cwd:None "true" [] in
      assert_exit_zero "true (cwd=None)" status)

(* I3: a hit without the execute bit is [EACCES] on [execve], the answer of [execve] itself — not
   [ENOENT], which would report a program that exists as one that is missing. *)
let test_bare_prog_without_execute_bit =
  Oth.test
    ~name:"a bare prog a PATH entry holds without an execute bit is EACCES on execve"
    (fun _ ->
      with_temp_dir "abb-spawn-noexec" (fun dir ->
          write_script dir "abb_spawn_probe_prog" "#!/bin/sh\necho probe-ok\n";
          let prog = Filename.concat dir "abb_spawn_probe_prog" in
          Unix.chmod prog 0o644;
          with_temp_dir "abb-spawn-cwd5" (fun cwd ->
              match
                spawn_capture ~env:[ ("PATH", dir) ] ~cwd:(Some cwd) "abb_spawn_probe_prog" []
              with
              | _, _status -> Oth.Assert.false_ "a prog without an execute bit must not run"
              | exception Unix.Unix_error (Unix.EACCES, "execve", p) ->
                  Oth.Assert.Eq.string ~expected:prog ~actual:p
              | exception exn ->
                  Oth.Assert.false_ ("expected EACCES on execve, got " ^ Printexc.to_string exn))))

let assert_env_replaced ~cwd =
  (match Sys.getenv_opt "PATH" with
  | Some _ -> ()
  | None -> Oth.Assert.false_ "PATH must be set in the parent environment");
  let out, status = spawn_capture ~env:[ ("ABB_SPAWN_TEST", "bar") ] ~cwd "env" [] in
  assert_exit_zero "env" status;
  Oth.Assert.String.contains ~haystack:out ~needle:"ABB_SPAWN_TEST=bar";
  Oth.Assert.String.doesnt_contain ~haystack:out ~needle:"PATH=";
  Oth.Assert.String.doesnt_contain ~haystack:out ~needle:"HOME="

let test_env_replaces_environment =
  Oth.test ~name:"env replaces the whole environment" (fun _ ->
      assert_env_replaced ~cwd:None;
      with_temp_dir "abb-spawn-env" (fun dir -> assert_env_replaced ~cwd:(Some dir)))

let test_relative_cwd =
  (* A relative working directory resolves against this process, not against itself. *)
  Oth.test ~name:"a relative cwd runs the child there once" (fun _ ->
      with_temp_dir "relative-cwd" (fun dir ->
          let name = Filename.basename dir in
          let parent = Filename.dirname dir in
          let here = Sys.getcwd () in
          Fun.protect
            ~finally:(fun () -> Sys.chdir here)
            (fun () ->
              Sys.chdir parent;
              let out = Filename.concat dir "out" in
              let fd = Unix.openfile out [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o600 in
              let pid =
                Abb_spawn.create_process
                  ~cwd:(Some name)
                  ~prog:"pwd"
                  ~args:[| "pwd" |]
                  ~env:None
                  ~stdin:Unix.stdin
                  ~stdout:fd
                  ~stderr:fd
                  ()
              in
              Unix.close fd;
              let _, status = Unix.waitpid [] pid in
              Oth.Assert.Eq.int
                ~expected:0
                ~actual:
                  (match status with
                  | Unix.WEXITED n -> n
                  | _ -> -1);
              Oth.Assert.Eq.string
                ~expected:(Unix.realpath dir)
                ~actual:(CCString.trim (CCIO.with_in out CCIO.read_all)))))

(* A1: the search skips a file without the execute bit and runs the next entry, the way
   [execvp] does. *)
let test_path_search_skips_a_file_without_the_execute_bit =
  Oth.test ~name:"the PATH search skips a file without the execute bit and runs the next" (fun _ ->
      with_temp_dir "abb-spawn-skip1" (fun first ->
          with_temp_dir "abb-spawn-skip2" (fun second ->
              write_script first "abb_spawn_skip_prog" "#!/bin/sh\necho first\n";
              Unix.chmod (Filename.concat first "abb_spawn_skip_prog") 0o644;
              write_script second "abb_spawn_skip_prog" "#!/bin/sh\necho second\n";
              let out, status =
                spawn_capture
                  ~env:[ ("PATH", first ^ ":" ^ second) ]
                  ~cwd:None
                  "abb_spawn_skip_prog"
                  []
              in
              assert_exit_zero "abb_spawn_skip_prog" status;
              Oth.Assert.Eq.string ~expected:"second\n" ~actual:out)))

(* A1: a PATH whose entries all hold the name without the execute bit is [EACCES] on the last
   such file, not [ENOENT]. *)
let test_path_search_reports_eacces_when_no_entry_is_executable =
  Oth.test ~name:"a PATH of files without the execute bit is EACCES on the last one" (fun _ ->
      with_temp_dir "abb-spawn-noexec1" (fun first ->
          with_temp_dir "abb-spawn-noexec2" (fun second ->
              write_script first "abb_spawn_noexec_prog" "#!/bin/sh\necho first\n";
              Unix.chmod (Filename.concat first "abb_spawn_noexec_prog") 0o644;
              write_script second "abb_spawn_noexec_prog" "#!/bin/sh\necho second\n";
              Unix.chmod (Filename.concat second "abb_spawn_noexec_prog") 0o644;
              match
                spawn_capture
                  ~env:[ ("PATH", first ^ ":" ^ second) ]
                  ~cwd:None
                  "abb_spawn_noexec_prog"
                  []
              with
              | _, _ -> Oth.Assert.false_ "a prog without an execute bit must not run"
              | exception Unix.Unix_error (Unix.EACCES, "execve", p) ->
                  Oth.Assert.Eq.string
                    ~expected:(Filename.concat second "abb_spawn_noexec_prog")
                    ~actual:p
              | exception exn ->
                  Oth.Assert.false_ ("expected EACCES on execve, got " ^ Printexc.to_string exn))))

(* A2: a relative cwd with a relative PATH entry must resolve the program once, not against the
   child's directory after its own [chdir]. *)
let test_relative_cwd_with_relative_path_entry =
  Oth.test ~name:"a relative cwd and a relative PATH entry resolve the program once" (fun _ ->
      with_temp_dir "abb-spawn-relpath" (fun dir ->
          write_script dir "abb_spawn_rel_prog" "#!/bin/sh\necho rel-ok\n";
          let name = Filename.basename dir in
          let parent = Filename.dirname dir in
          let here = Sys.getcwd () in
          Fun.protect
            ~finally:(fun () -> Sys.chdir here)
            (fun () ->
              Sys.chdir parent;
              let out, status =
                spawn_capture ~env:[ ("PATH", ".") ] ~cwd:(Some name) "abb_spawn_rel_prog" []
              in
              assert_exit_zero "abb_spawn_rel_prog" status;
              Oth.Assert.Eq.string ~expected:"rel-ok\n" ~actual:out)))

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

let tests =
  Oth.serial
    [
      test_cwd_is_honoured;
      test_path_of_child_environment;
      test_path_of_parent_environment;
      test_bare_prog_never_runs_from_cwd;
      test_bare_prog_without_execute_bit;
      test_cwd_none_resolves_relative_prog;
      test_env_replaces_environment;
      test_relative_cwd;
      test_path_search_skips_a_file_without_the_execute_bit;
      test_path_search_reports_eacces_when_no_entry_is_executable;
      test_search_reads_the_child_environment;
      test_search_of_a_child_environment_without_path;
      test_search_without_a_child_environment;
      test_search_reports_a_file_without_the_execute_bit;
      test_spawn_error_of_a_prog_with_a_slash;
      test_spawn_error_text;
      test_relative_cwd_with_relative_path_entry;
    ]

let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> tests)

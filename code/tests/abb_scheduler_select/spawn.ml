(* Spawn [prog] with [cwd] and [env], capture stdout, and return the output
   together with the exit status. *)
let spawn_capture ?env ~cwd prog args =
  let read_end, write_end = Unix.pipe ~cloexec:true () in
  let pid =
    match
      Abb_scheduler_select.Launcher.spawn
        ~sigprocmask:(Unix.SIG_SETMASK, [])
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

(* [Oth_abb.Assert.Exit_code] has no assert for a named code or signal, so compare the derived
   [Exit_code]. A signalled child then fails an assertion that expects an exit, which is stricter
   than the [-1] sentinel it replaced. *)
let assert_exit_code ~expected status =
  Oth_abb.Assert.eq
    ~eq:Abb_intf.Process.Exit_code.equal
    ~pp:Abb_intf.Process.Exit_code.pp
    expected
    (exit_code_of_unix status)

let with_temp_dir = Abb_test_tmpdir.with_temp_dir
let write_script = Abb_test_tmpdir.write_script

let test_cwd_is_honoured =
  Oth.test ~name:"cwd is honoured" (fun _ ->
      with_temp_dir "abb-select-cwd" (fun dir ->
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
      with_temp_dir "abb-select-path" (fun dir ->
          write_script dir "abb_select_probe_prog" "#!/bin/sh\necho probe-ok\n";
          with_temp_dir "abb-select-cwd2" (fun cwd ->
              let check ~cwd =
                let out, status =
                  spawn_capture ~env:[ ("PATH", dir) ] ~cwd "abb_select_probe_prog" []
                in
                assert_exit_zero "probe (child env PATH)" status;
                Oth.Assert.Eq.string ~expected:"probe-ok" ~actual:(CCString.trim out)
              in
              check ~cwd:(Some cwd);
              check ~cwd:None)))

let test_path_of_parent_environment =
  Oth.test ~name:"a prog reachable only through the parent PATH runs with cwd elsewhere" (fun _ ->
      Oth.Assert.some ~fail_msg:"PATH must be set in the parent environment" (Sys.getenv_opt "PATH")
      |> ignore;
      with_temp_dir "abb-select-cwd3" (fun cwd ->
          match spawn_capture ~cwd:(Some cwd) "true" [] with
          | _, status -> assert_exit_zero "true (parent PATH)" status
          | exception exn ->
              Oth.Assert.false_
                ("the parent PATH search must find /usr/bin/true, got " ^ Printexc.to_string exn)))

let test_bare_prog_never_runs_from_cwd =
  Oth.test
    ~name:"a bare prog that no PATH entry holds does not run from the working directory"
    (fun _ ->
      with_temp_dir "abb-select-prog" (fun dir ->
          write_script dir "abb_select_probe_prog" "#!/bin/sh\necho probe-ok\n";
          with_temp_dir "abb-select-cwd4" (fun cwd ->
              match
                spawn_capture
                  ~env:[ ("PATH", "/abb-select-nonexistent") ]
                  ~cwd:(Some cwd)
                  "abb_select_probe_prog"
                  []
              with
              | _, _status ->
                  Oth.Assert.false_ "a prog outside PATH must not run from the working directory"
              | exception
                  Abb_spawn.Spawn_failed
                    {
                      Abb_spawn.Spawn_error.errno = Unix.ENOENT;
                      prog = _;
                      cwd = _;
                      search =
                        Some
                          {
                            Abb_spawn.Path_search.path = _;
                            source = _;
                            hit = Abb_spawn.Path_search.Not_found;
                          };
                    } -> ()
              | exception exn ->
                  Oth.Assert.false_
                    ("expected Spawn_failed with ENOENT, got " ^ Printexc.to_string exn))))

let test_cwd_none_resolves_relative_prog =
  Oth.test ~name:"relative prog without cwd resolves on PATH" (fun _ ->
      let _, status = spawn_capture ~cwd:None "true" [] in
      assert_exit_zero "true (cwd=None)" status)

(* I3: a hit without the execute bit is the [EACCES] of the search, the answer of a [PATH] that
   holds no executable candidate — not [ENOENT], which would report a program that exists as one
   that is missing. The file is the [Not_executable] candidate of the search record. *)
let test_bare_prog_without_execute_bit =
  Oth.test
    ~name:"a bare prog a PATH entry holds without an execute bit is Spawn_failed with EACCES"
    (fun _ ->
      with_temp_dir "abb-select-noexec" (fun dir ->
          write_script dir "abb_select_probe_prog" "#!/bin/sh\necho probe-ok\n";
          Unix.chmod (Filename.concat dir "abb_select_probe_prog") 0o644;
          with_temp_dir "abb-select-cwd5" (fun cwd ->
              match
                spawn_capture ~env:[ ("PATH", dir) ] ~cwd:(Some cwd) "abb_select_probe_prog" []
              with
              | _, _status -> Oth.Assert.false_ "a prog without an execute bit must not run"
              | exception
                  Abb_spawn.Spawn_failed
                    {
                      Abb_spawn.Spawn_error.errno = Unix.EACCES;
                      prog = _;
                      cwd = _;
                      search =
                        Some
                          {
                            Abb_spawn.Path_search.path = _;
                            source = _;
                            hit = Abb_spawn.Path_search.Not_executable _;
                          };
                    } -> ()
              | exception exn ->
                  Oth.Assert.false_
                    ("expected Spawn_failed with EACCES, got " ^ Printexc.to_string exn))))

(* G1: a script whose interpreter is missing passes the [PATH] search and fails the [execve], so
   the record says that the search found an executable file and the spawn did not start. *)
let test_missing_interpreter_is_spawn_failed =
  Oth.test ~name:"a script with a missing interpreter is Spawn_failed with ENOENT" (fun _ ->
      with_temp_dir "abb-select-interp" (fun dir ->
          write_script dir "abb_select_interp_prog" "#!/abb-select-no-such-interpreter\n";
          with_temp_dir "abb-select-interp-cwd" (fun cwd ->
              match
                spawn_capture ~env:[ ("PATH", dir) ] ~cwd:(Some cwd) "abb_select_interp_prog" []
              with
              | _, _status -> Oth.Assert.false_ "a script with a missing interpreter must not run"
              | exception
                  Abb_spawn.Spawn_failed
                    {
                      Abb_spawn.Spawn_error.errno = Unix.ENOENT;
                      prog = _;
                      cwd = _;
                      search =
                        Some
                          {
                            Abb_spawn.Path_search.path = _;
                            source = _;
                            hit = Abb_spawn.Path_search.Executable _;
                          };
                    } -> ()
              | exception exn ->
                  Oth.Assert.false_
                    ("expected Spawn_failed with ENOENT, got " ^ Printexc.to_string exn))))

(* The directory is the third argument of the raise, and the operation is [chdir] and not [execve]:
   the child reported the operation it failed. *)
let test_a_missing_cwd_names_chdir =
  Oth.test ~name:"a cwd that does not exist is ENOENT on chdir" (fun _ ->
      let dir = Filename.concat (Filename.get_temp_dir_name ()) "abb-select-missing-cwd" in
      match spawn_capture ~cwd:(Some dir) "true" [] with
      | _, _status -> Oth.Assert.false_ "a child must not start in a cwd that does not exist"
      | exception Unix.Unix_error (Unix.ENOENT, "chdir", d) ->
          Oth.Assert.Eq.string ~expected:dir ~actual:d
      | exception exn ->
          Oth.Assert.false_ ("expected ENOENT on chdir, got " ^ Printexc.to_string exn))

let assert_env_replaced ~cwd =
  Oth.Assert.some ~fail_msg:"PATH must be set in the parent environment" (Sys.getenv_opt "PATH")
  |> ignore;
  let out, status = spawn_capture ~env:[ ("ABB_SELECT_TEST", "bar") ] ~cwd "env" [] in
  assert_exit_zero "env" status;
  Oth.Assert.String.contains ~haystack:out ~needle:"ABB_SELECT_TEST=bar";
  Oth.Assert.String.doesnt_contain ~haystack:out ~needle:"PATH=";
  Oth.Assert.String.doesnt_contain ~haystack:out ~needle:"HOME="

let test_env_replaces_environment =
  Oth.test ~name:"env replaces the whole environment" (fun _ ->
      assert_env_replaced ~cwd:None;
      with_temp_dir "abb-select-env" (fun dir -> assert_env_replaced ~cwd:(Some dir)))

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
                Abb_scheduler_select.Launcher.spawn
                  ~sigprocmask:(Unix.SIG_SETMASK, [])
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
              assert_exit_zero "pwd" status;
              Oth.Assert.Eq.string
                ~expected:(Unix.realpath dir)
                ~actual:(CCString.trim (CCIO.with_in out CCIO.read_all)))))

(* A1: the search skips a file without the execute bit and runs the next entry, the way
   [execvp] does. *)
let test_path_search_skips_a_file_without_the_execute_bit =
  Oth.test ~name:"the PATH search skips a file without the execute bit and runs the next" (fun _ ->
      with_temp_dir "abb-select-skip1" (fun first ->
          with_temp_dir "abb-select-skip2" (fun second ->
              write_script first "abb_select_skip_prog" "#!/bin/sh\necho first\n";
              Unix.chmod (Filename.concat first "abb_select_skip_prog") 0o644;
              write_script second "abb_select_skip_prog" "#!/bin/sh\necho second\n";
              let out, status =
                spawn_capture
                  ~env:[ ("PATH", first ^ ":" ^ second) ]
                  ~cwd:None
                  "abb_select_skip_prog"
                  []
              in
              assert_exit_zero "abb_select_skip_prog" status;
              Oth.Assert.Eq.string ~expected:"second\n" ~actual:out)))

(* A1: a PATH whose entries all hold the name without the execute bit is [EACCES] on the last such
   file, not [ENOENT], and the search record names that file. *)
let test_path_search_reports_eacces_when_no_entry_is_executable =
  Oth.test ~name:"a PATH of files without the execute bit is EACCES on the last one" (fun _ ->
      with_temp_dir "abb-select-noexec1" (fun first ->
          with_temp_dir "abb-select-noexec2" (fun second ->
              write_script first "abb_select_noexec_prog" "#!/bin/sh\necho first\n";
              Unix.chmod (Filename.concat first "abb_select_noexec_prog") 0o644;
              write_script second "abb_select_noexec_prog" "#!/bin/sh\necho second\n";
              Unix.chmod (Filename.concat second "abb_select_noexec_prog") 0o644;
              match
                spawn_capture
                  ~env:[ ("PATH", first ^ ":" ^ second) ]
                  ~cwd:None
                  "abb_select_noexec_prog"
                  []
              with
              | _, _ -> Oth.Assert.false_ "a prog without an execute bit must not run"
              | exception
                  Abb_spawn.Spawn_failed
                    {
                      Abb_spawn.Spawn_error.errno = Unix.EACCES;
                      prog = _;
                      cwd = _;
                      search =
                        Some
                          {
                            Abb_spawn.Path_search.path = _;
                            source = _;
                            hit = Abb_spawn.Path_search.Not_executable p;
                          };
                    } ->
                  Oth.Assert.Eq.string
                    ~expected:(Filename.concat second "abb_select_noexec_prog")
                    ~actual:p
              | exception exn ->
                  Oth.Assert.false_
                    ("expected Spawn_failed with EACCES, got " ^ Printexc.to_string exn))))

(* A2: a relative cwd with a relative PATH entry must resolve the program once, not against the
   child's directory after its own [chdir]. *)
let test_relative_cwd_with_relative_path_entry =
  Oth.test ~name:"a relative cwd and a relative PATH entry resolve the program once" (fun _ ->
      with_temp_dir "abb-select-relpath" (fun dir ->
          write_script dir "abb_select_rel_prog" "#!/bin/sh\necho rel-ok\n";
          let name = Filename.basename dir in
          let parent = Filename.dirname dir in
          let here = Sys.getcwd () in
          Fun.protect
            ~finally:(fun () -> Sys.chdir here)
            (fun () ->
              Sys.chdir parent;
              let out, status =
                spawn_capture ~env:[ ("PATH", ".") ] ~cwd:(Some name) "abb_select_rel_prog" []
              in
              assert_exit_zero "abb_select_rel_prog" status;
              Oth.Assert.Eq.string ~expected:"rel-ok\n" ~actual:out)))

(* A genuine [exit 127] is a child that ran, so the caller reads its exit code; it is not the 127
   that a child reports for a failure to start. *)
let test_exit_127_is_an_exit =
  Oth.test ~name:"a child that exits 127 answers an exit code of 127" (fun _ ->
      let _, status = spawn_capture ~cwd:None "sh" [ "-c"; "exit 127" ] in
      assert_exit_code ~expected:(Abb_intf.Process.Exit_code.Exited 127) status)

(* A text file with no [!#] line is not retried through [/bin/sh]: the [execve] answers [ENOEXEC]
   and the child never runs the file. The program holds a slash, so no PATH search explains it. *)
let test_a_text_file_without_a_shebang =
  Oth.test ~name:"a text file without a shebang is Spawn_failed with ENOEXEC" (fun _ ->
      with_temp_dir "abb-select-shebang" (fun dir ->
          write_script dir "abb_select_shebang" "echo shell-retry\n";
          let file = Filename.concat dir "abb_select_shebang" in
          match spawn_capture ~cwd:None file [] with
          | _, _status -> Oth.Assert.false_ "a text file without a shebang must not run"
          | exception
              Abb_spawn.Spawn_failed
                ({ Abb_spawn.Spawn_error.errno = Unix.ENOEXEC; prog = _; cwd = _; search = None } as
                 error) ->
              Oth.Assert.Eq.string ~expected:file ~actual:error.Abb_spawn.Spawn_error.prog
          | exception exn ->
              Oth.Assert.false_ ("expected Spawn_failed with ENOEXEC, got " ^ Printexc.to_string exn)))

(* The child resets every disposition to [SIG_DFL], so a signal that this process ignores kills the
   child. *)
let test_a_signal_ignored_here_kills_the_child =
  Oth.test ~name:"a signal that this process ignores kills the child" (fun _ ->
      let previous = Sys.signal Sys.sigusr1 Sys.Signal_ignore in
      Fun.protect
        ~finally:(fun () -> Sys.set_signal Sys.sigusr1 previous)
        (fun () ->
          let _, status = spawn_capture ~cwd:None "sh" [ "-c"; "kill -USR1 $$" ] in
          assert_exit_code
            ~expected:
              (Abb_intf.Process.Exit_code.Signaled (Abb_intf.Process.Signal.Num Sys.sigusr1))
            status))

let tests =
  Oth.serial
    [
      test_cwd_is_honoured;
      test_path_of_child_environment;
      test_path_of_parent_environment;
      test_bare_prog_never_runs_from_cwd;
      test_bare_prog_without_execute_bit;
      test_missing_interpreter_is_spawn_failed;
      test_cwd_none_resolves_relative_prog;
      test_a_missing_cwd_names_chdir;
      test_env_replaces_environment;
      test_relative_cwd;
      test_path_search_skips_a_file_without_the_execute_bit;
      test_path_search_reports_eacces_when_no_entry_is_executable;
      test_relative_cwd_with_relative_path_entry;
      test_exit_127_is_an_exit;
      test_a_text_file_without_a_shebang;
      test_a_signal_ignored_here_kills_the_child;
    ]

let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> tests)

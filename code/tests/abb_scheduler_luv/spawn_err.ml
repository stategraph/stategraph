(* [Abb_scheduler_luv.spawn_err] turns a libuv spawn failure into an exception. An errno that
   [Unix] names becomes [Abb_spawn.Spawn_failed]. One it does not name keeps the name libuv gave it,
   so the caller reads it instead of "No error information". The mapping needs no child — and macOS
   cannot produce [ETXTBSY] from [execve] at all. The spawns below show the [PATH] search that the
   failure carries.

   The parent resolves a bare program with [Abb_spawn.find_on_path] before it spawns, so a missing
   program arrives on the error of the returned future and is not raised out of
   [Abb.Process.spawn]. Each case below observes that error channel. *)
module Abb = Abb_scheduler_luv
module Oth_abb = Abb_test_oth.Make (Abb)

let test_a_named_errno_is_a_spawn_failure =
  Oth.test ~name:"an errno that Unix names arrives as Spawn_failed" (fun _ ->
      match Abb.spawn_err ~prog:"/bin/sh" ~env:None ~cwd:None `ENOENT with
      | Abb_spawn.Spawn_failed
          { Abb_spawn.Spawn_error.errno = Unix.ENOENT; prog = "/bin/sh"; cwd = None; search = None }
        -> ()
      | exn -> Oth.Assert.false_ ("expected Spawn_failed ENOENT, got " ^ Printexc.to_string exn))

let test_an_unnamed_errno_keeps_the_libuv_name =
  Oth.test ~name:"an errno that Unix cannot name keeps the name libuv gave it" (fun _ ->
      let text = Printexc.to_string (Abb.spawn_err ~prog:"/bin/sh" ~env:None ~cwd:None `ETXTBSY) in
      Oth.Assert.String.contains ~haystack:text ~needle:"ETXTBSY")

module Fut_comb = Abb_fc.Make (Abb.Future)

(* [f dir] is a future, so the directory goes when that future ends, not when [f] returns. *)
let with_temp_dir name f =
  let dir =
    Filename.concat (Filename.get_temp_dir_name ()) (name ^ "-" ^ string_of_int (Unix.getpid ()))
  in
  Unix.mkdir dir 0o700;
  Fut_comb.with_finally
    (fun () -> f dir)
    ~finally:(fun () ->
      Sys.readdir dir |> Array.iter (fun file -> Unix.unlink (Filename.concat dir file));
      Unix.rmdir dir;
      Abb.Future.return ())

(* The raw spawn of [prog], so a case can observe a spawn that succeeds as well as one that fails. *)
let spawn_proc ?(stdout = Unix.stdout) ~env ~cwd prog =
  let process = { Abb_intf.Process.exec_name = prog; args = [ prog ]; env; cwd } in
  Abb.Process.spawn ~stdin:Unix.stdin ~stdout ~stderr:Unix.stderr process

(* The spawn of [prog] must fail; answers its [Spawn_error.t]. *)
let spawn_failure ~env ~cwd prog =
  let open Abb.Future.Infix_monad in
  spawn_proc ~env ~cwd prog
  >>| function
  | Ok _ -> Oth_abb.Assert.false_ (prog ^ " must not start")
  | Error (`Unexpected (Abb_spawn.Spawn_failed err)) -> err
  | Error err ->
      Oth_abb.Assert.false_ ("expected Spawn_failed, got " ^ Abb_intf.Errors.show_spawn err)

let assert_spawn_error ~expected actual =
  Oth_abb.Assert.eq ~eq:Abb_spawn.Spawn_error.equal ~pp:Abb_spawn.Spawn_error.pp expected actual

let test_a_program_not_on_path =
  Oth_abb.test
    ~name:"a program that no PATH entry holds fails with a search that finds nothing"
    (fun () ->
      with_temp_dir "abb-luv-spawn-missing" (fun dir ->
          let open Abb.Future.Infix_monad in
          spawn_failure ~env:(Some [ ("PATH", dir) ]) ~cwd:(Some dir) "abb_luv_missing_prog"
          >>| assert_spawn_error
                ~expected:
                  {
                    Abb_spawn.Spawn_error.errno = Unix.ENOENT;
                    prog = "abb_luv_missing_prog";
                    cwd = Some dir;
                    search =
                      Some
                        {
                          Abb_spawn.Path_search.path = dir;
                          source = Abb_spawn.Path_search.Child_env;
                          hit = Abb_spawn.Path_search.Not_found;
                        };
                  }))

let test_a_program_on_path_that_cannot_start =
  Oth_abb.test
    ~name:"a script on PATH whose interpreter is missing fails with a search that finds it"
    (fun () ->
      with_temp_dir "abb-luv-spawn-interpreter" (fun dir ->
          let open Abb.Future.Infix_monad in
          let script = Filename.concat dir "abb_luv_script" in
          CCIO.with_out script (fun oc -> output_string oc "#!/abb-luv-missing-interpreter\n");
          Unix.chmod script 0o755;
          spawn_failure ~env:(Some [ ("PATH", dir) ]) ~cwd:(Some dir) "abb_luv_script"
          >>| assert_spawn_error
                ~expected:
                  {
                    Abb_spawn.Spawn_error.errno = Unix.ENOENT;
                    prog = "abb_luv_script";
                    cwd = Some dir;
                    search =
                      Some
                        {
                          Abb_spawn.Path_search.path = dir;
                          source = Abb_spawn.Path_search.Child_env;
                          hit = Abb_spawn.Path_search.Executable script;
                        };
                  }))

let test_a_lookup_failure_wins_over_a_bad_cwd =
  Oth_abb.test
    ~name:"a program that no PATH entry holds is Spawn_failed ENOENT, also when the cwd is gone"
    (fun () ->
      with_temp_dir "abb-luv-lookup-first" (fun dir ->
          let open Abb.Future.Infix_monad in
          let bad_cwd = "/nonexistent/abb-luv-cwd" in
          spawn_failure ~env:(Some [ ("PATH", dir) ]) ~cwd:(Some bad_cwd) "abb_luv_missing_prog"
          >>| assert_spawn_error
                ~expected:
                  {
                    Abb_spawn.Spawn_error.errno = Unix.ENOENT;
                    prog = "abb_luv_missing_prog";
                    cwd = Some bad_cwd;
                    search =
                      Some
                        {
                          Abb_spawn.Path_search.path = dir;
                          source = Abb_spawn.Path_search.Child_env;
                          hit = Abb_spawn.Path_search.Not_found;
                        };
                  }))

(* Whether a text file without a #! line is retried through "/bin/sh" is a property of the [execvp]
   that libuv's child calls, not of this scheduler. Measured here (musl 1.2.6): [ENOEXEC] and no
   child started, and a libc that retries runs the file instead. The select launcher pins the
   stricter rule, because its stub calls [execve] itself. This case accepts both answers and fails
   on any other. *)
let test_a_text_file_without_a_shebang =
  Oth_abb.test
    ~name:"a text file with no #! line either fails to start or runs through the shell"
    (fun () ->
      with_temp_dir "abb-luv-no-shebang" (fun dir ->
          let open Abb.Future.Infix_monad in
          let file = Filename.concat dir "abb_luv_no_shebang" in
          CCIO.with_out file (fun oc -> output_string oc "echo shell-retry\n");
          Unix.chmod file 0o755;
          let r, w = Unix.pipe ~cloexec:true () in
          spawn_proc ~stdout:w ~env:(Some [ ("PATH", dir) ]) ~cwd:(Some dir) "abb_luv_no_shebang"
          >>= function
          | Ok child ->
              Unix.close w;
              Abb.Process.wait child
              >>| fun _ ->
              let out = CCString.trim (CCIO.read_all (Unix.in_channel_of_descr r)) in
              Unix.close r;
              Oth_abb.Assert.Eq.string ~expected:"shell-retry" ~actual:out
          | Error (`Unexpected _) ->
              (* No shell retry: the file did not run. libuv runs its own [execvp], which does not
                 retry through [/bin/sh], and it models no [ENOEXEC], so [execve]'s [ENOEXEC]
                 arrives as [`UNKNOWN] and not as a [Spawn_failed]. *)
              Unix.close r;
              Unix.close w;
              Abb.Future.return ()
          | Error err ->
              Unix.close r;
              Unix.close w;
              Oth_abb.Assert.false_ ("expected Spawn_failed, got " ^ Abb_intf.Errors.show_spawn err)))

let tests =
  Oth.serial
    [
      test_a_named_errno_is_a_spawn_failure;
      test_an_unnamed_errno_keeps_the_libuv_name;
      test_a_program_not_on_path;
      test_a_program_on_path_that_cannot_start;
      test_a_lookup_failure_wins_over_a_bad_cwd;
      test_a_text_file_without_a_shebang;
    ]

let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> tests)

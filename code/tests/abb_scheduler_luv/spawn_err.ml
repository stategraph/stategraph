(* [Abb_scheduler_luv.spawn_err] turns a libuv spawn failure into an exception. An errno that
   [Unix] names becomes [Abb_spawn.Spawn_failed]. One it does not name keeps the name libuv gave it,
   so the caller reads it instead of "No error information". The mapping needs no child — and macOS
   cannot produce [ETXTBSY] from [execve] at all. The spawns below show the [PATH] search that the
   failure carries. *)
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

(* The spawn of [prog] with [PATH=dir], in [dir], must fail; answers its [Spawn_error.t]. *)
let spawn_failure ~dir prog =
  let open Abb.Future.Infix_monad in
  let process =
    {
      Abb_intf.Process.exec_name = prog;
      args = [ prog ];
      env = Some [ ("PATH", dir) ];
      cwd = Some dir;
    }
  in
  Abb.Process.spawn ~stdin:Unix.stdin ~stdout:Unix.stdout ~stderr:Unix.stderr process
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
          spawn_failure ~dir "abb_luv_missing_prog"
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
          spawn_failure ~dir "abb_luv_script"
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

let tests =
  Oth.serial
    [
      test_a_named_errno_is_a_spawn_failure;
      test_an_unnamed_errno_keeps_the_libuv_name;
      test_a_program_not_on_path;
      test_a_program_on_path_that_cannot_start;
    ]

let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> tests)

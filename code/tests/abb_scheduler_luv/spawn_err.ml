(* [Abb_scheduler_luv.spawn_err] turns a libuv spawn failure into an exception. An errno that
   [Unix] names becomes a [Unix_error]. One it does not name keeps the name libuv gave it, so the
   caller reads it instead of "No error information". The mapping is a pure function of the errno,
   so no child is needed — and macOS cannot produce [ETXTBSY] from [execve] at all. *)

let test_a_named_errno_is_a_unix_error =
  Oth.test ~name:"an errno that Unix names arrives as a Unix_error" (fun _ ->
      match Abb_scheduler_luv.spawn_err `ENOENT "/bin/sh" with
      | Unix.Unix_error (Unix.ENOENT, "execve", "/bin/sh") -> ()
      | exn -> Oth.Assert.false_ ("expected Unix_error ENOENT, got " ^ Printexc.to_string exn))

let test_an_unnamed_errno_keeps_the_libuv_name =
  Oth.test ~name:"an errno that Unix cannot name keeps the name libuv gave it" (fun _ ->
      let text = Printexc.to_string (Abb_scheduler_luv.spawn_err `ETXTBSY "/bin/sh") in
      Oth.Assert.String.contains ~haystack:text ~needle:"ETXTBSY")

let tests =
  Oth.serial [ test_a_named_errno_is_a_unix_error; test_an_unnamed_errno_keeps_the_libuv_name ]

let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> tests)

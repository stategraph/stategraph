(* The child reports its own signal mask only through procfs, so this suite runs on Linux only.
   The dune stanza gates it with [enabled_if (= %{system} linux)]. *)

(* The value of the SigBlk line of /proc/self/status, i.e. the blocked-signal mask of this thread. *)
let sigblk_of_status () =
  let ic = open_in "/proc/self/status" in
  Fun.protect
    ~finally:(fun () -> close_in ic)
    (fun () ->
      let rec loop () =
        match input_line ic with
        | line when CCString.length line >= 7 && CCString.sub line 0 7 = "SigBlk:" ->
            CCString.trim (CCString.sub line 7 (CCString.length line - 7))
        | line ->
            ignore line;
            loop ()
        | exception End_of_file -> failwith "SigBlk not found in /proc/self/status"
      in
      loop ())

let test_signal_mask_is_inherited =
  (* The child inherits the mask of this thread, as Unix.create_process gives it. The child prints
     the value of its blocked-signal mask, and it must equal the mask of this thread after the
     thread blocks SigUsr1. *)
  Oth.test ~tags:[ "procfs" ] ~name:"a child inherits the signal mask of the caller" (fun _ ->
      let blocked = Unix.sigprocmask Unix.SIG_BLOCK [ Sys.sigusr1 ] in
      Fun.protect
        ~finally:(fun () ->
          ignore (Unix.sigprocmask Unix.SIG_SETMASK blocked);
          ignore (Unix.sigprocmask Unix.SIG_UNBLOCK [ Sys.sigusr1 ]))
        (fun () ->
          let expected = sigblk_of_status () in
          let r, w = Unix.pipe ~cloexec:true () in
          let pid =
            Abb_spawn.create_process
              ~cwd:None
              ~prog:"sh"
              ~args:[| "sh"; "-c"; "awk '/^SigBlk/{print $2}' /proc/self/status" |]
              ~env:None
              ~stdin:Unix.stdin
              ~stdout:w
              ~stderr:w
              ()
          in
          Unix.close w;
          let _, status = Unix.waitpid [] pid in
          let out = CCString.trim (CCIO.read_all (Unix.in_channel_of_descr r)) in
          Unix.close r;
          Oth.Assert.Eq.int
            ~expected:0
            ~actual:
              (match status with
              | Unix.WEXITED n -> n
              | _ -> -1);
          Oth.Assert.Eq.string ~expected ~actual:out))

let tests = Oth.serial [ test_signal_mask_is_inherited ]
let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> tests)

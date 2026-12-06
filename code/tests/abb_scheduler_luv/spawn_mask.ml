(* The signal mask of a child the luv scheduler starts.

   The select scheduler passes the mask of the calling thread to its child, and
   [code/tests/abb_scheduler_select/spawn_mask.ml] pins that. The luv scheduler cannot: it calls
   [Luv.Process.spawn], whose child libuv starts with every signal unblocked, and libuv has no
   option to pass a mask. This test pins the behaviour so a later change cannot move it silently,
   and so the difference from the select scheduler is written down rather than assumed. *)
module Abb = Abb_scheduler_luv
module Oth_abb = Abb_test_oth.Make (Abb)

let tags = [ "spawn_mask" ]

(* The blocked-signal mask of the process that reads the file, as the kernel prints it. *)
let sigblk_command = "awk '/^SigBlk/{print $2}' /proc/self/status"

let test_child_has_no_blocked_signals =
  Oth_abb.test
    ~tags
    ~desc:"the luv scheduler starts a child with every signal unblocked"
    ~name:"a child of the luv scheduler has no blocked signals"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let blocked = Unix.sigprocmask Unix.SIG_BLOCK [ Sys.sigusr1 ] in
      Fun.protect
        ~finally:(fun () -> ignore (Unix.sigprocmask Unix.SIG_SETMASK blocked))
        (fun () ->
          let r, w = Unix.pipe ~cloexec:true () in
          let process =
            Abb_intf.Process.
              { exec_name = "sh"; args = [ "sh"; "-c"; sigblk_command ]; env = None; cwd = None }
          in
          Abb.Process.spawn ~stdin:Unix.stdin ~stdout:w ~stderr:w process
          >>= function
          | Error _ ->
              Unix.close r;
              Unix.close w;
              Oth.Assert.false_ "the child must start"
          | Ok child ->
              Unix.close w;
              Abb.Process.wait child
              >>| fun _ ->
              let out = String.trim (CCIO.read_all (Unix.in_channel_of_descr r)) in
              Unix.close r;
              (* This process blocks SIGUSR1 and the child does not: libuv unblocks every signal
                 before [exec]. *)
              Oth.Assert.Eq.string ~expected:"0000000000000000" ~actual:out))

let tests = Oth.serial [ test_child_has_no_blocked_signals ]
let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> tests)

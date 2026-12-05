(* The signal mask of a child the select scheduler starts.

   [Abb_test_oth.Make] spins up one scheduler per case, and [run_with_state] calls the body inline,
   so the mask this case reads and the mask [Abb_scheduler_select.Process.spawn] reads before it
   starts the child speak for the same thread. The child reports its own blocked-signal mask only
   through procfs, so this suite runs on Linux only, and the dune stanza gates it with
   [enabled_if (= %{system} linux)].

   [code/tests/abb_scheduler_luv/spawn_mask.ml] is the negative twin: libuv resets the mask, so its
   child answers [0000000000000000]. *)
module Abb = Abb_scheduler_select
module Oth_abb = Abb_test_oth.Make (Abb)

let tags = [ "spawn_mask" ]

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

(* The child prints the value of its own blocked-signal mask, and it must equal the mask of this
   thread after this thread blocks SIGUSR1. *)
let test_child_inherits_the_caller_mask =
  Oth_abb.test
    ~tags
    ~desc:"the select scheduler starts a child with the mask of the calling thread"
    ~name:"a child of the select scheduler inherits the signal mask of the caller"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let blocked = Unix.sigprocmask Unix.SIG_BLOCK [ Sys.sigusr1 ] in
      Fun.protect
        ~finally:(fun () -> ignore (Unix.sigprocmask Unix.SIG_SETMASK blocked))
        (fun () ->
          let expected = sigblk_of_status () in
          let r, w = Unix.pipe ~cloexec:true () in
          let process =
            Abb_intf.Process.
              {
                exec_name = "sh";
                args = [ "sh"; "-c"; "awk '/^SigBlk/{print $2}' /proc/self/status" ];
                env = None;
                cwd = None;
              }
          in
          Abb.Process.spawn ~stdin:Unix.stdin ~stdout:w ~stderr:w process
          >>= function
          | Ok child ->
              Unix.close w;
              Abb.Process.wait child
              >>| fun _ ->
              let out = CCString.trim (CCIO.read_all (Unix.in_channel_of_descr r)) in
              Unix.close r;
              Oth.Assert.Eq.string ~expected ~actual:out
          | Error err ->
              Unix.close r;
              Unix.close w;
              Oth.Assert.false_ ("the child must start, got " ^ Abb_intf.Errors.show_spawn err)))

let tests = Oth.serial [ test_child_inherits_the_caller_mask ]
let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> tests)

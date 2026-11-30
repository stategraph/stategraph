module Make (Abb : Abb_intf.S) = struct
  module Oth_abb = Abb_test_oth.Make (Abb)
  module Exit_code = Abb_intf.Process.Exit_code
  module Signal = Abb_intf.Process.Signal

  (* [spawn exec_name args] starts a child that shares the three standard descriptors of this
     process. The harness is a functor over the abstract [Abb.Native.t], so it reads them through
     [Abb.File], which is the one place the scheduler exposes them. *)
  let spawn exec_name args =
    Abb.Process.spawn
      ~stdin:(Abb.File.to_native Abb.File.stdin)
      ~stdout:(Abb.File.to_native Abb.File.stdout)
      ~stderr:(Abb.File.to_native Abb.File.stderr)
      Abb_intf.Process.{ exec_name; args; env = None; cwd = None }

  (* The child writes nothing and exits 0: the case that a spawn and a wait deliver an exit code. *)
  let exit_zero_test =
    Oth_abb.test
      ~desc:"Run a child that exits 0"
      ~name:"a child that exits 0 answers Exited 0"
      (fun () ->
        let open Abb.Future.Infix_monad in
        spawn "true" [ "true" ]
        >>= function
        | Error _ -> Oth.Assert.false_ "the child did not start"
        | Ok t ->
            Abb.Process.wait t
            >>| fun exit_code ->
            Oth_abb.Assert.Exit_code.zero ~fail_msg:"the child must exit 0" exit_code)

  (* The signal the case sends, and the constructor both schedulers must answer for it. SIGUSR1 is
     the one signal whose two encodings differ by more than a sign: libuv reports the platform [10]
     and [Unix.waitpid] reports [Sys.sigusr1 = -12]. *)
  let signalled_test =
    Oth_abb.test
      ~desc:"Run a child that kills itself with SIGUSR1"
      ~name:"a child that dies of SIGUSR1 answers Signaled SIGUSR1"
      (fun () ->
        let open Abb.Future.Infix_monad in
        spawn "sh" [ "sh"; "-c"; "kill -USR1 $$" ]
        >>= function
        | Error _ -> Oth.Assert.false_ "the child did not start"
        | Ok t -> (
            Abb.Process.wait t
            >>| function
            | Exit_code.Signaled signal ->
                Oth.Assert.true_
                  ~fail_msg:(Printf.sprintf "the child answered %s" (Signal.show signal))
                  (Signal.equal signal Signal.SIGUSR1)
            | Exit_code.Exited _ | Exit_code.Stopped _ ->
                Oth.Assert.false_ "the child reported no signal"))

  let test = Oth_abb.serial [ exit_zero_test; signalled_test ]
end

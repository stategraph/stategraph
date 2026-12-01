(** Scheduler based on Luv (libuv). *)
include Abb_intf.S with type Native.t = Unix.file_descr and type Process.Pid.native = int

(** [spawn_err ~prog ~env ~cwd err] is the exception that a failed [Luv.Process.spawn] of [prog]
    with [env] and [cwd] answers for [err]: [Abb_spawn.Spawn_failed] when [Unix] names the errno,
    and an exception that keeps the name and the text libuv gave it otherwise.

    libuv answers [ENOENT] both for a program that is not on [PATH] and for a program on [PATH] that
    did not start. The [PATH] search in [Abb_spawn.Spawn_failed] tells them apart. *)
val spawn_err :
  prog:string -> env:(string * string) list option -> cwd:string option -> Luv.Error.t -> exn

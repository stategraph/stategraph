(** Scheduler based on Luv (libuv). *)
include Abb_intf.S with type Native.t = Unix.file_descr and type Process.Pid.native = int

(** [spawn_err ~prog ~env ~cwd err] is the exception that a failed [Luv.Process.spawn] of [prog]
    with [env] and [cwd] answers for [err]: [Abb_spawn.Spawn_failed] when [Unix] names the errno,
    and an exception that keeps the name and the text libuv gave it otherwise.

    The parent resolves a bare [prog] with [Abb_spawn.resolve] before the spawn, so libuv answers
    [ENOENT] only for a program that the lookup found and the [exec] did not start, and for a path
    that holds a slash and is gone. The [PATH] search in [Abb_spawn.Spawn_failed] describes the
    candidate the lookup answered and the executable the [exec] failed on. The lookup runs on the
    loop domain for every spawn, where it blocks that domain for one [stat] and at most one [access]
    per [PATH] entry, and runs again on failure; libuv's child used to search off the loop. The move
    is an unmeasured trade: the alternatives are to classify only on the failure path, which changes
    the answer for a missing program in a missing [cwd], and to run the lookup on a pool thread,
    which changes when the failure is observed. [probe_cwd] charges the same cost for a [cwd] that
    is [Some dir]. *)
val spawn_err :
  prog:string -> env:(string * string) list option -> cwd:string option -> Luv.Error.t -> exn

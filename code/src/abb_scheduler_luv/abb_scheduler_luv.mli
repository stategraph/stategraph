(** Scheduler based on Luv (libuv). *)
include Abb_intf.S with type Native.t = Unix.file_descr and type Process.Pid.native = int

(** [spawn_err err prog] is the exception that a failed [Luv.Process.spawn] answers for [err]: a
    [Unix.Unix_error] with syscall ["execve"] when [Unix] names the errno, and an exception that
    keeps the name and the text libuv gave it otherwise. *)
val spawn_err : Luv.Error.t -> string -> exn

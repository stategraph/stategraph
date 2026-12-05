(** A scheduler based on [select]. It is fairly limited. As of this writing, Ocaml is compiled to
    only support 1024 concurrent file descriptors. This is meant to be the most portable solution
    but not for any high-performance application. For real workloads use [Abb_scheduler_luv]. *)
include Abb_intf.S with type Native.t = Unix.file_descr and type Process.Pid.native = int

(** The raw [fork]/[execve] helper that starts one child process with a working directory, an
    environment, redirected standard descriptors and a signal mask. A caller that starts a child by
    hand uses this module; the rest of the package stays private. *)
module Launcher = Abb_scheduler_select_launcher

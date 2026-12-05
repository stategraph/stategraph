(** Start a child process in a working directory of its own.

    The [Unix] process functions cannot give a child process its own working directory. This module
    fills that gap with a [fork], a [chdir] in the child, and an [execve], and it reports a failure
    to start through a pipe that dies with the [execve]. *)

(** [spawn ~sigprocmask ~cwd ~prog ~args ~env ~stdin ~stdout ~stderr ()] starts a child process and
    answers its process id.

    [args] is the full command line. Its first element is the name of the program, as in
    [Unix.create_process]. [prog] is the file that runs: a relative [prog] with no slash is resolved
    on [PATH] first, and the child runs with [args.(0)] as its name.

    [env], when it is [Some env], replaces the environment of the child. When it is [None], the
    child inherits the environment of this process. [cwd] is the working directory of the child;
    [None] uses the directory of this process.

    The child starts with the mask that [sigprocmask] names, applied the way [Unix.sigprocmask]
    applies it. The child resets the disposition of every signal to [SIG_DFL] before the [exec], so
    a signal that this process ignores is not ignored by the child.

    Raises [Unix.Unix_error] when the child does not start and the failure is not that of the
    program: ["chdir"] when the child cannot enter [cwd], and the operation of the stub itself
    (["pipe"], ["fcntl"], ["fork"], ["read"], ["dup"], ["dup2"] or ["sigprocmask"]) with the object
    that operation failed on.

    Raises [Abb_spawn.Spawn_failed] for every failure of the [execve]: [ENOENT] when no [PATH] entry
    holds [prog], [EACCES] when the last candidate has no execute bit, and [ENOEXEC] for a text file
    with no [!#] line. A script whose interpreter is missing answers [ENOENT] too. *)
val spawn :
  sigprocmask:Unix.sigprocmask_command * int list ->
  cwd:string option ->
  prog:string ->
  args:string array ->
  env:(string * string) list option ->
  stdin:Unix.file_descr ->
  stdout:Unix.file_descr ->
  stderr:Unix.file_descr ->
  unit ->
  int

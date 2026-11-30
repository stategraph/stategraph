(** Spawning of a child process in a working directory of choice.

    The [Unix] process functions cannot give a child process its own working directory. This library
    fills that gap with the [spawn] library, which changes the directory in the child process before
    the program starts. *)

(** [create_process ~cwd ~prog ~args ~env ~stdin ~stdout ~stderr] starts a new process and returns
    its process id.

    [args] is the full command line. Its first element is the name of the program, as in
    [Unix.create_process].

    [env], when it is [Some env], is the full environment of the child process. It replaces the
    environment of this process. When it is [None], the child process inherits the environment of
    this process.

    [cwd] is the working directory of the child process. [None] runs it in the directory of this
    process.

    A [prog] that is relative and holds no slash is searched on [PATH]. The search uses [PATH] of
    the child environment when [env] is [Some env], and [PATH] of this process when it is [None] —
    the child process searches the [PATH] of its own environment, so the search must find the same
    program. A relative or empty entry of [PATH] resolves against [cwd], or against the directory of
    this process when [cwd] is [None]. A [prog] that holds a slash, or an absolute [prog], is not
    searched. The search stops at the first file that carries the execute bit, the way [execvp]
    does. When no [PATH] entry holds [prog], this process raises [ENOENT] on [prog]. When the
    entries hold [prog] but none carries the execute bit, it raises [EACCES] on the last such file,
    the error [execve] itself would answer.

    The child process starts with the signal mask the [sigprocmask] pair names, a [SIG_SETMASK] set.
    The default is the mask of the thread that calls this function, read with {!current_sigmask} at
    the call, so the child sees the mask of the code that asked for the spawn. A caller that runs
    this function on some other thread than its own — a scheduler's pool thread — passes the mask of
    the thread its own caller was on instead. A text file with no [!#] line does not run through
    [/bin/sh]: [Spawn.spawn] does not retry with the shell the way [execvp] does, and this library
    does not add that retry.

    Raises [Unix.Unix_error] when the child process cannot start. *)
val create_process :
  ?sigprocmask:Unix.sigprocmask_command * int list ->
  cwd:string option ->
  prog:string ->
  args:string array ->
  env:(string * string) list option ->
  stdin:Unix.file_descr ->
  stdout:Unix.file_descr ->
  stderr:Unix.file_descr ->
  unit ->
  int

(** [current_sigmask ()] is the list of the signals the thread that calls it has blocked, as the set
    {!create_process}'s [sigprocmask] takes for [SIG_SETMASK]. *)
val current_sigmask : unit -> int list

(** The search of a program name on [PATH], and the record of why a child process did not start.

    A scheduler starts the child process itself. This library keeps the two rules that the start
    must not lose: how a bare program name is found on [PATH], and how the failure to start a
    program is described to a caller. *)

(** [find_on_path ~env ~cwd prog] is the file that [prog] names. A [prog] that holds a slash, or an
    absolute [prog], is answered unchanged and no search runs. A relative [prog] with no slash is
    searched on [PATH] with the rules of {!Path_search}, and a relative or empty [PATH] entry
    resolves against [cwd], or against the directory of this process when [cwd] is [None].

    A directory of this process that is gone raises nothing: the search then answers as if the
    directory were ["."].

    Raises [ENOENT] on [prog] when no [PATH] entry holds it, and [EACCES] on the last candidate that
    has no execute bit. *)
val find_on_path : env:(string * string) list option -> cwd:string option -> string -> string

(** The search of a bare program name on [PATH], with the rules of {!find_on_path}. *)
module Path_search : sig
  (** The environment that gives the [PATH] of the search. *)
  type source =
    | Child_env  (** The environment of the child holds [PATH]. *)
    | Process_env  (** The child inherits the environment of this process, which holds [PATH]. *)
    | Default  (** No [PATH]: the search uses ["/bin:/usr/bin"]. *)
  [@@deriving show, eq]

  (** The result of the search. *)
  type hit =
    | Executable of string  (** The first file on [PATH] with the execute bit. *)
    | Not_executable of string
        (** No file on [PATH] has the execute bit: the last file without it. *)
    | Not_found  (** No [PATH] entry holds the program. *)
  [@@deriving show, eq]

  type t = {
    path : string;  (** The [PATH] that the search read. *)
    source : source;
    hit : hit;
  }
  [@@deriving show, eq]

  (** [run ~env ~dir prog] searches [prog] on the [PATH] that [env] gives, as {!find_on_path} does.
      [dir] is the directory against which a relative or empty [PATH] entry resolves. *)
  val run : env:(string * string) list option -> dir:string -> string -> t
end

(** Why a child process did not start. *)
module Spawn_error : sig
  type t = {
    errno : Unix.error;  (** The error of the spawn. *)
    prog : string;  (** The program, as the caller named it. *)
    cwd : string option;  (** The working directory of the child. *)
    search : Path_search.t option;
        (** The [PATH] search of [prog], done again after the failure. [None] when [prog] is not
            searched on [PATH]: it holds a slash, or it is absolute. *)
  }
  [@@deriving show, eq]

  (** [make ~errno ~prog ~env ~cwd] is the failure [errno] of the spawn of [prog] with [env] and
      [cwd]. It searches [prog] on [PATH] again, so the failure tells a program that is not on
      [PATH] from a program that is on [PATH] but did not start: a script whose interpreter is
      missing, or a working directory that the child cannot enter. *)
  val make :
    errno:Unix.error -> prog:string -> env:(string * string) list option -> cwd:string option -> t

  (** [to_string t] is the text of the failure, for example:
      {v
      spawn of "git" failed: No such file or directory; PATH search (PATH of the child environment: /usr/local/bin:/opt/homebrew/bin): found /opt/homebrew/bin/git; cwd=/work/repo
      v} *)
  val to_string : t -> string
end

(** A child process that did not start. [Printexc.to_string] renders it with
    {!Spawn_error.to_string}. *)
exception Spawn_failed of Spawn_error.t

(** [resolve ~prog ~env ~cwd] is {!find_on_path} with its two lookup failures answered as
    {!Spawn_error} records of [ENOENT] and [EACCES]: the record names [prog], [env] and [cwd], so
    the caller reads which lookup failed and not only the errno. The lookup runs once, in this
    process. *)
val resolve :
  prog:string ->
  env:(string * string) list option ->
  cwd:string option ->
  (string, Spawn_error.t) result

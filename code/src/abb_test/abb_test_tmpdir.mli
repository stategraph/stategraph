(** A private temporary directory and a script writer, shared by the test suites that start a child
    process. Both helpers are synchronous: a suite whose cleanup must wait for a future cannot use
    {!with_temp_dir} and keeps its own copy.

    The module lives in [abb_test] because that library is already the cross-package async test
    support of the repository, and it is exported to the public mirror with the rest of that
    library. *)

(** [with_temp_dir name f] runs [f] with a private empty directory that is removed when [f] returns,
    also when it raises. [name] gains the process id, so two concurrent suites do not collide. *)
val with_temp_dir : string -> (string -> 'a) -> 'a

(** [write_script dir name contents] writes [contents] to [dir/name] with mode [0o755]. It fails
    when that file already exists. *)
val write_script : string -> string -> string -> unit

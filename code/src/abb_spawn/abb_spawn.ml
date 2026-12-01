let default_path = "/bin:/usr/bin"

(* The search path is the [PATH] of the child environment when the caller gives one, and the
   [PATH] of this process otherwise. When neither holds a [PATH], the child has none either, and
   the search falls back to [default_path], like execvp does. *)
let path_entries env =
  let path =
    CCOption.map_or
      ~default:(Sys.getenv_opt "PATH")
      (fun env -> Sln_list.String.assoc_opt "PATH" env)
      env
  in
  CCString.Split.list_cpy ~by:":" (CCOption.get_or ~default:default_path path)

(* A PATH entry of "" means the working directory of the child process, and a relative entry is
   relative to it. The search runs in this process, so both are resolved against [dir]. *)
let path_entry_dir ~dir entry =
  match entry with
  | "" -> dir
  | entry -> if Filename.is_relative entry then Filename.concat dir entry else entry

(* The hit the search stops at: the first file with the name that carries the execute bit.
   [execvp] records a file without the bit and keeps searching, and answers [EACCES] when the PATH
   runs out, so the search does the same. *)
let find_on_path ~env ~dir prog =
  let rec go denied = function
    | [] -> (
        match denied with
        | Some candidate -> raise (Unix.Unix_error (Unix.EACCES, "execve", candidate))
        | None -> raise (Unix.Unix_error (Unix.ENOENT, "execve", prog)))
    | entry :: rest -> (
        let candidate = Filename.concat (path_entry_dir ~dir entry) prog in
        match Unix.stat candidate with
        | { Unix.st_kind = Unix.S_REG; _ } -> (
            match Unix.access candidate [ Unix.X_OK ] with
            | () -> candidate
            | exception Unix.Unix_error _ -> go (Some candidate) rest)
        | _ -> go denied rest
        | exception Unix.Unix_error _ -> go denied rest)
  in
  go None (path_entries env)

let env_strings env = CCList.map (fun (k, v) -> CCString.concat "=" [ k; v ]) env

(* The signals this thread blocks. [SIG_BLOCK] with an empty list adds nothing, so this only reads.
   [Spawn.spawn] unblocks every signal in the child unless it is told otherwise; giving it this mask
   is what "the child inherits the mask of the caller" means. *)
let current_sigmask () = Unix.sigprocmask Unix.SIG_BLOCK []

(* One path for both arms. [Spawn.spawn] takes the working directory itself, so a caller that gives
   none needs no separate implementation, and the program is resolved once, here, for both. *)
let create_process
    ?(sigprocmask = (Unix.SIG_SETMASK, current_sigmask ()))
    ~cwd
    ~prog
    ~args
    ~env
    ~stdin
    ~stdout
    ~stderr
    () =
  let prog =
    if Filename.is_relative prog && not (CCString.contains prog '/') then
      let search_dir = CCOption.get_or ~default:(Sys.getcwd ()) cwd in
      (* The child changes directory before it starts, so a relative candidate would resolve
         against the child's directory and double the path. *)
      let search_dir =
        if Filename.is_relative search_dir then Filename.concat (Sys.getcwd ()) search_dir
        else search_dir
      in
      find_on_path ~env ~dir:search_dir prog
    else prog
  in
  Spawn.spawn
    ?cwd:(CCOption.map (fun dir -> Spawn.Working_dir.Path dir) cwd)
    ?env:(CCOption.map (fun env -> Spawn.Env.of_list (env_strings env)) env)
    ~sigprocmask
      (* [vfork] from a pool thread of a multithreaded process is undefined, and this is the only
       [Spawn.spawn] call of the repository, so the backend is fixed here. *)
    ~unix_backend:Spawn.Unix_backend.Fork
    ~prog
    ~argv:(CCArray.to_list args)
    ~stdin
    ~stdout
    ~stderr
    ()

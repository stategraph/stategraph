module Path_search = struct
  type source =
    | Child_env
    | Process_env
    | Default
  [@@deriving show, eq]

  type hit =
    | Executable of string
    | Not_executable of string
    | Not_found
  [@@deriving show, eq]

  type t = {
    path : string;
    source : source;
    hit : hit;
  }
  [@@deriving show, eq]

  let default_path = "/bin:/usr/bin"

  let path_and_source env =
    let given =
      CCOption.map_or
        ~default:(CCOption.map (fun path -> (path, Process_env)) (Sys.getenv_opt "PATH"))
        (fun env ->
          CCOption.map (fun path -> (path, Child_env)) (Sln_list.String.assoc_opt "PATH" env))
        env
    in
    CCOption.get_or ~default:(default_path, Default) given

  (* A PATH entry of "" means the working directory of the child process, and a relative entry is
     relative to it. The search runs in this process, so both are resolved against [dir]. *)
  let entry_dir ~dir entry =
    match entry with
    | "" -> dir
    | entry -> if Filename.is_relative entry then Filename.concat dir entry else entry

  (* [execvp] records a file without the execute bit and keeps searching, so the search does the
     same and reports the last such file only when no entry holds an executable one. *)
  let run ~env ~dir prog =
    let path, source = path_and_source env in
    let rec go denied = function
      | [] -> CCOption.map_or ~default:Not_found (fun file -> Not_executable file) denied
      | entry :: rest -> (
          let candidate = Filename.concat (entry_dir ~dir entry) prog in
          match Unix.stat candidate with
          | { Unix.st_kind = Unix.S_REG; _ } -> (
              match Unix.access candidate [ Unix.X_OK ] with
              | () -> Executable candidate
              | exception Unix.Unix_error _ -> go (Some candidate) rest)
          | _ -> go denied rest
          | exception Unix.Unix_error _ -> go denied rest)
    in
    { path; source; hit = go None (CCString.Split.list_cpy ~by:":" path) }
end

let is_searched prog = Filename.is_relative prog && not (CCString.contains prog '/')

(* The child changes directory before it starts, so a relative candidate would resolve against the
   child's directory and double the path. The search therefore resolves against an absolute
   directory. *)
let search_dir cwd =
  let dir = CCOption.get_or ~default:(Sys.getcwd ()) cwd in
  if Filename.is_relative dir then Filename.concat (Sys.getcwd ()) dir else dir

let find_on_path ~env ~dir prog =
  let module P = Path_search in
  match (P.run ~env ~dir prog).P.hit with
  | P.Executable file -> file
  | P.Not_executable file -> raise (Unix.Unix_error (Unix.EACCES, "execve", file))
  | P.Not_found -> raise (Unix.Unix_error (Unix.ENOENT, "execve", prog))

module Spawn_error = struct
  type t = {
    errno :
      (Unix.error
      [@printer fun fmt err -> Format.pp_print_string fmt (Unix.error_message err)] [@equal ( = )]);
    prog : string;
    cwd : string option;
    search : Path_search.t option;
  }
  [@@deriving show, eq]

  let make ~errno ~prog ~env ~cwd =
    (* The search only explains a failure, so a working directory of this process that is gone
       must not raise here: its relative entries then find nothing. *)
    let dir = try search_dir cwd with Sys_error _ -> CCOption.get_or ~default:"." cwd in
    let search = if is_searched prog then Some (Path_search.run ~env ~dir prog) else None in
    { errno; prog; cwd; search }

  let search_text = function
    | None -> "not searched on PATH"
    | Some search ->
        let module P = Path_search in
        let source =
          match search.P.source with
          | P.Child_env -> "PATH of the child environment"
          | P.Process_env -> "PATH of this process"
          | P.Default -> "no PATH, the default"
        in
        let hit =
          match search.P.hit with
          | P.Executable file -> "found " ^ file
          | P.Not_executable file -> "found " ^ file ^ " without the execute bit"
          | P.Not_found -> "not found"
        in
        Printf.sprintf "PATH search (%s: %s): %s" source search.P.path hit

  let to_string t =
    Printf.sprintf
      "spawn of %S failed: %s; %s; cwd=%s"
      t.prog
      (Unix.error_message t.errno)
      (search_text t.search)
      (CCOption.get_or ~default:"the directory of this process" t.cwd)
end

exception Spawn_failed of Spawn_error.t

let () =
  Printexc.register_printer (function
    | Spawn_failed err -> Some (Spawn_error.to_string err)
    | _ -> None)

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
  let prog = if is_searched prog then find_on_path ~env ~dir:(search_dir cwd) prog else prog in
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

external unsafe_int_of_file_descr : Unix.file_descr -> int = "%identity"

(* The stub maps this code back to the command, because the runtime's own numbering of the three
   commands is private to it. *)
let command_code = function
  | Unix.SIG_BLOCK -> 0
  | Unix.SIG_UNBLOCK -> 1
  | Unix.SIG_SETMASK -> 2

(* [execve] takes the environment as a [K=V] array. *)
let env_strings env = CCArray.of_list (CCList.map (fun (k, v) -> k ^ "=" ^ v) env)

external spawn_stub :
  prog:string ->
  argv:string array ->
  env:string array option ->
  cwd:string option ->
  std_fds:int array ->
  sigprocmask_command:int ->
  blocked_signals:int array ->
  unit ->
  int
  = "caml_abb_scheduler_select_launcher_spawn_bytecode" "caml_abb_scheduler_select_launcher_spawn"

let spawn ~sigprocmask ~cwd ~prog ~args ~env ~stdin ~stdout ~stderr () =
  let command, signals = sigprocmask in
  (* A lookup that fails is raised as [Spawn_failed]: the caller of this function answers every
     failure as an exception, so the lookup failure keeps the shape [sgc] classifies. The resolved
     name goes to the stub only; the [execve] failure below still records [prog] as the caller
     named it, so the record holds the [PATH] search. *)
  let resolved_prog =
    match Abb_spawn.resolve ~prog ~env ~cwd with
    | Ok resolved -> resolved
    | Error err -> raise (Abb_spawn.Spawn_failed err)
  in
  try
    spawn_stub
      ~prog:resolved_prog
      ~argv:args
      ~env:(CCOption.map env_strings env)
      ~cwd
      ~std_fds:
        [|
          unsafe_int_of_file_descr stdin;
          unsafe_int_of_file_descr stdout;
          unsafe_int_of_file_descr stderr;
        |]
      ~sigprocmask_command:(command_code command)
      ~blocked_signals:(CCArray.of_list signals)
      ()
    (* The child answers its own [execve] failure, so this arm covers the child only. Every other
     operation keeps its raw exception: [sgc] reads a missing working directory from ["chdir"]. *)
  with Unix.Unix_error (errno, "execve", _) ->
    raise (Abb_spawn.Spawn_failed (Abb_spawn.Spawn_error.make ~errno ~prog ~env ~cwd))

(* The two helpers are synchronous on purpose. [code/tests/abb_scheduler_luv/spawn_err.ml] needs a
   cleanup that waits for the future of the case, and the [Fun.protect] form would remove the
   directory while the child still runs, so that suite keeps its own copy. *)

(* Runs [f] with a private empty directory that is removed afterwards. *)
let with_temp_dir name f =
  let dir =
    Filename.concat (Filename.get_temp_dir_name ()) (name ^ "-" ^ string_of_int (Unix.getpid ()))
  in
  Unix.mkdir dir 0o700;
  Fun.protect
    ~finally:(fun () ->
      Sys.readdir dir |> Array.iter (fun file -> Unix.unlink (Filename.concat dir file));
      Unix.rmdir dir)
    (fun () -> f dir)

let write_script dir name contents =
  let path = Filename.concat dir name in
  let fd = Unix.openfile path [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL ] 0o755 in
  let bytes = Bytes.of_string contents in
  let rec write_all offset =
    if offset < Bytes.length bytes then
      write_all (offset + Unix.write fd bytes offset (Bytes.length bytes - offset))
  in
  write_all 0;
  Unix.close fd

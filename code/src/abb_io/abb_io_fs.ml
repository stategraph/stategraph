(* Remove [path] and everything under it. A symbolic link is unlinked, never followed: a link
   must not reach the tree it names. An absent path is nothing to do; any other failure of the
   inspection is raised, because the caller asked for a path that is gone. *)
let rec rm_rf_sync path =
  match Unix.lstat path with
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()
  | exception Unix.Unix_error (err, _, _) -> raise (Unix.Unix_error (err, "lstat", path))
  | info -> (
      match info.Unix.st_kind with
      | Unix.S_DIR ->
          Array.iter (fun entry -> rm_rf_sync (Filename.concat path entry)) (Sys.readdir path);
          Unix.rmdir path
      | Unix.S_REG | Unix.S_LNK | Unix.S_CHR | Unix.S_BLK | Unix.S_FIFO | Unix.S_SOCK ->
          Unix.unlink path)

module Make (Abb : Abb_intf.S) = struct
  (* The removal of a large tree can run for a long time, so it runs on a thread and never blocks
     the scheduler. *)
  let rm_rf path = Abb.Thread.run (fun () -> rm_rf_sync path)
end

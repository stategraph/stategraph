let concat_many root segments = CCList.fold_left Filename.concat root segments

let normalize_path path =
  let is_abs = CCString.prefix ~pre:"/" path in
  let parts = CCString.split_on_char '/' path in
  let rec process_parts acc = function
    | [] -> CCList.rev acc
    | "." :: rest | "" :: rest -> process_parts acc rest
    | ".." :: rest -> (
        match acc with
        | ".." :: _ -> process_parts (".." :: acc) rest
        | _ :: prev_acc -> process_parts prev_acc rest
        | [] -> if is_abs then process_parts [] rest else process_parts (".." :: acc) rest)
    | part :: rest -> process_parts (part :: acc) rest
  in
  let processed = process_parts [] parts in
  let res = CCString.concat "/" processed in
  if is_abs then "/" ^ res else if res = "" then "." else res

let has_no_parent_escape path =
  let n = normalize_path path in
  Filename.is_relative n && n <> ".." && not (CCString.prefix ~pre:"../" n)

(* Split a normalized non-absolute path into segments. [.] becomes the empty list so both
   [relpath ~from:"." ~to_:"a/b"] and [relpath ~from:"a/b" ~to_:"a/b"] work without special cases. *)
let segments_of_normalized n = if n = "." then [] else CCString.split_on_char '/' n

let relpath ~from ~to_ =
  let nfrom = normalize_path from in
  let nto = normalize_path to_ in
  assert (Filename.is_relative nfrom && Filename.is_relative nto);
  let from_segs = segments_of_normalized nfrom in
  let to_segs = segments_of_normalized nto in
  let rec drop_common a b =
    match (a, b) with
    | ah :: at, bh :: bt when ah = bh -> drop_common at bt
    | _ -> (a, b)
  in
  let from_rem, to_rem = drop_common from_segs to_segs in
  let ups = CCList.map (fun _ -> "..") from_rem in
  let segments = ups @ to_rem in
  match segments with
  | [] -> "."
  | _ -> CCString.concat "/" segments

let under ~root path =
  let realpath p = try Some (Unix.realpath p) with Unix.Unix_error _ -> None in
  match (realpath root, realpath path) with
  | Some root, Some path when CCString.equal root path -> Some ""
  | Some root, Some path when CCString.prefix ~pre:(root ^ "/") path ->
      Some (CCString.drop (CCString.length root + 1) path)
  | Some _, Some _ | Some _, None | None, _ -> None

let classify_path ~scope filepath =
  let normalized = normalize_path filepath in
  let scope_rel =
    CCOption.flat_map
      (fun src ->
        let src_norm = normalize_path src in
        if src_norm = "." then
          if Filename.is_relative normalized && has_no_parent_escape normalized then Some normalized
          else None
        else if normalized = src_norm then Some ""
        else if
          CCString.prefix ~pre:(src_norm ^ "/") normalized
          && CCString.length normalized > CCString.length src_norm + 1
        then Some (CCString.drop (CCString.length src_norm + 1) normalized)
        else None)
      scope
  in
  match scope_rel with
  | Some rel -> `In_scope rel
  | None ->
      if has_no_parent_escape filepath then `In_tree (if normalized = "." then "" else normalized)
      else `Outside

(* [Sys.file_exists] follows a symlink, so a dangling one answers [false] and reaches the [mkdir]
   below, which answers [EEXIST]. Neither test on its own says the path is a directory, and a [()]
   for anything else pushes the failure to a later [openfile] with an unrelated errno. [Unix.lstat]
   and not [Sys.is_directory]: the latter raises [Sys_error] for a path that is not there, and a
   symlink must be refused even when its target is a directory. A failure of the [lstat] itself
   keeps its own syscall name. *)
let require_directory path =
  match Unix.lstat path with
  | { Unix.st_kind = Unix.S_DIR; _ } -> ()
  | _ -> raise (Unix.Unix_error (Unix.ENOTDIR, "mkdir", path))

let rec mkdir_p path =
  if CCString.equal path "/" || CCString.equal path "." || CCString.equal path "" then ()
  else if Sys.file_exists path then require_directory path
  else (
    mkdir_p (Filename.dirname path);
    (* An already-created directory is not an error: concurrent callers building overlapping trees
       would otherwise race between the [file_exists] test above and this [mkdir]. Every other
       failure — a parent that is no file, a mode that forbids the create, a full disk — is the
       caller's to report, so it propagates. [Unix.mkdir] and not [Sys.mkdir] because only the
       former carries the errno that tells the two apart. *)
    try Unix.mkdir path 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> require_directory path)

let write_file ~dir ~filepath content =
  let full = Filename.concat dir filepath in
  mkdir_p (Filename.dirname full);
  CCIO.with_out full (fun oc -> output_string oc content)

(* Permission bits only.  The set-user-ID, set-group-ID and sticky bits are deliberately dropped:
   they are recorded nowhere that reads this and restaging one would grant a privilege the source
   tree's owner never asked us to reproduce. *)
let perm_mask = 0o777

let mode_of_path ~default path =
  try (Unix.stat path).Unix.st_perm land perm_mask with Unix.Unix_error _ -> default

type chmod_err = [ `Chmod_err of string * string ] [@@deriving show]

let chmod path mode =
  try Ok (Unix.chmod path (mode land perm_mask))
  with Unix.Unix_error (err, _, _) -> Error (`Chmod_err (path, Unix.error_message err))

(* The mode a credential file gets: owner read and write, nothing for anybody else. *)
let private_mode = 0o600

(* A symlink at the destination is refused, not followed: the create open would follow it and write
   the credential through the link into its target. [ENOTDIR] keeps one errno for every refusal
   where the destination is not a plain file. A destination that is not there is the normal create
   case. *)
let check_destination path =
  match Unix.lstat path with
  | { Unix.st_kind = Unix.S_LNK; _ } -> raise (Unix.Unix_error (Unix.ENOTDIR, "open", path))
  | {
   Unix.st_kind = Unix.S_DIR | Unix.S_BLK | Unix.S_CHR | Unix.S_FIFO | Unix.S_REG | Unix.S_SOCK;
   _;
  } -> ()
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()

(* The credential goes into a fresh temporary file in the destination directory, and the rename
   publishes it under the destination name. A failure anywhere in the write then leaves the
   destination as it was, instead of leaving a half-written credential behind it.

   The mode is set on the descriptor, before the first byte. The temporary file is created at
   [0o600] and [fchmod] asserts it again, so the published file is private whatever the umask is
   when the call runs.

   [set_close_on_exec] keeps a sibling fork from inheriting the descriptor and holding the file open
   past this write.

   Every failure is a [Sys_error]. [mkdir_p], [temp_file], [fchmod] and [rename] raise
   [Unix.Unix_error], and the channel reports a failure of the open, the write and the close as
   [Sys_error]; the [Unix.Unix_error] is translated here, so a caller needs one handler.
   [sgc_orc_run_setup.ml] catches [Sys_error] alone in the tf cloud arm and both exception types in
   the ssh arm, and [sgc_orc_run_workflow_step_common.ml] adds an [exception exn] fallback. *)
let write_private_file ~dir ~filepath content =
  let full = Filename.concat dir filepath in
  let parent = Filename.dirname full in
  let parent_pre_existed = Sys.file_exists parent in
  let cleanup () =
    (* A parent this call created is removed again when the write fails, so a refused credential
       write does not leave an empty directory behind it. [rmdir] answers [ENOTEMPTY] when a
       concurrent caller put something in it, and that failure is dropped. *)
    if not parent_pre_existed then try Unix.rmdir parent with Unix.Unix_error _ -> ()
  in
  let write () =
    mkdir_p parent;
    check_destination full;
    (* [open_temp_file] makes the name and opens the channel in one call, so this write reaches the
       file it created. [temp_file] answers a name alone, and the second open of that name — by
       [CCIO.with_out] — can follow a symlink a concurrent caller put there between the two calls.
       OCaml's [Unix.open_flag] has no [O_NOFOLLOW], so the one call is the whole defence. *)
    let temp, oc = Filename.open_temp_file ~temp_dir:parent (Filename.basename full) "" in
    Fun.protect
      ~finally:(fun () -> try Unix.unlink temp with Unix.Unix_error _ -> ())
      (fun () ->
        (* A raise between the open and the close must not leave the descriptor open. The
           [close_out_noerr] is the cleanup only: the [close_out] below is the one that reports a
           close-time failure to the caller. *)
        Fun.protect
          ~finally:(fun () -> close_out_noerr oc)
          (fun () ->
            let fd = Unix.descr_of_out_channel oc in
            Unix.set_close_on_exec fd;
            Unix.fchmod fd private_mode;
            output_string oc content;
            flush oc;
            (* The rename publishes the name; without a sync the host can lose power between the
               two and publish the name of a file whose bytes never reached the disk. *)
            Unix.fsync fd;
            close_out oc);
        Unix.rename temp full)
  in
  try write () with
  | Unix.Unix_error (err, fn, arg) ->
      cleanup ();
      raise (Sys_error (Printf.sprintf "%s %s: %s" fn arg (Unix.error_message err)))
  | Sys_error _ as exn ->
      cleanup ();
      raise exn

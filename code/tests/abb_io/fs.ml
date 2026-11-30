module Abb = Abb_scheduler_select
module Oth_abb = Oth_abb.Make (Abb)
module Fut_comb = Abb_fc.Make (Abb.Future)
module Fs = Abb_io_fs.Make (Abb)

(* [temp_tree] is [(outer, tree)]: a fresh [outer] directory with a [tree] directory in it. The
   tests remove [tree] and judge the damage by what [outer] still holds. *)
let temp_tree () =
  let outer = Filename.temp_dir "abb_io_fs_test" "" in
  let tree = Filename.concat outer "tree" in
  Unix.mkdir tree 0o755;
  (outer, tree)

let write_file path contents = CCIO.with_out path (fun oc -> output_string oc contents)
let read_file path = In_channel.with_open_text path CCIO.read_all

let test_removes_symlink_loop =
  Oth_abb.test ~name:"rm_rf removes a tree with a symlink loop" (fun () ->
      let open Abb.Future.Infix_monad in
      let outer, tree = temp_tree () in
      let sentinel = Filename.concat outer "sentinel" in
      write_file sentinel "keep";
      write_file (Filename.concat tree "file") "data";
      (* A link to the tree itself and a link to the parent: a [rm_rf] that followed links would
         loop forever or delete [outer], so both must be unlinked as plain links. *)
      Unix.symlink ".." (Filename.concat tree "up");
      Unix.symlink "." (Filename.concat tree "self");
      Fut_comb.with_finally
        (fun () ->
          Fs.rm_rf tree
          >>= fun () ->
          Oth.Assert.Eq.bool ~expected:false ~actual:(Sys.file_exists tree);
          Oth.Assert.Eq.string ~expected:"keep" ~actual:(read_file sentinel);
          Abb.Future.return ())
        ~finally:(fun () -> Fs.rm_rf outer))

let test_leaves_the_target_of_an_outside_link =
  Oth_abb.test ~name:"rm_rf unlinks a link out of the tree, never its target" (fun () ->
      let open Abb.Future.Infix_monad in
      let outer, tree = temp_tree () in
      let sentinel = Filename.concat outer "sentinel" in
      write_file sentinel "keep";
      Unix.symlink sentinel (Filename.concat tree "link");
      Fut_comb.with_finally
        (fun () ->
          Fs.rm_rf tree
          >>= fun () ->
          Oth.Assert.Eq.bool ~expected:false ~actual:(Sys.file_exists tree);
          Oth.Assert.Eq.string ~expected:"keep" ~actual:(read_file sentinel);
          Abb.Future.return ())
        ~finally:(fun () -> Fs.rm_rf outer))

let test_absent_path_is_noop =
  Oth_abb.test ~name:"rm_rf of an absent path is a no-op" (fun () ->
      let outer = Filename.temp_dir "abb_io_fs_test" "" in
      Fut_comb.with_finally
        (fun () -> Fs.rm_rf (Filename.concat outer "absent"))
        ~finally:(fun () -> Fs.rm_rf outer))

let test =
  Oth_abb.parallel
    [
      test_removes_symlink_loop; test_leaves_the_target_of_an_outside_link; test_absent_path_is_noop;
    ]

let () =
  Random.self_init ();
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Fut_comb.return_ok ())
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () -> test)

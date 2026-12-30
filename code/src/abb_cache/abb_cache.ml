module Make (Abb : Abb_intf.S) = struct
  module Abb_io_file = Abb_io_file.Make (Abb)
  module Fut_comb = Abb_fc.Make (Abb.Future)

  (* Read a settled future without driving it. *)
  let peek future =
    match Abb.Future.state future with
    | `Det result -> Some result
    | `Undet | `Aborted | `Exn _ -> None

  module type S = sig
    type k
    type args
    type v
    type err

    val fetch : args -> (v, err) result Abb.Future.t
    val equal_k : k -> k -> bool
    val weight : v -> int
  end

  module type SRC = sig
    type opts
    type t
    type k
    type args
    type v
    type err

    val create : opts -> t
    val fetch : t -> k -> args -> (v, err) result Abb.Future.t
    val lookup : t -> k -> (v, err) result option Abb.Future.t
    val store : t -> k -> v -> (unit, err) result Abb.Future.t
    val touch : t -> k -> unit Abb.Future.t
  end

  module Passthrough = struct
    module Make (M : S) = struct
      type opts = unit
      type t = unit
      type k = M.k
      type args = M.args
      type v = M.v
      type err = M.err

      let create () = ()
      let fetch () _ = M.fetch
      let lookup () _ = Abb.Future.return None
      let store () _ _ = Fut_comb.return_ok ()
      let touch () _ = Abb.Future.return ()
    end
  end

  module Memo = struct
    type opts = {
      on_hit : unit -> unit;
      on_miss : unit -> unit;
    }

    module Make (M : S) = struct
      type nonrec opts = opts

      type t = {
        opts : opts;
        cache : (M.k, (M.v, M.err) result Abb.Future.t * int) Hashtbl.t;
        mutable next_generation : int;
      }

      type k = M.k
      type args = M.args
      type v = M.v
      type err = M.err

      let fresh_generation t =
        let generation = t.next_generation in
        t.next_generation <- generation + 1;
        generation

      (* A source that returns at once finishes before [fetch] installs the entry. The newest
         generation identifies that construction window, and only that generation or a superseded
         fetch of the newest generation may mutate the cache. *)
      let with_fetch_generation t k generation f =
        match CCHashtbl.get t.cache k with
        | Some (_, current_generation) when current_generation = generation -> f ()
        | (Some (_, _) | None) when generation = t.next_generation - 1 -> f ()
        | Some (_, _) | None -> ()

      let remove_settled_error t k generation ret =
        match peek ret with
        | Some (Error _) ->
            with_fetch_generation t k generation (fun () -> Hashtbl.remove t.cache k)
        | Some (Ok _) | None -> ()

      let create opts = { opts; cache = Hashtbl.create 10; next_generation = 0 }

      let lookup t k =
        CCHashtbl.get t.cache k
        |> CCOption.flat_map (fun (future, _) -> peek future)
        |> Abb.Future.return

      let store t k v =
        let generation = fresh_generation t in
        Hashtbl.replace t.cache k (Fut_comb.return_ok v, generation);
        Fut_comb.return_ok ()

      let touch _ _ = Abb.Future.return ()

      let fetch t k args =
        match CCHashtbl.get t.cache k with
        | Some (v, _) ->
            t.opts.on_hit ();
            v
        | None ->
            let open Abb.Future.Infix_monad in
            t.opts.on_miss ();
            let generation = fresh_generation t in
            let ret =
              Fut_comb.guard (fun () ->
                  M.fetch args
                  >>= function
                  | Ok _ as r -> Abb.Future.return r
                  | Error _ as err ->
                      with_fetch_generation t k generation (fun () -> Hashtbl.remove t.cache k);
                      Abb.Future.return err)
            in
            Hashtbl.replace t.cache k (ret, generation);
            remove_settled_error t k generation ret;
            Abb.Future.fork ret >>= fun _ -> ret
    end
  end

  module Lru = struct
    type opts = {
      on_hit : unit -> unit;
      on_miss : unit -> unit;
      on_evict : unit -> unit;
      capacity : int;
    }

    module Make (M : S) = struct
      module Lru_k = struct
        type t = M.k

        let equal = M.equal_k
        let hash = Hashtbl.hash
      end

      module Lru_v = struct
        type t = (M.v, M.err) result Abb.Future.t * int

        let weight v =
          match Abb.Future.state (fst v) with
          | `Det (Ok v) ->
              let weight = M.weight v in
              assert (weight >= 0);
              CCInt.max 1 weight
          | `Undet -> 1
          | `Det (Error _) | `Aborted | `Exn _ ->
              (* All errors are 1, but errors are removed immediately so this is
                 really more of a dummy value. *)
              1
      end

      module Lru = Lru.M.Make (Lru_k) (Lru_v)

      type nonrec opts = opts

      type t = {
        opts : opts;
        cache : Lru.t;
        mutable next_generation : int;
      }

      type k = M.k
      type args = M.args
      type v = M.v
      type err = M.err

      let fresh_generation t =
        let generation = t.next_generation in
        t.next_generation <- generation + 1;
        generation

      (* A source that returns at once finishes before [fetch] installs the entry. The newest
         generation identifies that construction window, and only that generation or a superseded
         fetch of the newest generation may mutate the cache. *)
      let with_fetch_generation t k generation f =
        match Lru.find k t.cache with
        | Some (_, current_generation) when current_generation = generation -> f ()
        | (Some (_, _) | None) when generation = t.next_generation - 1 -> f ()
        | Some (_, _) | None -> ()

      let remove_settled_error t k generation ret =
        match peek ret with
        | Some (Error _) -> with_fetch_generation t k generation (fun () -> Lru.remove k t.cache)
        | Some (Ok _) | None -> ()

      (* [Lru.trim] drops the least-recently-used bindings without reporting them, so the
         eviction count is the drop in size across the trim. *)
      let trim t =
        let before = Lru.size t.cache in
        Lru.trim t.cache;
        for _ = 1 to before - Lru.size t.cache do
          t.opts.on_evict ()
        done

      let create opts = { opts; cache = Lru.create opts.capacity; next_generation = 0 }

      let lookup t k =
        Lru.find k t.cache
        |> CCOption.flat_map (fun (future, _) -> peek future)
        |> Abb.Future.return

      let store t k v =
        let generation = fresh_generation t in
        Lru.remove k t.cache;
        Lru.add k (Fut_comb.return_ok v, generation) t.cache;
        trim t;
        Fut_comb.return_ok ()

      (* Only a settled value has a recency to refresh. A pending entry stays in place, so a later
         failure cannot lose its generation ledger. *)
      let touch t k =
        Lru.find k t.cache
        |> CCOption.iter (fun (future, _) ->
            match Abb.Future.state future with
            | `Det (Ok _) ->
                Lru.promote k t.cache;
                trim t
            | `Det (Error _) | `Undet | `Aborted | `Exn _ -> ());
        Abb.Future.return ()

      let fetch t k args =
        match Lru.find k t.cache with
        | Some (ret, _) ->
            t.opts.on_hit ();
            Lru.promote k t.cache;
            trim t;
            ret
        | None ->
            let open Abb.Future.Infix_monad in
            t.opts.on_miss ();
            let generation = fresh_generation t in
            let ret =
              Fut_comb.guard (fun () ->
                  M.fetch args
                  >>= function
                  | Ok _ as r -> Abb.Future.return r
                  | Error _ as err ->
                      with_fetch_generation t k generation (fun () -> Lru.remove k t.cache);
                      Abb.Future.return err)
            in
            Lru.add k (ret, generation) t.cache;
            trim t;
            remove_settled_error t k generation ret;
            Abb.Future.fork ret >>= fun _ -> ret
    end
  end

  module Expiring = struct
    type opts = {
      on_hit : unit -> unit;
      on_miss : unit -> unit;
      on_evict : unit -> unit;
      duration : Duration.t;
      capacity : int;
    }

    module Make (M : S) = struct
      module Expiration_index = CCMap.Make (struct
        type t = float [@@deriving ord]
      end)

      type nonrec opts = opts

      type t = {
        opts : opts;
        cache : (M.k, (M.v, M.err) result Abb.Future.t * float * int) Hashtbl.t;
        mutable expiration_index : (M.k * int * int) list Expiration_index.t;
        mutable load : int;
        mutable next_generation : int;
      }

      type k = M.k
      type args = M.args
      type v = M.v
      type err = M.err

      let fresh_generation t =
        let generation = t.next_generation in
        t.next_generation <- generation + 1;
        generation

      let settled_weight future =
        match Abb.Future.state future with
        | `Det (Ok v) -> Some (CCInt.max 1 (M.weight v))
        | `Det (Error _) | `Undet | `Aborted | `Exn _ -> None

      let subtract_current_load t k =
        CCHashtbl.get t.cache k
        |> CCOption.flat_map (fun (future, _, _) -> settled_weight future)
        |> CCOption.iter (fun weight -> t.load <- t.load - weight)

      let add_index t k expiration generation weight =
        t.expiration_index <-
          Expiration_index.add_to_list expiration (k, weight, generation) t.expiration_index;
        t.load <- t.load + weight

      let replace_settled t k future expiration generation weight =
        subtract_current_load t k;
        Hashtbl.replace t.cache k (future, expiration, generation);
        add_index t k expiration generation weight

      (* A source that returns at once finishes before [fetch] installs the entry. The newest
         generation identifies that construction window. *)
      let with_fetch_generation t k generation f =
        match CCHashtbl.get t.cache k with
        | Some (_, _, current_generation) when current_generation = generation -> f ()
        | (Some (_, _, _) | None) when generation = t.next_generation - 1 -> f ()
        | Some (_, _, _) | None -> ()

      (* An Error removal is allowed only for the installed generation, so a failed fetch can never
         delete a value a newer [store] installed. *)
      let remove_fetch_generation t k generation =
        match CCHashtbl.get t.cache k with
        | Some (_, _, current_generation) when current_generation = generation ->
            Hashtbl.remove t.cache k
        | Some (_, _, _) | None -> ()

      let evict_entries expiration weights t =
        t.expiration_index <- Expiration_index.remove expiration t.expiration_index;
        CCList.iter
          (fun (k, weight, generation) ->
            match CCHashtbl.get t.cache k with
            | Some (_, _, current_generation) when current_generation = generation ->
                Hashtbl.remove t.cache k;
                t.load <- t.load - weight;
                t.opts.on_evict ()
            | Some (_, _, _) | None -> ())
          weights

      let rec maybe_evict now t =
        if t.load > t.opts.capacity then
          match Expiration_index.min_binding_opt t.expiration_index with
          | Some (expiration, weights) ->
              evict_entries expiration weights t;
              maybe_evict now t
          | None -> ()
        else
          match Expiration_index.min_binding_opt t.expiration_index with
          | Some (expiration, weights) when expiration < now ->
              evict_entries expiration weights t;
              maybe_evict now t
          | Some _ | None -> ()

      let create opts =
        if opts.capacity < 0 then
          invalid_arg
            (Printf.sprintf "Abb_cache.Expiring.create: ~capacity:%d is negative" opts.capacity);
        {
          opts;
          cache = Hashtbl.create 10;
          expiration_index = Expiration_index.empty;
          load = 0;
          next_generation = 0;
        }

      (* A settled entry is live only before its expiration. The entry stays in the cache when
         it expires: lookup never evicts, reindexes, or calls the source or the hooks. *)
      let lookup t k =
        let open Abb.Future.Infix_monad in
        Abb.Sys.monotonic ()
        >>= fun now ->
        CCHashtbl.get t.cache k
        |> CCOption.flat_map (fun (future, expiration, _) ->
            if now < expiration then peek future else None)
        |> Abb.Future.return

      let store t k v =
        let open Abb.Future.Infix_monad in
        Abb.Sys.monotonic ()
        >>= fun now ->
        let generation = fresh_generation t in
        let weight = CCInt.max 1 (M.weight v) in
        replace_settled
          t
          k
          (Fut_comb.return_ok v)
          (now +. Duration.to_f t.opts.duration)
          generation
          weight;
        maybe_evict now t;
        Fut_comb.return_ok ()

      let touch t k =
        let open Abb.Future.Infix_monad in
        Abb.Sys.monotonic ()
        >>= fun now ->
        CCHashtbl.get t.cache k
        |> CCOption.iter (fun (future, _, _) ->
            match Abb.Future.state future with
            | `Det (Ok v) ->
                let generation = fresh_generation t in
                let weight = CCInt.max 1 (M.weight v) in
                replace_settled t k future (now +. Duration.to_f t.opts.duration) generation weight
            | `Det (Error _) | `Undet | `Aborted | `Exn _ ->
                (* Only a settled value has a weight to reindex. *)
                ());
        maybe_evict now t;
        Abb.Future.return ()

      let fetch t k args =
        let open Abb.Future.Infix_monad in
        Abb.Sys.monotonic ()
        >>= fun now ->
        maybe_evict now t;
        match CCHashtbl.get t.cache k with
        | Some (v, expiration, _) when now < expiration ->
            t.opts.on_hit ();
            v
        | Some (_, _, _) | None ->
            t.opts.on_miss ();
            let generation = fresh_generation t in
            let expiration = now +. Duration.to_f t.opts.duration in
            let ret =
              Fut_comb.guard (fun () ->
                  M.fetch args
                  >>= function
                  | Ok v as r ->
                      let weight = CCInt.max 1 (M.weight v) in
                      with_fetch_generation t k generation (fun () ->
                          add_index t k expiration generation weight);
                      Abb.Future.return r
                  | Error _ as err ->
                      remove_fetch_generation t k generation;
                      Abb.Future.return err)
            in
            subtract_current_load t k;
            Hashtbl.replace t.cache k (ret, expiration, generation);
            (match peek ret with
            | Some (Error _) -> Hashtbl.remove t.cache k
            | Some (Ok _) | None -> ());
            Abb.Future.fork ret >>= fun _ -> ret
    end
  end

  module Filesystem = struct
    type cache_err =
      [ Abb_io_file.with_file_err
      | Abb_intf.Errors.write
      | Abb_intf.Errors.read
      | Abb_intf.Errors.rename
      ]
    [@@deriving show]

    type 'v opts = {
      on_hit : unit -> unit;
      on_miss : unit -> unit;
      on_evict : unit -> unit;
      path : string;
      to_string : 'v -> string;
      of_string : string -> 'v option;
    }

    module Make (M : S with type k = string) = struct
      type nonrec opts = M.v opts
      type k = M.k
      type args = M.args
      type v = M.v

      type err =
        [ `Fetch_err of M.err
        | `Cache_err of cache_err
        ]

      type t = {
        opts : opts;
        cache : (M.k, (M.v, err) result Abb.Future.t * int) Hashtbl.t;
        mutable next_generation : int;
      }

      let create opts =
        if not (Sys.file_exists opts.path) then Sys.mkdir opts.path 0o700;
        { opts; cache = Hashtbl.create 10; next_generation = 0 }

      let id_of_k = CCFun.(Digest.string %> Digest.to_hex)

      let fresh_generation t =
        let generation = t.next_generation in
        t.next_generation <- generation + 1;
        generation

      (* A source that returns at once finishes before [fetch] installs the entry. The newest
         generation identifies that construction window, and only that generation or a superseded
         fetch of the newest generation may mutate the cache. [t.cache] is the generation ledger,
         never a value cache; disk reads stay on the lookup path. *)
      let with_fetch_generation t k generation f =
        match CCHashtbl.get t.cache k with
        | Some (_, current_generation) when current_generation = generation -> f ()
        | (Some (_, _) | None) when generation = t.next_generation - 1 -> f ()
        | Some (_, _) | None -> ()

      let with_fetch_future t k generation f =
        match CCHashtbl.get t.cache k with
        | Some (_, current_generation) when current_generation = generation -> f ()
        | (Some (_, _) | None) when generation = t.next_generation - 1 -> f ()
        | Some (_, _) | None -> Fut_comb.return_ok ()

      let remove_fetch_generation t k generation =
        with_fetch_generation t k generation (fun () -> Hashtbl.remove t.cache k)

      (* Write [contents] to a temporary file beside [filename] and rename it into place. The
         temporary file carries the generation, so two writes of one key never share it. A
         guarded write finishes a fetch, so it runs only while [generation] still owns [k] in
         the ledger: a fetch that a newer [store] superseded must not replace the newer value.
         [store] writes unguarded, so it never reports [Ok ()] for a write it skipped. *)
      let write_entry ?(guard = true) t k filename contents generation :
          (unit, err) result Abb.Future.t =
        let open Abb.Future.Infix_monad in
        let tmp = Printf.sprintf "%s.%d.tmp" filename generation in
        let proceed f = if guard then with_fetch_future t k generation f else f () in
        let run =
          proceed (fun () ->
              let open Fut_comb.Infix_result_monad in
              Abb_io_file.write_file ~fname:tmp contents
              >>= fun () ->
              proceed (fun () -> Fut_comb.Result.ignore @@ Abb.File.rename ~src:tmp ~dst:filename))
        in
        run
        >>= function
        | Ok () ->
            remove_fetch_generation t k generation;
            Fut_comb.return_ok ()
        | Error (#Abb_io_file.with_file_err as err) ->
            remove_fetch_generation t k generation;
            Fut_comb.return_err (`Cache_err err)
        | Error (#Abb_intf.Errors.write as err) ->
            remove_fetch_generation t k generation;
            Fut_comb.return_err (`Cache_err err)
        | Error (#Abb_intf.Errors.rename as err) ->
            remove_fetch_generation t k generation;
            Fut_comb.return_err (`Cache_err err)

      let fetch' t k filename args =
        let open Abb.Future.Infix_monad in
        let generation = fresh_generation t in
        let run =
          Fut_comb.guard (fun () ->
              M.fetch args
              >>= function
              | Ok v as r -> (
                  write_entry t k filename (t.opts.to_string v) generation
                  >>= function
                  | Ok () -> Abb.Future.return r
                  | Error err -> Fut_comb.return_err err)
              | Error err ->
                  remove_fetch_generation t k generation;
                  Fut_comb.return_err (`Fetch_err err))
        in
        Hashtbl.replace t.cache k (run, generation);
        (match peek run with
        | Some (Error _) -> remove_fetch_generation t k generation
        | Some (Ok _) | None -> ());
        Abb.Future.fork run >>= fun _ -> run

      let lookup t k =
        let open Abb.Future.Infix_monad in
        let filename = Filename.concat t.opts.path @@ id_of_k k in
        if Sys.file_exists filename then
          Abb_io_file.read_file filename
          >>= function
          | Ok contents ->
              t.opts.of_string contents |> CCOption.map (fun v -> Ok v) |> Abb.Future.return
          | Error err -> Abb.Future.return (Some (Error (`Cache_err err)))
        else Fut_comb.none

      let store t k v =
        let open Abb.Future.Infix_monad in
        let filename = Filename.concat t.opts.path @@ id_of_k k in
        let generation = fresh_generation t in
        write_entry ~guard:false t k filename (t.opts.to_string v) generation
        >>= function
        | Ok () ->
            Hashtbl.replace t.cache k (Fut_comb.return_ok v, generation);
            Fut_comb.return_ok ()
        | Error err -> Fut_comb.return_err err

      let touch _ _ = Abb.Future.return ()

      let fetch t k args =
        let open Abb.Future.Infix_monad in
        let filename = Filename.concat t.opts.path @@ id_of_k k in
        if Sys.file_exists filename then
          Abb_io_file.read_file filename
          >>= function
          | Ok contents -> (
              match t.opts.of_string contents with
              | Some v ->
                  t.opts.on_hit ();
                  Fut_comb.return_ok v
              | None ->
                  t.opts.on_miss ();
                  fetch' t k filename args)
          | Error err -> Fut_comb.return_err (`Cache_err err)
        else (
          t.opts.on_miss ();
          fetch' t k filename args)
    end
  end
end

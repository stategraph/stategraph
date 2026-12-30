module Abb = Abb_scheduler_select
module Oth_abb = Oth_abb.Make (Abb)
module Abb_cache = Abb_cache.Make (Abb)
module Fut_comb = Abb_fc.Make (Abb.Future)

module Source = struct
  type k = string
  type args = int ref * string
  type v = string
  type err = [ `Error ]

  let fetch (r, v) =
    incr r;
    Fut_comb.return_ok v

  let equal_k = CCString.equal
  let weight = CCString.length
end

module Failing_source = struct
  type k = string
  type args = int ref
  type v = string
  type err = [ `Error ]

  let fetch r =
    incr r;
    Fut_comb.return_err `Error

  let equal_k = CCString.equal
  let weight = CCString.length
end

module Deferred_source = struct
  type k = string
  type args = int ref * (string, [ `Error ]) result Abb.Future.Promise.t
  type v = string
  type err = [ `Error ]

  let fetch (count, promise) =
    incr count;
    Abb.Future.Promise.future promise

  let equal_k = CCString.equal
  let weight = CCString.length
end

let settled_promise result =
  let promise = Abb.Future.Promise.create () in
  let open Abb.Future.Infix_monad in
  Abb.Future.Promise.set promise result >>| fun () -> promise

(* Drive a pending future by forking it until [check] holds, so an async [fetch] has installed
   its cache entry before the test continues. *)
let rec drive_fetch pending check remaining =
  let open Abb.Future.Infix_monad in
  if check () then Abb.Future.return ()
  else
    match remaining with
    | 0 -> Oth_abb.Assert.false_ "Fetch did not start"
    | _ -> Abb.Future.fork pending >>= fun _ -> drive_fetch pending check (remaining - 1)

let rec remove_path path =
  if Sys.file_exists path then
    if Sys.is_directory path then (
      Sys.readdir path |> Array.iter (fun name -> remove_path (Filename.concat path name));
      Sys.rmdir path)
    else Sys.remove path

let with_temp_dir name f =
  let path = Filename.temp_dir name "" in
  Fut_comb.with_finally
    (fun () -> f path)
    ~finally:(fun () ->
      remove_path path;
      Abb.Future.return ())

let test_expiring_cache =
  Oth_abb.test ~name:"Expiring cache" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Source) in
      let count = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            duration = Duration.of_sec 1;
            capacity = CCString.length (v1 ^ v2);
          }
      in
      C.fetch cache k1 (count, v1)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k2 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v2);
      Oth.Assert.Eq.int ~expected:2 ~actual:!count;
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:2 ~actual:!count;
      Abb.Future.return ())

let test_expiring_cache_expiration_eviction =
  Oth_abb.test ~name:"Expiring cache expiration eviction" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Source) in
      let count = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            duration = Duration.of_sec 1;
            capacity = CCString.length (v1 ^ v2);
          }
      in
      C.fetch cache k1 (count, v1)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k2 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v2);
      Oth.Assert.Eq.int ~expected:2 ~actual:!count;
      Abb.Sys.sleep 1.2
      >>= fun () ->
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v2);
      Oth.Assert.Eq.int ~expected:3 ~actual:!count;
      Abb.Future.return ())

let test_expiring_cache_capacity_eviction =
  Oth_abb.test ~name:"Expiring cache capacity eviction" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Source) in
      let count = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            duration = Duration.of_sec 1;
            capacity = CCString.length v1;
          }
      in
      C.fetch cache k1 (count, v1)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k2 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v2);
      Oth.Assert.Eq.int ~expected:2 ~actual:!count;
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v2);
      Oth.Assert.Eq.int ~expected:3 ~actual:!count;
      Abb.Future.return ())

let test_lru_cache =
  Oth_abb.test ~name:"LRU cache" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Source) in
      let count = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            capacity = CCString.length (v1 ^ v2);
          }
      in
      C.fetch cache k1 (count, v1)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k2 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v2);
      Oth.Assert.Eq.int ~expected:2 ~actual:!count;
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:2 ~actual:!count;
      Abb.Future.return ())

let test_lru_cache_eviction =
  Oth_abb.test ~name:"LRU cache eviction" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Source) in
      let count = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let k3 = "key3" in
      let v1 = "value1" in
      let v2 = "value2" in
      let v3 = "value3" in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            capacity = CCString.length (v1 ^ v2) + 3;
          }
      in
      C.fetch cache k1 (count, v1)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k2 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v2);
      Oth.Assert.Eq.int ~expected:2 ~actual:!count;
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:2 ~actual:!count;
      C.fetch cache k3 (count, v3)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v3);
      Oth.Assert.Eq.int ~expected:3 ~actual:!count;
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:3 ~actual:!count;
      C.fetch cache k2 (count, v1)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:4 ~actual:!count;
      Abb.Future.return ())

let test_lru_cache_capacity_eviction =
  Oth_abb.test ~name:"LRU cache capacity eviction" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Source) in
      let count = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            capacity = CCString.length v1;
          }
      in
      C.fetch cache k1 (count, v1)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v1);
      Oth.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k2 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v2);
      Oth.Assert.Eq.int ~expected:2 ~actual:!count;
      C.fetch cache k1 (count, v2)
      >>= fun ret ->
      Oth.Assert.true_ (ret = Ok v2);
      Oth.Assert.Eq.int ~expected:3 ~actual:!count;
      Abb.Future.return ())

let test_expiring_cache_store_stale_expiration_bucket =
  Oth_abb.test
    ~name:"Expiring cache store keeps a replacement during stale bucket eviction"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Source) in
      let count = ref 0 in
      let evictions = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = (fun () -> incr evictions);
            duration = Duration.of_sec 1;
            capacity = CCString.length v2;
          }
      in
      C.fetch cache k1 (count, v1)
      >>= fun ret ->
      Oth_abb.Assert.Eq.string ~expected:v1 ~actual:(Oth_abb.Assert.ok ret);
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Abb.Sys.sleep 1.2
      >>= fun () ->
      C.store cache k1 v2
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      C.fetch cache k1 (count, v1)
      >>= fun ret ->
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!evictions;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Oth_abb.Assert.Eq.string ~expected:v2 ~actual:(Oth_abb.Assert.ok ret);
      C.lookup cache k1
      >>= fun ret ->
      Oth_abb.Assert.Eq.string ~expected:v2 ~actual:(ret |> Oth_abb.Assert.some |> Oth_abb.Assert.ok);
      Abb.Sys.sleep 0.05
      >>= fun () ->
      C.fetch cache k2 (count, v2)
      >>= fun ret ->
      Oth_abb.Assert.Eq.string ~expected:v2 ~actual:(Oth_abb.Assert.ok ret);
      C.fetch cache k2 (count, v2)
      >>= fun ret ->
      Oth_abb.Assert.Eq.string ~expected:v2 ~actual:(Oth_abb.Assert.ok ret);
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!evictions;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!count;
      C.lookup cache k1
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.lookup cache k2
      >>= fun ret ->
      Oth_abb.Assert.Eq.string ~expected:v2 ~actual:(ret |> Oth_abb.Assert.some |> Oth_abb.Assert.ok);
      Abb.Future.return ())

let assert_ok_string expected ret =
  Oth_abb.Assert.Eq.string ~expected ~actual:(Oth_abb.Assert.ok ret)

let assert_lookup_string expected ret =
  Oth_abb.Assert.Eq.string ~expected ~actual:(ret |> Oth_abb.Assert.some |> Oth_abb.Assert.ok)

let test_memo_cache_operations =
  Oth_abb.test ~name:"Memo cache lookup store and touch" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Memo.Make (Source) in
      let count = ref 0 in
      let k = "key" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache = C.create { Abb_cache.Memo.on_hit = CCFun.const (); on_miss = CCFun.const () } in
      C.lookup cache k
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!count;
      C.fetch cache k (count, v1)
      >>= fun ret ->
      assert_ok_string v1 ret;
      C.lookup cache k
      >>= fun ret ->
      assert_lookup_string v1 ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      C.store cache k v2
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      C.touch cache k
      >>= fun () ->
      C.lookup cache k
      >>= fun ret ->
      assert_lookup_string v2 ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Abb.Future.return ())

let test_memo_cache_lookup_pending =
  Oth_abb.test ~name:"Memo cache lookup returns None for a pending future" (fun () ->
      let open Abb.Future.Infix_monad in
      let promise = Abb.Future.Promise.create () in
      let count = ref 0 in
      let module C = Abb_cache.Memo.Make (struct
        type k = string
        type args = unit
        type v = string
        type err = [ `Error ]

        let fetch () =
          incr count;
          Abb.Future.Promise.future promise

        let equal_k = CCString.equal
        let weight = CCString.length
      end) in
      let k = "key" in
      let v1 = "value1" in
      let cache = C.create { Abb_cache.Memo.on_hit = CCFun.const (); on_miss = CCFun.const () } in
      let pending = C.fetch cache k () in
      C.lookup cache k
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Abb.Future.fork (Abb.Future.Promise.set promise (Ok v1))
      >>= fun _ ->
      pending
      >>= fun ret ->
      assert_ok_string v1 ret;
      C.lookup cache k
      >>= fun ret ->
      assert_lookup_string v1 ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Abb.Future.return ())

let test_lru_cache_operations =
  Oth_abb.test ~name:"LRU cache lookup store touch and capacity" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Source) in
      let count = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            capacity = CCString.length v1;
          }
      in
      C.lookup cache k1
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.fetch cache k1 (count, v1)
      >>= fun ret ->
      assert_ok_string v1 ret;
      C.lookup cache k1
      >>= fun ret ->
      assert_lookup_string v1 ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      C.store cache k1 v2
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      C.touch cache k1
      >>= fun () ->
      C.lookup cache k1
      >>= fun ret ->
      assert_lookup_string v2 ret;
      C.store cache k2 v2
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      C.lookup cache k1
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.lookup cache k2
      >>= fun ret ->
      assert_lookup_string v2 ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Abb.Future.return ())

let test_lru_cache_lookup_does_not_promote =
  Oth_abb.test ~name:"LRU cache lookup does not promote an entry" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Source) in
      let count = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let k3 = "key3" in
      let v1 = "value1" in
      let v2 = "value2" in
      let v3 = "value3" in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            capacity = CCString.length (v1 ^ v2);
          }
      in
      C.fetch cache k1 (count, v1)
      >>= fun ret ->
      assert_ok_string v1 ret;
      C.fetch cache k2 (count, v2)
      >>= fun ret ->
      assert_ok_string v2 ret;
      C.lookup cache k1
      >>= fun ret ->
      assert_lookup_string v1 ret;
      C.store cache k3 v3
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      C.lookup cache k1
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.lookup cache k2
      >>= fun ret ->
      assert_lookup_string v2 ret;
      C.lookup cache k3
      >>= fun ret ->
      assert_lookup_string v3 ret;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!count;
      Abb.Future.return ())

let test_lru_cache_touch_promotes_entry =
  Oth_abb.test ~name:"LRU cache touch promotes the entry" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Source) in
      let count = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let k3 = "key3" in
      let v1 = "value1" in
      let v2 = "value2" in
      let v3 = "value3" in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            capacity = CCString.length (v1 ^ v2);
          }
      in
      C.fetch cache k1 (count, v1)
      >>= fun ret ->
      assert_ok_string v1 ret;
      C.fetch cache k2 (count, v2)
      >>= fun ret ->
      assert_ok_string v2 ret;
      C.touch cache k1
      >>= fun () ->
      C.store cache k3 v3
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      C.lookup cache k1
      >>= fun ret ->
      assert_lookup_string v1 ret;
      C.lookup cache k2
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.lookup cache k3
      >>= fun ret ->
      assert_lookup_string v3 ret;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!count;
      Abb.Future.return ())

let test_lru_cache_touch_absent_key =
  Oth_abb.test ~name:"LRU cache touch ignores an absent key" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Source) in
      let count = ref 0 in
      let hits = ref 0 in
      let misses = ref 0 in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = (fun () -> incr hits);
            on_miss = (fun () -> incr misses);
            on_evict = CCFun.const ();
            capacity = 100;
          }
      in
      C.touch cache "key"
      >>= fun () ->
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!hits;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!misses;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!count;
      C.lookup cache "key"
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      Abb.Future.return ())

let test_lru_cache_touch_pending_entry =
  Oth_abb.test ~name:"LRU cache touch does not promote a pending entry" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Deferred_source) in
      let count = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let k3 = "key3" in
      let v2 = "value2" in
      let v3 = "value3" in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            capacity = CCString.length (v2 ^ v3);
          }
      in
      let pending = Abb.Future.Promise.create () in
      let _pending_fetch = C.fetch cache k1 (count, pending) in
      settled_promise (Ok v2)
      >>= fun promise ->
      C.fetch cache k2 (count, promise)
      >>= fun ret ->
      assert_ok_string v2 ret;
      C.touch cache k1
      >>= fun () ->
      C.store cache k3 v3
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      C.lookup cache k1
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.lookup cache k2
      >>= fun ret ->
      assert_lookup_string v2 ret;
      C.lookup cache k3
      >>= fun ret ->
      assert_lookup_string v3 ret;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!count;
      Abb.Future.return ())

let test_lru_cache_touch_settled_error =
  Oth_abb.test ~name:"LRU cache touch leaves a settled error unchanged" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Failing_source) in
      let count = ref 0 in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            capacity = 100;
          }
      in
      C.fetch cache "key" count
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      C.touch cache "key"
      >>= fun () ->
      C.lookup cache "key"
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.fetch cache "key" count
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!count;
      Abb.Future.return ())

let test_expiring_cache_operations =
  Oth_abb.test ~name:"Expiring cache lookup store and touch" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Source) in
      let count = ref 0 in
      let k = "key" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            duration = Duration.of_sec 1;
            capacity = CCString.length (v1 ^ v2);
          }
      in
      C.lookup cache k
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.touch cache k
      >>= fun () ->
      C.lookup cache k
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!count;
      C.fetch cache k (count, v1)
      >>= fun ret ->
      assert_ok_string v1 ret;
      C.lookup cache k
      >>= fun ret ->
      assert_lookup_string v1 ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      C.store cache k v2
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      C.lookup cache k
      >>= fun ret ->
      assert_lookup_string v2 ret;
      C.touch cache k
      >>= fun () ->
      C.lookup cache k
      >>= fun ret ->
      assert_lookup_string v2 ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Abb.Future.return ())

let test_expiring_cache_lookup_expired =
  Oth_abb.test
    ~name:"Expiring cache lookup returns None for an expired value without eviction"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Source) in
      let count = ref 0 in
      let hits = ref 0 in
      let misses = ref 0 in
      let evictions = ref 0 in
      let k = "key" in
      let v1 = "value1" in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = (fun () -> incr hits);
            on_miss = (fun () -> incr misses);
            on_evict = (fun () -> incr evictions);
            duration = Duration.of_sec 1;
            capacity = CCString.length v1;
          }
      in
      C.fetch cache k (count, v1)
      >>= fun ret ->
      assert_ok_string v1 ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!misses;
      C.lookup cache k
      >>= fun ret ->
      assert_lookup_string v1 ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Abb.Sys.sleep 1.2
      >>= fun () ->
      C.lookup cache k
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!evictions;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!hits;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!misses;
      (* The entry stays in the cache: a touch renews it, and a later lookup sees it live again
         without a source call. *)
      C.touch cache k
      >>= fun () ->
      C.lookup cache k
      >>= fun ret ->
      assert_lookup_string v1 ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!evictions;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!hits;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!misses;
      Abb.Future.return ())

let test_expiring_cache_lookup_at_expiration =
  Oth_abb.test ~name:"Expiring cache lookup returns None at the exact expiration time" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Source) in
      let count = ref 0 in
      let evictions = ref 0 in
      let k1 = "key1" in
      let k2 = "key2" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = (fun () -> incr evictions);
            (* A zero duration sets the expiration equal to the install time, so a lookup without
               an intervening clock step observes the exact expiration boundary. *)
            duration = Duration.of_f 0.0;
            capacity = CCString.length v1 + CCString.length v2 - 1;
          }
      in
      C.store cache k1 v1
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      C.lookup cache k1
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!count;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!evictions;
      (* A short sleep keeps the two stores in distinct expiration buckets, so the capacity
         pressure from storing [k2] evicts exactly the expired [k1] bucket. That eviction proves
         the entry stayed in the cache with its load and index state intact. *)
      Abb.Sys.sleep 0.05
      >>= fun () ->
      C.store cache k2 v2
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!evictions;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!count;
      Abb.Future.return ())

let test_expiring_cache_touch_extends_expiration =
  Oth_abb.test ~name:"Expiring cache touch extends the expiration" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Source) in
      let count = ref 0 in
      let evictions = ref 0 in
      let k = "key" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = (fun () -> incr evictions);
            duration = Duration.of_sec 1;
            capacity = CCString.length v1;
          }
      in
      C.fetch cache k (count, v1)
      >>= fun ret ->
      assert_ok_string v1 ret;
      Abb.Sys.sleep 1.2
      >>= fun () ->
      C.touch cache k
      >>= fun () ->
      C.fetch cache k (count, v2)
      >>= fun ret ->
      assert_ok_string v1 ret;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!evictions;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      C.lookup cache k
      >>= fun ret ->
      assert_lookup_string v1 ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Abb.Future.return ())

let test_expiring_cache_store_replaces_pending_fetch =
  Oth_abb.test ~name:"Expiring cache store replaces a pending fetch" (fun () ->
      let open Abb.Future.Infix_monad in
      let promise = Abb.Future.Promise.create () in
      let count = ref 0 in
      let evictions = ref 0 in
      let started = ref false in
      let module C = Abb_cache.Expiring.Make (struct
        type k = string
        type args = unit
        type v = string
        type err = [ `Error ]

        let fetch () =
          incr count;
          started := true;
          Abb.Future.Promise.future promise

        let equal_k = CCString.equal
        let weight = CCString.length
      end) in
      let k = "key" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = (fun () -> incr evictions);
            duration = Duration.of_sec 1;
            capacity = CCString.length v2;
          }
      in
      let pending = C.fetch cache k () in
      let rec drive_fetch remaining =
        match !started with
        | true -> Abb.Future.return ()
        | false -> (
            match remaining with
            | 0 -> Oth_abb.Assert.false_ "Fetch did not start"
            | _ -> Abb.Future.fork pending >>= fun _ -> drive_fetch (remaining - 1))
      in
      drive_fetch 10
      >>= fun () ->
      C.lookup cache k
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      C.store cache k v2
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      Abb.Future.fork (Abb.Future.Promise.set promise (Ok v1))
      >>= fun _ ->
      pending
      >>= fun ret ->
      assert_ok_string v1 ret;
      C.lookup cache k
      >>= fun ret ->
      assert_lookup_string v2 ret;
      C.fetch cache k ()
      >>= fun ret ->
      assert_ok_string v2 ret;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!evictions;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Abb.Future.return ())

let test_filesystem_cache_operations =
  Oth_abb.test ~name:"Filesystem cache lookup store touch and restart" (fun () ->
      with_temp_dir "abb_cache_operations" (fun path ->
          let open Abb.Future.Infix_monad in
          let module C = Abb_cache.Filesystem.Make (Source) in
          let count = ref 0 in
          let k1 = "key1" in
          let k2 = "key2" in
          let v1 = "value1" in
          let v2 = "value2" in
          let opts =
            {
              Abb_cache.Filesystem.on_hit = CCFun.const ();
              on_miss = CCFun.const ();
              on_evict = CCFun.const ();
              path;
              to_string = (fun v -> v);
              of_string =
                (function
                | "invalid" -> None
                | v -> Some v);
            }
          in
          let cache = C.create opts in
          let filename2 = Filename.concat path (Digest.to_hex (Digest.string k2)) in
          C.lookup cache k1
          >>= fun ret ->
          Oth_abb.Assert.none ret;
          Oth_abb.Assert.Eq.int ~expected:0 ~actual:!count;
          C.fetch cache k1 (count, v1)
          >>= fun ret ->
          assert_ok_string v1 ret;
          C.lookup cache k1
          >>= fun ret ->
          assert_lookup_string v1 ret;
          Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
          let restarted = C.create opts in
          C.lookup restarted k1
          >>= fun ret ->
          assert_lookup_string v1 ret;
          C.store cache k1 v2
          >>= fun ret ->
          Oth_abb.Assert.ok ret;
          C.touch cache k1
          >>= fun () ->
          C.lookup cache k1
          >>= fun ret ->
          assert_lookup_string v2 ret;
          let restarted_after_store = C.create opts in
          C.lookup restarted_after_store k1
          >>= fun ret ->
          assert_lookup_string v2 ret;
          CCIO.with_out filename2 (fun oc -> output_string oc "invalid");
          Oth_abb.Assert.true_ (Sys.file_exists filename2);
          C.lookup cache k2
          >>= fun ret ->
          Oth_abb.Assert.none ret;
          Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
          Abb.Future.return ()))

let test_passthrough_cache_operations =
  Oth_abb.test ~name:"Passthrough cache operations do not store values" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Passthrough.Make (Source) in
      let count = ref 0 in
      let k = "key" in
      let v1 = "value1" in
      let v2 = "value2" in
      let cache = C.create () in
      C.lookup cache k
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.fetch cache k (count, v1)
      >>= fun ret ->
      assert_ok_string v1 ret;
      C.lookup cache k
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.store cache k v2
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      C.touch cache k
      >>= fun () ->
      C.lookup cache k
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      C.fetch cache k (count, v2)
      >>= fun ret ->
      assert_ok_string v2 ret;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!count;
      Abb.Future.return ())

let test_memo_cache_immediate_error_is_not_cached =
  Oth_abb.test ~name:"Memo cache does not cache an immediate Error" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Memo.Make (Failing_source) in
      let count = ref 0 in
      let cache = C.create { Abb_cache.Memo.on_hit = CCFun.const (); on_miss = CCFun.const () } in
      C.fetch cache "key" count
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      C.lookup cache "key"
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.fetch cache "key" count
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!count;
      Abb.Future.return ())

let test_lru_cache_immediate_error_is_not_cached =
  Oth_abb.test ~name:"LRU cache does not cache an immediate Error" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Failing_source) in
      let count = ref 0 in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            capacity = 100;
          }
      in
      C.fetch cache "key" count
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      C.lookup cache "key"
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.fetch cache "key" count
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!count;
      Abb.Future.return ())

let test_expiring_cache_immediate_error_is_not_cached =
  Oth_abb.test ~name:"Expiring cache does not cache an immediate Error" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Failing_source) in
      let count = ref 0 in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            duration = Duration.of_sec 1;
            capacity = 100;
          }
      in
      C.fetch cache "key" count
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      C.lookup cache "key"
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.fetch cache "key" count
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!count;
      Abb.Future.return ())

let test_filesystem_cache_source_error_is_returned =
  Oth_abb.test ~name:"Filesystem cache returns a source Error and does not cache it" (fun () ->
      with_temp_dir "abb_cache_source_error" (fun path ->
          let open Abb.Future.Infix_monad in
          let module C = Abb_cache.Filesystem.Make (Failing_source) in
          let count = ref 0 in
          let cache =
            C.create
              {
                Abb_cache.Filesystem.on_hit = CCFun.const ();
                on_miss = CCFun.const ();
                on_evict = CCFun.const ();
                path;
                to_string = (fun v -> v);
                of_string = (fun v -> Some v);
              }
          in
          C.fetch cache "key" count
          >>= fun ret ->
          Oth_abb.Assert.error ret |> ignore;
          C.lookup cache "key"
          >>= fun ret ->
          Oth_abb.Assert.none ret;
          C.fetch cache "key" count
          >>= fun ret ->
          Oth_abb.Assert.error ret |> ignore;
          Oth_abb.Assert.Eq.int ~expected:2 ~actual:!count;
          Abb.Future.return ()))

let test_memo_cache_store_survives_pending_error =
  Oth_abb.test ~name:"Memo cache store survives a pending fetch settling Error" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Memo.Make (Deferred_source) in
      let count = ref 0 in
      let cache = C.create { Abb_cache.Memo.on_hit = CCFun.const (); on_miss = CCFun.const () } in
      let promise = Abb.Future.Promise.create () in
      let pending = C.fetch cache "key" (count, promise) in
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      C.store cache "key" "value2"
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      Abb.Future.fork (Abb.Future.Promise.set promise (Error `Error))
      >>= fun _ ->
      pending
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      C.lookup cache "key"
      >>= fun ret ->
      assert_lookup_string "value2" ret;
      Abb.Future.return ())

let test_lru_cache_store_survives_pending_error =
  Oth_abb.test ~name:"LRU cache store survives a pending fetch settling Error" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Deferred_source) in
      let count = ref 0 in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = CCFun.const ();
            capacity = 100;
          }
      in
      let promise = Abb.Future.Promise.create () in
      let pending = C.fetch cache "key" (count, promise) in
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      C.store cache "key" "value2"
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      Abb.Future.fork (Abb.Future.Promise.set promise (Error `Error))
      >>= fun _ ->
      pending
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      C.lookup cache "key"
      >>= fun ret ->
      assert_lookup_string "value2" ret;
      Abb.Future.return ())

let test_expiring_cache_store_survives_pending_error =
  Oth_abb.test ~name:"Expiring cache store survives a pending fetch settling Error" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Deferred_source) in
      let count = ref 0 in
      let evictions = ref 0 in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = (fun () -> incr evictions);
            duration = Duration.of_sec 1;
            capacity = 100;
          }
      in
      let promise = Abb.Future.Promise.create () in
      let pending = C.fetch cache "key" (count, promise) in
      drive_fetch pending (fun () -> !count > 0) 10
      >>= fun () ->
      C.store cache "key" "value2"
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      Abb.Future.fork (Abb.Future.Promise.set promise (Error `Error))
      >>= fun _ ->
      pending
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      C.lookup cache "key"
      >>= fun ret ->
      assert_lookup_string "value2" ret;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!evictions;
      Abb.Future.return ())

let test_expiring_cache_store_enforces_capacity =
  Oth_abb.test ~name:"Expiring cache store enforces capacity" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Source) in
      let count = ref 0 in
      let evictions = ref 0 in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = (fun () -> incr evictions);
            duration = Duration.of_sec 1;
            capacity = 1;
          }
      in
      C.store cache "key" "value1"
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!evictions;
      C.lookup cache "key"
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!count;
      Abb.Future.return ())

let test_expiring_cache_touch_evicts_expired_entries =
  Oth_abb.test ~name:"Expiring cache touch evicts expired entries" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Source) in
      let count = ref 0 in
      let evictions = ref 0 in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = (fun () -> incr evictions);
            duration = Duration.of_sec 1;
            capacity = 100;
          }
      in
      C.fetch cache "key1" (count, "value1")
      >>= fun ret ->
      assert_ok_string "value1" ret;
      C.fetch cache "key2" (count, "value2")
      >>= fun ret ->
      assert_ok_string "value2" ret;
      Abb.Sys.sleep 1.2
      >>= fun () ->
      C.touch cache "key1"
      >>= fun () ->
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!evictions;
      C.lookup cache "key1"
      >>= fun ret ->
      assert_lookup_string "value1" ret;
      C.lookup cache "key2"
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      Abb.Future.return ())

let test_expiring_cache_expired_entry_immediate_error_accounting =
  Oth_abb.test ~name:"Expiring cache expired entry immediate error accounting" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Expiring.Make (Deferred_source) in
      let count = ref 0 in
      let evictions = ref 0 in
      let cache =
        C.create
          {
            Abb_cache.Expiring.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = (fun () -> incr evictions);
            duration = Duration.of_sec 1;
            capacity = CCString.length "value1";
          }
      in
      settled_promise (Ok "value1")
      >>= fun promise ->
      let pending1 = C.fetch cache "key1" (count, promise) in
      drive_fetch pending1 (fun () -> !count > 0) 10
      >>= fun () ->
      pending1
      >>= fun ret ->
      assert_ok_string "value1" ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
      Abb.Sys.sleep 1.2
      >>= fun () ->
      settled_promise (Error `Error)
      >>= fun promise ->
      let pending2 = C.fetch cache "key1" (count, promise) in
      drive_fetch pending2 (fun () -> !count > 1) 10
      >>= fun () ->
      pending2
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      C.lookup cache "key1"
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!evictions;
      settled_promise (Error `Error)
      >>= fun promise ->
      let pending3 = C.fetch cache "key1" (count, promise) in
      drive_fetch pending3 (fun () -> !count > 2) 10
      >>= fun () ->
      pending3
      >>= fun ret ->
      Oth_abb.Assert.error ret |> ignore;
      Oth_abb.Assert.Eq.int ~expected:3 ~actual:!count;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!evictions;
      C.store cache "key2" "value2"
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!evictions;
      (* A short sleep keeps the two stores in distinct expiration buckets, so the capacity
         eviction below removes exactly one entry. *)
      Abb.Sys.sleep 0.05
      >>= fun () ->
      C.store cache "key3" "value3"
      >>= fun ret ->
      Oth_abb.Assert.ok ret;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!evictions;
      C.lookup cache "key2"
      >>= fun ret ->
      Oth_abb.Assert.none ret;
      C.lookup cache "key3"
      >>= fun ret ->
      assert_lookup_string "value3" ret;
      Abb.Future.return ())

let test_filesystem_cache_store_survives_pending_fetch =
  Oth_abb.test ~name:"Filesystem cache store survives a pending fetch" (fun () ->
      with_temp_dir "abb_cache_store_pending" (fun path ->
          let open Abb.Future.Infix_monad in
          let module C = Abb_cache.Filesystem.Make (Deferred_source) in
          let count = ref 0 in
          let cache =
            C.create
              {
                Abb_cache.Filesystem.on_hit = CCFun.const ();
                on_miss = CCFun.const ();
                on_evict = CCFun.const ();
                path;
                to_string = (fun v -> v);
                of_string = (fun v -> Some v);
              }
          in
          let promise = Abb.Future.Promise.create () in
          let pending = C.fetch cache "key" (count, promise) in
          drive_fetch pending (fun () -> !count > 0) 10
          >>= fun () ->
          C.store cache "key" "value2"
          >>= fun ret ->
          Oth_abb.Assert.ok ret;
          Abb.Future.fork (Abb.Future.Promise.set promise (Ok "value1"))
          >>= fun _ ->
          pending
          >>= fun ret ->
          assert_ok_string "value1" ret;
          C.lookup cache "key"
          >>= fun ret ->
          assert_lookup_string "value2" ret;
          C.fetch cache "key" (count, promise)
          >>= fun ret ->
          assert_ok_string "value2" ret;
          Oth_abb.Assert.Eq.int ~expected:1 ~actual:!count;
          Abb.Future.return ()))

let test_filesystem_cache_rename_error_is_reported =
  Oth_abb.test ~name:"Filesystem cache reports a rename error from store" (fun () ->
      with_temp_dir "abb_cache_rename_error" (fun path ->
          let open Abb.Future.Infix_monad in
          let module C = Abb_cache.Filesystem.Make (Source) in
          let count = ref 0 in
          let cache =
            C.create
              {
                Abb_cache.Filesystem.on_hit = CCFun.const ();
                on_miss = CCFun.const ();
                on_evict = CCFun.const ();
                path;
                to_string = (fun v -> v);
                of_string = (fun v -> Some v);
              }
          in
          let filename = Filename.concat path (Digest.to_hex (Digest.string "key")) in
          Sys.mkdir filename 0o700;
          C.store cache "key" "value1"
          >>= fun ret ->
          (match Oth_abb.Assert.error ret with
          | `Cache_err _ -> ()
          | `Fetch_err _ -> Oth_abb.Assert.true_ false);
          Oth_abb.Assert.Eq.int ~expected:0 ~actual:!count;
          Abb.Future.return ()))

let test_lru_cache_eviction_reports_on_evict =
  Oth_abb.test ~name:"LRU cache reports each binding a trim drops through on_evict" (fun () ->
      let open Abb.Future.Infix_monad in
      let module C = Abb_cache.Lru.Make (Source) in
      let evictions = ref 0 in
      let cache =
        C.create
          {
            Abb_cache.Lru.on_hit = CCFun.const ();
            on_miss = CCFun.const ();
            on_evict = (fun () -> incr evictions);
            capacity = CCString.length "value1";
          }
      in
      C.store cache "key1" "value1"
      >>= fun ret ->
      ignore (Oth.Assert.ok ret);
      Oth.Assert.Eq.int ~expected:0 ~actual:!evictions;
      C.store cache "key2" "value2"
      >>= fun ret ->
      ignore (Oth.Assert.ok ret);
      (* The second entry weighs the whole capacity, so the trim drops the first one. *)
      Oth.Assert.Eq.int ~expected:1 ~actual:!evictions;
      C.store cache "key2" "value2"
      >>= fun ret ->
      ignore (Oth.Assert.ok ret);
      (* Replacing a binding removes it first, so the trim drops nothing. *)
      Oth.Assert.Eq.int ~expected:1 ~actual:!evictions;
      Abb.Future.return ())

let test_expiring_cache_negative_capacity_raises =
  Oth_abb.test ~name:"Expiring cache raises Invalid_argument for a negative capacity" (fun () ->
      let module C = Abb_cache.Expiring.Make (Source) in
      (match
         C.create
           {
             Abb_cache.Expiring.on_hit = CCFun.const ();
             on_miss = CCFun.const ();
             on_evict = CCFun.const ();
             duration = Duration.of_sec 1;
             capacity = -1;
           }
       with
      | exception Invalid_argument _ -> ()
      | _ -> Oth.Assert.false_ "expected Invalid_argument for a negative capacity");
      Abb.Future.return ())

let test_filesystem_cache_store_writes_while_another_op_bumps_the_generation =
  Oth_abb.test
    ~name:"Filesystem cache store lands its write while another operation bumps the generation"
    (fun () ->
      with_temp_dir "abb_cache_store_concurrent" (fun path ->
          let open Abb.Future.Infix_monad in
          let module C = Abb_cache.Filesystem.Make (Source) in
          let cache =
            C.create
              {
                Abb_cache.Filesystem.on_hit = CCFun.const ();
                on_miss = CCFun.const ();
                on_evict = CCFun.const ();
                path;
                to_string = (fun v -> v);
                of_string = (fun v -> Some v);
              }
          in
          let store = C.store cache "key" "value1" in
          (* The second store mints a newer generation before the first write of "key"
             settles. *)
          C.store cache "other" "value2"
          >>= fun ret ->
          ignore (Oth.Assert.ok ret);
          store
          >>= fun ret ->
          ignore (Oth.Assert.ok ret);
          C.lookup cache "key"
          >>= fun ret ->
          assert_lookup_string "value1" ret;
          Abb.Future.return ()))

let test =
  Oth_abb.(
    parallel
      [
        test_expiring_cache;
        test_expiring_cache_expiration_eviction;
        test_expiring_cache_capacity_eviction;
        test_lru_cache;
        test_lru_cache_eviction;
        test_lru_cache_capacity_eviction;
        test_expiring_cache_store_stale_expiration_bucket;
        test_memo_cache_operations;
        test_memo_cache_lookup_pending;
        test_lru_cache_operations;
        test_lru_cache_lookup_does_not_promote;
        test_lru_cache_touch_promotes_entry;
        test_lru_cache_touch_absent_key;
        test_lru_cache_touch_pending_entry;
        test_lru_cache_touch_settled_error;
        test_expiring_cache_operations;
        test_expiring_cache_lookup_expired;
        test_expiring_cache_lookup_at_expiration;
        test_expiring_cache_touch_extends_expiration;
        test_expiring_cache_store_replaces_pending_fetch;
        test_filesystem_cache_operations;
        test_passthrough_cache_operations;
        test_memo_cache_immediate_error_is_not_cached;
        test_lru_cache_immediate_error_is_not_cached;
        test_expiring_cache_immediate_error_is_not_cached;
        test_filesystem_cache_source_error_is_returned;
        test_memo_cache_store_survives_pending_error;
        test_lru_cache_store_survives_pending_error;
        test_expiring_cache_store_survives_pending_error;
        test_expiring_cache_store_enforces_capacity;
        test_expiring_cache_touch_evicts_expired_entries;
        test_expiring_cache_expired_entry_immediate_error_accounting;
        test_filesystem_cache_store_survives_pending_fetch;
        test_filesystem_cache_rename_error_is_reported;
        test_lru_cache_eviction_reports_on_evict;
        test_expiring_cache_negative_capacity_raises;
        test_filesystem_cache_store_writes_while_another_op_bumps_the_generation;
      ])

let () =
  Random.self_init ();
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Fut_comb.return_ok ())
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () -> test)

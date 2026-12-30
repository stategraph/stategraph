module Abb = Abb_scheduler_luv
module Fc = Abb_fc.Make (Abb.Future)
module Oth_abb = Oth_abb.Make (Abb)

let meth_to_string = function
  | `Get -> "GET"
  | `Post -> "POST"
  | `Delete -> "DELETE"
  | `Patch -> "PATCH"
  | `Put -> "PUT"

(* The transport the tests drive: its value answers the queued responses in order and records
   every dispatch. A hung answer never settles, and an aborted answer is aborted at once. *)
module Stub = struct
  type response = {
    status : int;
    headers : (string * string) list;
    body : string;
    request_uri : Uri.t option;
  }

  type answer =
    | Served of response
    | Failed of string
    | Hung
    | Aborted_now

  type dispatch = {
    headers : (string * string) list;
    meth : [ `Get | `Post | `Delete | `Patch | `Put ];
    body : string option;
  }

  type t = {
    mutable answers : answer list;
    mutable dispatches : dispatch list;
  }

  (* The stubs [create] made, newest first, so a test can reach the stub a transport built
     through [Inner_io.create]. *)
  let created = ref []

  let create () =
    let t = { answers = []; dispatches = [] } in
    created := t :: !created;
    t

  let served ?(headers = []) ?(body = "") ?request_uri status =
    Served { status; headers; body; request_uri }

  let failed message = Failed message
  let push t answer = t.answers <- t.answers @ [ answer ]
  let dispatches t = CCList.rev t.dispatches

  let take t =
    match t.answers with
    | answer :: rest ->
        t.answers <- rest;
        answer
    | [] -> failwith "Stub: no answer is queued"
end

module Inner_io : Openapic.IO with type t = Stub.t and type err = string = struct
  type t = Stub.t
  type 'a fut = 'a Abb.Future.t
  type err = string

  let pp_err = Format.pp_print_string
  let ( >>= ) = Abb.Future.Infix_monad.( >>= )
  let return = Abb.Future.return
  let create = Stub.create

  let call ?body ~headers ~meth io uri =
    io.Stub.dispatches <- Stub.{ headers; meth; body } :: io.Stub.dispatches;
    let open Abb.Future.Infix_monad in
    match Stub.take io with
    | Stub.Failed message -> return (Error (`Io_err message))
    | Stub.Served answer ->
        return
          (Ok
             (Openapi.Response.make
                ~headers:answer.Stub.headers
                ~request_uri:(CCOption.get_or ~default:uri answer.Stub.request_uri)
                ~status:answer.Stub.status
                answer.Stub.body))
    | Stub.Hung -> Abb.Future.Promise.future (Abb.Future.Promise.create ())
    | Stub.Aborted_now ->
        let promise = Abb.Future.Promise.create () in
        let future = Abb.Future.Promise.future promise in
        Abb.Future.abort future >>= fun () -> future
end

module Key = struct
  type identity = int
  type t = int * string * Uri.t

  let make ~identity ~meth uri = (identity, meth_to_string meth, uri)
  let equal (i1, m1, u1) (i2, m2, u2) = CCInt.equal i1 i2 && CCString.equal m1 m2 && Uri.equal u1 u2
end

module Io404 = Openapic_abb_io_404.Make (Inner_io) (Key)

let uri1 = Uri.of_string "https://api.example.test/repos/1/contents/a"
let uri2 = Uri.of_string "https://api.example.test/repos/1/contents/b"
let uri3 = Uri.of_string "https://api.example.test/repos/1/contents/c"
let uri_query_a = Uri.of_string "https://api.example.test/repos/1/contents/a?ref=alpha"
let uri_query_b = Uri.of_string "https://api.example.test/repos/1/contents/a?ref=beta"

let cache
    ?(capacity = 1024)
    ?(duration = Duration.of_sec 1)
    ?cacheable
    ?on_hit
    ?on_miss
    ?on_evict
    () =
  Io404.create_cache ~capacity ~duration ?cacheable ?on_hit ?on_miss ?on_evict ()

let io_over ~cache ~identity () =
  let inner = Stub.create () in
  (inner, Io404.make_io ~io:inner ~cache ~identity)

let status ret = ret |> Oth_abb.Assert.ok |> Openapi.Response.status
let body_value ret = ret |> Oth_abb.Assert.ok |> Openapi.Response.value
let response_headers ret = ret |> Oth_abb.Assert.ok |> Openapi.Response.headers
let header name headers = CCList.Assoc.get ~eq:CCString.equal_caseless name headers

let io_err ret =
  ret
  |> Oth_abb.Assert.error
  |> function
  | `Io_err msg -> msg

let test_replay_404 =
  Oth_abb.test
    ~name:"a second get of a stored 404 replays the stored answer without a dispatch"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      let stored_request_uri = Uri.of_string "https://stored.example.test/stored" in
      Stub.push
        inner
        (Stub.served
           ~headers:[ ("x-ratelimit-remaining", "4999"); ("link", "<next>; rel=\"next\"") ]
           ~body:"not-found-body"
           ~request_uri:stored_request_uri
           404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun first ->
      Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status first);
      Oth_abb.Assert.Eq.string ~expected:"not-found-body" ~actual:(body_value first);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun second ->
      Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status second);
      Oth_abb.Assert.Eq.string ~expected:"not-found-body" ~actual:(body_value second);
      let headers = response_headers second in
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "4999")
        ~actual:(header "x-ratelimit-remaining" headers);
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "<next>; rel=\"next\"")
        ~actual:(header "link" headers);
      (* [Openapi.Response] exposes no accessor for the request URI, so the printed response is
         the observation that the replay carries the current request URI and not the stored one. *)
      let shown = Openapi.Response.show Format.pp_print_string (Oth_abb.Assert.ok second) in
      Oth_abb.Assert.String.contains ~haystack:shown ~needle:(Uri.to_string uri1);
      Oth_abb.Assert.String.doesnt_contain
        ~haystack:shown
        ~needle:(Uri.to_string stored_request_uri);
      Oth_abb.Assert.List.length ~expected:1 (Stub.dispatches inner);
      Abb.Future.return ())

let test_hit_does_not_refresh_ttl =
  Oth_abb.test
    ~name:"a hit does not refresh the ttl and an expired 404 dispatches the inner io again"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~body:"body-1" 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      (* A hit inside the ttl does not extend it. *)
      Abb.Sys.sleep 0.3
      >>= fun () ->
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun hit ->
      Oth_abb.Assert.Eq.string ~expected:"body-1" ~actual:(body_value hit);
      Oth_abb.Assert.List.length ~expected:1 (Stub.dispatches inner);
      (* Past the ttl the layer dispatches the inner io again and stores the fresh answer. *)
      Abb.Sys.sleep 0.9
      >>= fun () ->
      Stub.push inner (Stub.served ~body:"body-2" 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun expired ->
      Oth_abb.Assert.Eq.string ~expected:"body-2" ~actual:(body_value expired);
      Oth_abb.Assert.List.length ~expected:2 (Stub.dispatches inner);
      (* The fresh 404 lives for the fixed ttl measured from its own store, so a call that a
         refreshed entry would still answer replays the fresh body. *)
      Abb.Sys.sleep 0.2
      >>= fun () ->
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun refreshed ->
      Oth_abb.Assert.Eq.string ~expected:"body-2" ~actual:(body_value refreshed);
      Oth_abb.Assert.List.length ~expected:2 (Stub.dispatches inner);
      Abb.Future.return ())

let test_non_404_not_stored =
  Oth_abb.test ~name:"a non-404 answer is returned unchanged and is not stored" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~body:"found-body" ~headers:[ ("etag", "e1") ] 200);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun found ->
      Oth_abb.Assert.Eq.int ~expected:200 ~actual:(status found);
      Oth_abb.Assert.Eq.string ~expected:"found-body" ~actual:(body_value found);
      Stub.push inner (Stub.served ~body:"server-error" 500);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun server_error ->
      Oth_abb.Assert.Eq.int ~expected:500 ~actual:(status server_error);
      Oth_abb.Assert.Eq.string ~expected:"server-error" ~actual:(body_value server_error);
      Oth_abb.Assert.List.length ~expected:2 (Stub.dispatches inner);
      (* Neither answer was stored, so the next get dispatches and its 404 is stored. *)
      Stub.push inner (Stub.served ~body:"not-found" 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun replay ->
      Oth_abb.Assert.Eq.string ~expected:"not-found" ~actual:(body_value replay);
      Oth_abb.Assert.List.length ~expected:3 (Stub.dispatches inner);
      Abb.Future.return ())

let test_non_get_passthrough =
  Oth_abb.test
    ~name:
      "a non-get method goes to the inner io with its headers and body unchanged and is not stored"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~body:"posted" 200);
      Io404.call ~body:"{\"a\":1}" ~headers:[ ("accept", "application/json") ] ~meth:`Post io uri1
      >>= fun posted ->
      Oth_abb.Assert.Eq.string ~expected:"posted" ~actual:(body_value posted);
      let dispatch = CCList.nth (Stub.dispatches inner) 0 in
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "application/json")
        ~actual:(header "accept" dispatch.Stub.headers);
      Oth_abb.Assert.Eq.string_option ~expected:(Some "{\"a\":1}") ~actual:dispatch.Stub.body;
      Oth_abb.Assert.Eq.string ~expected:"POST" ~actual:(meth_to_string dispatch.Stub.meth);
      (* The post answer is not stored, so the next get dispatches. *)
      Stub.push inner (Stub.served ~body:"not-found" 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Oth_abb.Assert.List.length ~expected:2 (Stub.dispatches inner);
      Abb.Future.return ())

let test_inner_error_not_stored =
  Oth_abb.test ~name:"an inner error is returned unchanged and is not stored" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.failed "boom");
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun failed ->
      Oth_abb.Assert.Eq.string ~expected:"boom" ~actual:(io_err failed);
      (* The error was not stored, so the next get dispatches and its 404 is stored. *)
      Stub.push inner (Stub.served ~body:"not-found" 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun replay ->
      Oth_abb.Assert.Eq.string ~expected:"not-found" ~actual:(body_value replay);
      Oth_abb.Assert.List.length ~expected:2 (Stub.dispatches inner);
      Abb.Future.return ())

let test_caller_if_none_match_still_hits =
  Oth_abb.test ~name:"a caller if-none-match does not bypass the stored 404" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~body:"not-found" 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push inner (Stub.served ~body:"fresh" 200);
      Io404.call ~headers:[ ("if-none-match", "\"caller\"") ] ~meth:`Get io uri1
      >>= fun hit ->
      Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status hit);
      Oth_abb.Assert.Eq.string ~expected:"not-found" ~actual:(body_value hit);
      Oth_abb.Assert.List.length ~expected:1 (Stub.dispatches inner);
      Abb.Future.return ())

let test_pending_inner_is_not_stored =
  Oth_abb.test
    ~name:"an inner call that never settles stores nothing and the next get dispatches"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner Stub.Hung;
      let pending = Io404.call ~headers:[] ~meth:`Get io uri1 in
      Abb.Future.fork pending
      >>= fun _ ->
      Abb.Sys.sleep 0.05
      >>= fun () ->
      Oth_abb.Assert.List.length ~expected:1 (Stub.dispatches inner);
      (* The hung call stored nothing, so the next get dispatches and its 404 is stored. *)
      Stub.push inner (Stub.served ~body:"not-found" 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun replay ->
      Oth_abb.Assert.Eq.string ~expected:"not-found" ~actual:(body_value replay);
      Oth_abb.Assert.List.length ~expected:2 (Stub.dispatches inner);
      Abb.Future.return ())

let test_aborted_inner_is_not_stored =
  Oth_abb.test ~name:"an aborted inner call stores nothing and the next get dispatches" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner Stub.Aborted_now;
      let aborted = Io404.call ~headers:[] ~meth:`Get io uri1 in
      Abb.Future.fork aborted
      >>= fun _ ->
      Abb.Sys.sleep 0.05
      >>= fun () ->
      Oth_abb.Assert.List.length ~expected:1 (Stub.dispatches inner);
      Stub.push inner (Stub.served ~body:"not-found" 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun replay ->
      Oth_abb.Assert.Eq.string ~expected:"not-found" ~actual:(body_value replay);
      Oth_abb.Assert.List.length ~expected:2 (Stub.dispatches inner);
      Abb.Future.return ())

let test_capacity_weighting =
  Oth_abb.test
    ~name:"an entry weighs the kilobytes of its body and eviction respects the capacity"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ~capacity:2 ()) ~identity:1 () in
      Stub.push inner (Stub.served ~body:(String.make 1024 'a') 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Abb.Sys.sleep 0.05
      >>= fun () ->
      Stub.push inner (Stub.served ~body:(String.make 1024 'b') 404);
      Io404.call ~headers:[] ~meth:`Get io uri2
      >>= fun _ ->
      Abb.Sys.sleep 0.05
      >>= fun () ->
      (* A 2 kilobyte body weighs the whole capacity, so it evicts both 1 kilobyte entries. *)
      Stub.push inner (Stub.served ~body:(String.make 2048 'c') 404);
      Io404.call ~headers:[] ~meth:`Get io uri3
      >>= fun _ ->
      Oth_abb.Assert.List.length ~expected:3 (Stub.dispatches inner);
      Stub.push inner (Stub.served ~body:(String.make 100 'd') 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Oth_abb.Assert.List.length ~expected:4 (Stub.dispatches inner);
      (* The uri1 store evicted the 2 kilobyte entry, so uri3 dispatches again. *)
      Stub.push inner (Stub.served ~body:(String.make 2048 'c') 404);
      Io404.call ~headers:[] ~meth:`Get io uri3
      >>= fun _ ->
      Oth_abb.Assert.List.length ~expected:5 (Stub.dispatches inner);
      Abb.Future.return ())

let test_min_weight_is_one_kilobyte =
  Oth_abb.test ~name:"a body below a kilobyte still weighs one" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ~capacity:2 ()) ~identity:1 () in
      let small = String.make 100 'x' in
      Stub.push inner (Stub.served ~body:small 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Abb.Sys.sleep 0.05
      >>= fun () ->
      Stub.push inner (Stub.served ~body:small 404);
      Io404.call ~headers:[] ~meth:`Get io uri2
      >>= fun _ ->
      Abb.Sys.sleep 0.05
      >>= fun () ->
      (* Three entries of weight one exceed a capacity of two, so the oldest is evicted. *)
      Stub.push inner (Stub.served ~body:small 404);
      Io404.call ~headers:[] ~meth:`Get io uri3
      >>= fun _ ->
      Stub.push inner (Stub.served ~body:small 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Oth_abb.Assert.List.length ~expected:4 (Stub.dispatches inner);
      Abb.Future.return ())

let test_uncached_create =
  Oth_abb.test ~name:"a transport from create dispatches every get and stores nothing" (fun () ->
      let open Abb.Future.Infix_monad in
      let io = Io404.create () in
      (* [create] built its own stub through [Inner_io.create], and that is the one the calls
         dispatch to. *)
      let inner = CCList.hd !Stub.created in
      Stub.push inner (Stub.served ~body:"first" 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun first ->
      Oth_abb.Assert.Eq.string ~expected:"first" ~actual:(body_value first);
      Stub.push inner (Stub.served ~body:"second" 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun second ->
      Oth_abb.Assert.Eq.string ~expected:"second" ~actual:(body_value second);
      Oth_abb.Assert.List.length ~expected:2 (Stub.dispatches inner);
      Abb.Future.return ())

let test_query_string_is_part_of_the_key =
  Oth_abb.test ~name:"a query string is part of the key, so two queries are two entries" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~body:"body-a" 404);
      Io404.call ~headers:[] ~meth:`Get io uri_query_a
      >>= fun _ ->
      Stub.push inner (Stub.served ~body:"body-b" 404);
      Io404.call ~headers:[] ~meth:`Get io uri_query_b
      >>= fun b ->
      Oth_abb.Assert.Eq.string ~expected:"body-b" ~actual:(body_value b);
      Io404.call ~headers:[] ~meth:`Get io uri_query_a
      >>= fun a ->
      Oth_abb.Assert.Eq.string ~expected:"body-a" ~actual:(body_value a);
      Oth_abb.Assert.List.length ~expected:2 (Stub.dispatches inner);
      Abb.Future.return ())

let test_cacheable_predicate_gates_storing =
  Oth_abb.test ~name:"a 404 for a uri the predicate rejects is returned and not stored" (fun () ->
      let open Abb.Future.Infix_monad in
      let cacheable uri = CCString.equal (Uri.path uri) (Uri.path uri1) in
      let inner, io = io_over ~cache:(cache ~cacheable ()) ~identity:1 () in
      Stub.push inner (Stub.served ~body:"not-found" 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun replay ->
      Oth_abb.Assert.Eq.string ~expected:"not-found" ~actual:(body_value replay);
      Oth_abb.Assert.List.length ~expected:1 (Stub.dispatches inner);
      Stub.push inner (Stub.served ~body:"other-not-found" 404);
      Io404.call ~headers:[] ~meth:`Get io uri2
      >>= fun _ ->
      Stub.push inner (Stub.served ~body:"other-not-found-2" 404);
      Io404.call ~headers:[] ~meth:`Get io uri2
      >>= fun second ->
      Oth_abb.Assert.Eq.string ~expected:"other-not-found-2" ~actual:(body_value second);
      Oth_abb.Assert.List.length ~expected:3 (Stub.dispatches inner);
      Abb.Future.return ())

let test_hooks_report_replay_and_dispatch =
  Oth_abb.test
    ~name:"on_hit reports a replay, on_miss a dispatch and on_evict a dropped entry"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let hits = ref 0 in
      let misses = ref 0 in
      let evictions = ref 0 in
      let cache =
        cache
          ~capacity:1
          ~on_hit:(fun () -> incr hits)
          ~on_miss:(fun () -> incr misses)
          ~on_evict:(fun () -> incr evictions)
          ()
      in
      let inner, io = io_over ~cache ~identity:1 () in
      Stub.push inner (Stub.served ~body:(String.make 1024 'a') 404);
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!hits;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!misses;
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!evictions;
      Io404.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!hits;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!misses;
      (* A short sleep keeps the two stores in distinct expiration buckets, so the capacity
         eviction below drops exactly one entry. *)
      Abb.Sys.sleep 0.05
      >>= fun () ->
      Stub.push inner (Stub.served ~body:(String.make 1024 'b') 404);
      Io404.call ~headers:[] ~meth:`Get io uri2
      >>= fun _ ->
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!hits;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!misses;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!evictions;
      Abb.Future.return ())

let test_negative_capacity_raises =
  Oth_abb.test ~name:"a negative capacity raises Invalid_argument" (fun () ->
      (match Io404.create_cache ~capacity:(-1) ~duration:(Duration.of_sec 1) () with
      | _ -> Oth_abb.Assert.false_ "expected Invalid_argument for a negative capacity"
      | exception Invalid_argument _ -> ());
      Abb.Future.return ())

let () =
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Fc.return_ok ())
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () ->
      Oth_abb.serial
        [
          test_replay_404;
          test_hit_does_not_refresh_ttl;
          test_non_404_not_stored;
          test_non_get_passthrough;
          test_inner_error_not_stored;
          test_caller_if_none_match_still_hits;
          test_pending_inner_is_not_stored;
          test_aborted_inner_is_not_stored;
          test_capacity_weighting;
          test_min_weight_is_one_kilobyte;
          test_uncached_create;
          test_query_string_is_part_of_the_key;
          test_cacheable_predicate_gates_storing;
          test_hooks_report_replay_and_dispatch;
          test_negative_capacity_raises;
        ])

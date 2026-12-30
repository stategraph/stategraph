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
   every dispatch. *)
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

  type dispatch = {
    headers : (string * string) list;
    meth : [ `Get | `Post | `Delete | `Patch | `Put ];
    body : string option;
  }

  type t = {
    mutable answers : answer list;
    mutable dispatches : dispatch list;
  }

  let create () = { answers = []; dispatches = [] }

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
end

module Key = struct
  type identity = int
  type t = int * string * Uri.t

  let make ~identity ~meth uri = (identity, meth_to_string meth, uri)
  let equal (i1, m1, u1) (i2, m2, u2) = CCInt.equal i1 i2 && CCString.equal m1 m2 && Uri.equal u1 u2
end

module Etag = Openapic_abb_io_etag.Make (Inner_io) (Key)

let uri1 = Uri.of_string "https://api.example.test/repos/1/contents/a"
let uri2 = Uri.of_string "https://api.example.test/repos/1/contents/b"
let uri3 = Uri.of_string "https://api.example.test/repos/1/contents/c"
let uri_query_a = Uri.of_string "https://api.example.test/repos/1/contents/a?ref=alpha"
let uri_query_b = Uri.of_string "https://api.example.test/repos/1/contents/a?ref=beta"

let cache ?(capacity = 1024) ?on_hit ?on_miss ?on_evict () =
  Etag.create_cache ~capacity ?on_hit ?on_miss ?on_evict ()

let io_over ~cache ~identity () =
  let inner = Stub.create () in
  (inner, Etag.make_io ~io:inner ~cache ~identity)

let status ret = ret |> Oth_abb.Assert.ok |> Openapi.Response.status
let body_value ret = ret |> Oth_abb.Assert.ok |> Openapi.Response.value
let response_headers ret = ret |> Oth_abb.Assert.ok |> Openapi.Response.headers
let header name headers = CCList.Assoc.get ~eq:CCString.equal_caseless name headers

(* The value of the header [name] in the request the [n]th dispatch carried. *)
let sent_header inner n name =
  CCList.nth (Stub.dispatches inner) n |> fun dispatch -> header name dispatch.Stub.headers

let if_none_match inner n = sent_header inner n "if-none-match"

let test_store_and_revalidate =
  Oth_abb.test
    ~name:"a 200 with an etag is stored and the next get revalidates with that etag"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:"body-1" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun first ->
      Oth_abb.Assert.Eq.int ~expected:200 ~actual:(status first);
      Oth_abb.Assert.Eq.string ~expected:"body-1" ~actual:(body_value first);
      Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner 0);
      Stub.push inner (Stub.served 304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun second ->
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e1") ~actual:(if_none_match inner 1);
      Oth_abb.Assert.Eq.int ~expected:200 ~actual:(status second);
      Oth_abb.Assert.Eq.string ~expected:"body-1" ~actual:(body_value second);
      Oth_abb.Assert.List.length ~expected:2 (Stub.dispatches inner);
      Abb.Future.return ())

let test_not_modified_overlay =
  Oth_abb.test
    ~name:"a 304 answers the stored body with its headers laid over the stored ones"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      let stored_request_uri = Uri.of_string "https://stored.example.test/stored" in
      Stub.push
        inner
        (Stub.served
           ~headers:
             [ ("etag", "e1"); ("link", "<next>; rel=\"next\""); ("x-ratelimit-remaining", "1") ]
           ~body:"stored-body"
           ~request_uri:stored_request_uri
           200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push
        inner
        (Stub.served
           ~headers:[ ("x-ratelimit-remaining", "4999"); ("x-ratelimit-reset", "1000") ]
           304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun second ->
      let headers = response_headers second in
      Oth_abb.Assert.Eq.int ~expected:200 ~actual:(status second);
      Oth_abb.Assert.Eq.string ~expected:"stored-body" ~actual:(body_value second);
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "<next>; rel=\"next\"")
        ~actual:(header "link" headers);
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "4999")
        ~actual:(header "x-ratelimit-remaining" headers);
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "1000")
        ~actual:(header "x-ratelimit-reset" headers);
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e1") ~actual:(header "etag" headers);
      (* [Openapi.Response] exposes no accessor for the request URI, so the printed response is
         the observation that it carries the current request URI and not the stored one. *)
      let shown = Openapi.Response.show Format.pp_print_string (Oth_abb.Assert.ok second) in
      Oth_abb.Assert.String.contains ~haystack:shown ~needle:(Uri.to_string uri1);
      Oth_abb.Assert.String.doesnt_contain
        ~haystack:shown
        ~needle:(Uri.to_string stored_request_uri);
      Abb.Future.return ())

let test_200_replaces_entry =
  Oth_abb.test ~name:"a 200 revalidation replaces the stored entry and its etag" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:"body-1" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push inner (Stub.served ~headers:[ ("etag", "e2") ] ~body:"body-2" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun second ->
      Oth_abb.Assert.Eq.string ~expected:"body-2" ~actual:(body_value second);
      Stub.push inner (Stub.served 304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun third ->
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e2") ~actual:(if_none_match inner 2);
      Oth_abb.Assert.Eq.string ~expected:"body-2" ~actual:(body_value third);
      Abb.Future.return ())

let test_200_without_etag_is_not_revalidated =
  Oth_abb.test
    ~name:"a 200 without an etag is stored without a validator and the next get has none to send"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~body:"body-1" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun first ->
      Oth_abb.Assert.Eq.string ~expected:"body-1" ~actual:(body_value first);
      Stub.push inner (Stub.served ~body:"body-2" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun second ->
      Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner 1);
      Oth_abb.Assert.Eq.string ~expected:"body-2" ~actual:(body_value second);
      Abb.Future.return ())

let test_200_without_etag_replaces_entry =
  Oth_abb.test
    ~name:"a 200 without an etag replaces the entry so the next get revalidates nothing"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:"body-1" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push inner (Stub.served ~body:"body-2" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun second ->
      Oth_abb.Assert.Eq.string ~expected:"body-2" ~actual:(body_value second);
      Stub.push inner (Stub.served 304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun third ->
      Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner 2);
      Oth_abb.Assert.Eq.int ~expected:304 ~actual:(status third);
      Oth_abb.Assert.Eq.string ~expected:"" ~actual:(body_value third);
      Abb.Future.return ())

let test_successive_not_modified_merges =
  Oth_abb.test
    ~name:"a second 304 sends the replacement etag and keeps the earlier merged headers"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push
        inner
        (Stub.served
           ~headers:
             [ ("etag", "e1"); ("link", "<next>; rel=\"next\""); ("x-ratelimit-remaining", "1") ]
           ~body:"stored-body"
           200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push
        inner
        (Stub.served ~headers:[ ("etag", "e2"); ("x-ratelimit-remaining", "4999") ] 304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun first_304 ->
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "e2")
        ~actual:(header "etag" (response_headers first_304));
      Stub.push inner (Stub.served ~headers:[ ("x-ratelimit-reset", "1000") ] 304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun second_304 ->
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e2") ~actual:(if_none_match inner 2);
      let headers = response_headers second_304 in
      Oth_abb.Assert.Eq.int ~expected:200 ~actual:(status second_304);
      Oth_abb.Assert.Eq.string ~expected:"stored-body" ~actual:(body_value second_304);
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "<next>; rel=\"next\"")
        ~actual:(header "link" headers);
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "4999")
        ~actual:(header "x-ratelimit-remaining" headers);
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "1000")
        ~actual:(header "x-ratelimit-reset" headers);
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e2") ~actual:(header "etag" headers);
      Abb.Future.return ())

let test_caller_conditional_bypasses_cache =
  Oth_abb.test
    ~name:"a caller if-none-match bypasses the cache without changing the stored entry"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:"body-1" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push inner (Stub.served 304);
      Etag.call ~headers:[ ("If-None-Match", "\"caller\"") ] ~meth:`Get io uri1
      >>= fun conditional ->
      Oth_abb.Assert.Eq.int ~expected:304 ~actual:(status conditional);
      Oth_abb.Assert.Eq.string ~expected:"" ~actual:(body_value conditional);
      Oth_abb.Assert.Eq.string_option ~expected:(Some "\"caller\"") ~actual:(if_none_match inner 1);
      Stub.push inner (Stub.served ~headers:[ ("etag", "e9") ] ~body:"bypass-body" 200);
      Etag.call ~headers:[ ("if-none-match", "\"caller\"") ] ~meth:`Get io uri1
      >>= fun bypass ->
      Oth_abb.Assert.Eq.string ~expected:"bypass-body" ~actual:(body_value bypass);
      Stub.push inner (Stub.served 304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun third ->
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e1") ~actual:(if_none_match inner 3);
      Oth_abb.Assert.Eq.int ~expected:200 ~actual:(status third);
      Oth_abb.Assert.Eq.string ~expected:"body-1" ~actual:(body_value third);
      Abb.Future.return ())

let test_error_statuses_leave_entry =
  Oth_abb.test ~name:"a 404 or 500 answer leaves the entry unchanged" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:"body-1" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push inner (Stub.served 404);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun not_found ->
      Oth_abb.Assert.Eq.int ~expected:404 ~actual:(status not_found);
      Stub.push inner (Stub.served 500);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun server_error ->
      Oth_abb.Assert.Eq.int ~expected:500 ~actual:(status server_error);
      Stub.push inner (Stub.served 304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun third ->
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e1") ~actual:(if_none_match inner 3);
      Oth_abb.Assert.Eq.string ~expected:"body-1" ~actual:(body_value third);
      Abb.Future.return ())

let test_inner_error_leaves_entry =
  Oth_abb.test ~name:"an inner error is returned unchanged and leaves the entry" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:"body-1" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push inner (Stub.failed "boom");
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun failed ->
      Oth_abb.Assert.Eq.string
        ~expected:"boom"
        ~actual:
          (failed
          |> Oth_abb.Assert.error
          |> function
          | `Io_err msg -> msg);
      Stub.push inner (Stub.served 304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun third ->
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e1") ~actual:(if_none_match inner 2);
      Oth_abb.Assert.Eq.string ~expected:"body-1" ~actual:(body_value third);
      Abb.Future.return ())

let test_miss_error_is_not_stored =
  Oth_abb.test ~name:"an inner error on a miss is not stored" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.failed "boom");
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun failed ->
      ignore (Oth_abb.Assert.error failed);
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:"body-1" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun second ->
      Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner 1);
      Oth_abb.Assert.Eq.string ~expected:"body-1" ~actual:(body_value second);
      Abb.Future.return ())

let test_non_get_passthrough =
  Oth_abb.test
    ~name:"a non-get method goes to the inner io with its headers and body unchanged"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:"body-1" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push inner (Stub.served ~headers:[ ("etag", "e2") ] ~body:"posted" 200);
      Etag.call ~body:"{\"a\":1}" ~headers:[ ("accept", "application/json") ] ~meth:`Post io uri1
      >>= fun posted ->
      Oth_abb.Assert.Eq.string ~expected:"posted" ~actual:(body_value posted);
      Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner 1);
      let dispatch = CCList.nth (Stub.dispatches inner) 1 in
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "application/json")
        ~actual:(header "accept" dispatch.Stub.headers);
      Oth_abb.Assert.Eq.string_option ~expected:(Some "{\"a\":1}") ~actual:dispatch.Stub.body;
      Oth_abb.Assert.Eq.string ~expected:"POST" ~actual:(meth_to_string dispatch.Stub.meth);
      (* The post answer did not store: the entry still carries the etag of the get. *)
      Stub.push inner (Stub.served 304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun third ->
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e1") ~actual:(if_none_match inner 2);
      Oth_abb.Assert.Eq.string ~expected:"body-1" ~actual:(body_value third);
      Abb.Future.return ())

let test_identity_isolation =
  Oth_abb.test ~name:"an entry of one identity is invisible to another identity" (fun () ->
      let open Abb.Future.Infix_monad in
      let shared = cache () in
      let inner_a, io_a = io_over ~cache:shared ~identity:1 () in
      let inner_b, io_b = io_over ~cache:shared ~identity:2 () in
      Stub.push inner_a (Stub.served ~headers:[ ("etag", "e1") ] ~body:"a-body" 200);
      Etag.call ~headers:[] ~meth:`Get io_a uri1
      >>= fun _ ->
      Stub.push inner_b (Stub.served ~headers:[ ("etag", "e2") ] ~body:"b-body" 200);
      Etag.call ~headers:[] ~meth:`Get io_b uri1
      >>= fun b ->
      Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner_b 0);
      Oth_abb.Assert.Eq.string ~expected:"b-body" ~actual:(body_value b);
      Stub.push inner_a (Stub.served 304);
      Etag.call ~headers:[] ~meth:`Get io_a uri1
      >>= fun a ->
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e1") ~actual:(if_none_match inner_a 1);
      Oth_abb.Assert.Eq.string ~expected:"a-body" ~actual:(body_value a);
      Abb.Future.return ())

let test_url_isolation =
  Oth_abb.test ~name:"an entry of one URL is invisible to another URL" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:"body-1" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push inner (Stub.served ~headers:[ ("etag", "e2") ] ~body:"body-2" 200);
      Etag.call ~headers:[] ~meth:`Get io uri2
      >>= fun second ->
      Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner 1);
      Oth_abb.Assert.Eq.string ~expected:"body-2" ~actual:(body_value second);
      Stub.push inner (Stub.served 304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun third ->
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e1") ~actual:(if_none_match inner 2);
      Oth_abb.Assert.Eq.string ~expected:"body-1" ~actual:(body_value third);
      Abb.Future.return ())

let test_touch_refreshes_recency =
  Oth_abb.test ~name:"a 304 touch keeps an entry that the least-recently-used order would evict"
  @@ fun () ->
  let open Abb.Future.Infix_monad in
  let inner, io = io_over ~cache:(cache ~capacity:2 ()) ~identity:1 () in
  let body = String.make 1024 'x' in
  Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body 200);
  Etag.call ~headers:[] ~meth:`Get io uri1
  >>= fun _ ->
  Stub.push inner (Stub.served ~headers:[ ("etag", "e2") ] ~body 200);
  Etag.call ~headers:[] ~meth:`Get io uri2
  >>= fun _ ->
  (* Dispatch 2 answers 304, which refreshes the recency of the uri1 entry. *)
  Stub.push inner (Stub.served 304);
  Etag.call ~headers:[] ~meth:`Get io uri1
  >>= fun _ ->
  Stub.push inner (Stub.served ~headers:[ ("etag", "e3") ] ~body 200);
  Etag.call ~headers:[] ~meth:`Get io uri3
  >>= fun _ ->
  Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner 3);
  Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body 200);
  Etag.call ~headers:[] ~meth:`Get io uri1
  >>= fun _ ->
  Oth_abb.Assert.Eq.string_option ~expected:(Some "e1") ~actual:(if_none_match inner 4);
  Stub.push inner (Stub.served ~headers:[ ("etag", "e2") ] ~body 200);
  Etag.call ~headers:[] ~meth:`Get io uri2
  >>= fun _ ->
  Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner 5);
  Abb.Future.return ()

let test_weight_is_kilobytes =
  Oth_abb.test ~name:"an entry weighs the kilobytes of its body" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ~capacity:2 ()) ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:(String.make 1024 'a') 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push inner (Stub.served ~headers:[ ("etag", "e2") ] ~body:(String.make 1024 'b') 200);
      Etag.call ~headers:[] ~meth:`Get io uri2
      >>= fun _ ->
      (* A 2 kilobyte body weighs the whole capacity, so it evicts both 1 kilobyte entries. *)
      Stub.push inner (Stub.served ~headers:[ ("etag", "e3") ] ~body:(String.make 2048 'c') 200);
      Etag.call ~headers:[] ~meth:`Get io uri3
      >>= fun _ ->
      Stub.push inner (Stub.served ~headers:[ ("etag", "e4") ] ~body:(String.make 100 'd') 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner 3);
      Stub.push inner (Stub.served ~headers:[ ("etag", "e3") ] ~body:(String.make 2048 'c') 200);
      Etag.call ~headers:[] ~meth:`Get io uri3
      >>= fun _ ->
      Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner 4);
      Abb.Future.return ())

let test_query_string_is_part_of_the_key =
  Oth_abb.test ~name:"a query string is part of the key, so two queries are two entries" (fun () ->
      let open Abb.Future.Infix_monad in
      let inner, io = io_over ~cache:(cache ()) ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e-a") ] ~body:"body-a" 200);
      Etag.call ~headers:[] ~meth:`Get io uri_query_a
      >>= fun _ ->
      Stub.push inner (Stub.served ~headers:[ ("etag", "e-b") ] ~body:"body-b" 200);
      Etag.call ~headers:[] ~meth:`Get io uri_query_b
      >>= fun b ->
      Oth_abb.Assert.Eq.string_option ~expected:None ~actual:(if_none_match inner 1);
      Oth_abb.Assert.Eq.string ~expected:"body-b" ~actual:(body_value b);
      Stub.push inner (Stub.served 304);
      Etag.call ~headers:[] ~meth:`Get io uri_query_a
      >>= fun a ->
      Oth_abb.Assert.Eq.string_option ~expected:(Some "e-a") ~actual:(if_none_match inner 2);
      Oth_abb.Assert.Eq.string ~expected:"body-a" ~actual:(body_value a);
      Abb.Future.return ())

let test_hooks_report_hits_and_misses =
  Oth_abb.test ~name:"on_hit reports a 304 answer and on_miss reports every other answer" (fun () ->
      let open Abb.Future.Infix_monad in
      let hits = ref 0 in
      let misses = ref 0 in
      let cache = cache ~on_hit:(fun () -> incr hits) ~on_miss:(fun () -> incr misses) () in
      let inner, io = io_over ~cache ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:"body-1" 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!hits;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!misses;
      Stub.push inner (Stub.served 304);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!hits;
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!misses;
      Stub.push inner (Stub.served 500);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!hits;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!misses;
      Stub.push inner (Stub.failed "boom");
      Etag.call ~headers:[] ~meth:`Get io uri2
      >>= fun _ ->
      Oth_abb.Assert.Eq.int ~expected:1 ~actual:!hits;
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!misses;
      Abb.Future.return ())

let test_eviction_reports_on_evict =
  Oth_abb.test ~name:"on_evict reports each entry the capacity bound drops" (fun () ->
      let open Abb.Future.Infix_monad in
      let evictions = ref 0 in
      let cache = cache ~capacity:2 ~on_evict:(fun () -> incr evictions) () in
      let inner, io = io_over ~cache ~identity:1 () in
      Stub.push inner (Stub.served ~headers:[ ("etag", "e1") ] ~body:(String.make 1024 'a') 200);
      Etag.call ~headers:[] ~meth:`Get io uri1
      >>= fun _ ->
      Stub.push inner (Stub.served ~headers:[ ("etag", "e2") ] ~body:(String.make 1024 'b') 200);
      Etag.call ~headers:[] ~meth:`Get io uri2
      >>= fun _ ->
      Oth_abb.Assert.Eq.int ~expected:0 ~actual:!evictions;
      (* A 2 kilobyte body weighs the whole capacity, so the trim drops both 1 kilobyte entries. *)
      Stub.push inner (Stub.served ~headers:[ ("etag", "e3") ] ~body:(String.make 2048 'c') 200);
      Etag.call ~headers:[] ~meth:`Get io uri3
      >>= fun _ ->
      Oth_abb.Assert.Eq.int ~expected:2 ~actual:!evictions;
      Abb.Future.return ())

let test_negative_capacity_raises =
  Oth_abb.test ~name:"a negative capacity raises Invalid_argument" (fun () ->
      (match Etag.create_cache ~capacity:(-1) () with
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
          test_store_and_revalidate;
          test_not_modified_overlay;
          test_200_replaces_entry;
          test_200_without_etag_is_not_revalidated;
          test_200_without_etag_replaces_entry;
          test_successive_not_modified_merges;
          test_caller_conditional_bypasses_cache;
          test_error_statuses_leave_entry;
          test_inner_error_leaves_entry;
          test_miss_error_is_not_stored;
          test_non_get_passthrough;
          test_identity_isolation;
          test_url_isolation;
          test_touch_refreshes_recency;
          test_weight_is_kilobytes;
          test_query_string_is_part_of_the_key;
          test_hooks_report_hits_and_misses;
          test_eviction_reports_on_evict;
          test_negative_capacity_raises;
        ])

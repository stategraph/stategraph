module type KEY = sig
  type identity
  type t

  val make : identity:identity -> meth:[ `Get | `Post | `Delete | `Patch | `Put ] -> Uri.t -> t
  val equal : t -> t -> bool
end

module Make (Io : Openapic.IO) (Key : KEY) = struct
  (* The stored validator, when the stored response carries one, and the response it validates. *)
  module Entry = struct
    type t = {
      etag : string option;
      response : string Openapi.Response.t;
    }
  end

  (* The layer drives [lookup], [store] and [touch] only, so a fetch never runs. Weight is the
     whole kilobytes of the body and never less than one, so an entry always consumes capacity. *)
  module Cache_source = struct
    type k = Key.t
    type args = unit
    type v = Entry.t
    type err = Io.err

    let fetch () = failwith "openapic_abb_io_etag: the etag layer never fetches"
    let equal_k = Key.equal

    let weight entry =
      CCInt.max 1 (CCString.length (Openapi.Response.value entry.Entry.response) / 1024)
  end

  module Cache = Abb_cache.Make (Abb)
  module Lru = Cache.Lru.Make (Cache_source)

  (* The LRU cache the layer revalidates its [`Get] requests against, and the hooks that report
     each answered request: a [`Hit] is a status 304 answer to a stored validator, a [`Miss] is
     any other answer. *)
  module Cache_handle = struct
    type t = {
      lru : Lru.t;
      on_hit : unit -> unit;
      on_miss : unit -> unit;
    }
  end

  type 'a fut = 'a Abb.Future.t
  type err = Io.err

  let pp_err = Io.pp_err
  let ( >>= ) = Io.( >>= )
  let return = Io.return

  let create_cache
      ~capacity
      ?(on_hit = CCFun.const ())
      ?(on_miss = CCFun.const ())
      ?(on_evict = CCFun.const ())
      () =
    Cache_handle.
      {
        lru =
          Lru.create
            { Cache.Lru.on_hit = CCFun.const (); on_miss = CCFun.const (); on_evict; capacity };
        on_hit;
        on_miss;
      }

  type t = {
    io : Io.t;
    cache : (Cache_handle.t * Key.identity) option;
  }

  let create () = { io = Io.create (); cache = None }
  let make_io ~io ~cache ~identity = { io; cache = Some (cache, identity) }

  (* The 304 headers replace the stored headers of the same name, matched without case, so a fresh
     rate-limit header wins while the stored [link] header of a paginated response survives. *)
  let overlay_headers ~stored ~fresh =
    let fresh_names = CCList.map (fun (name, _) -> CCString.lowercase_ascii name) fresh in
    let kept =
      CCList.filter
        (fun (name, _) -> not (Sln_list.String.mem (CCString.lowercase_ascii name) fresh_names))
        stored
    in
    kept @ fresh

  (* Header names are matched without case, as the server may spell them in any case. *)
  let etag response =
    CCList.Assoc.get ~eq:CCString.equal_caseless "etag" (Openapi.Response.headers response)

  let caller_conditional headers =
    CCList.Assoc.mem ~eq:CCString.equal_caseless "if-none-match" headers

  let store cache key response etag =
    let open Abb.Future.Infix_monad in
    Lru.store cache.Cache_handle.lru key Entry.{ etag; response }
    >>= fun _ -> Lru.touch cache.Cache_handle.lru key

  (* Every status 200 answer replaces the entry, so a response without an etag replaces a stored
     validator with none. Every other answer is returned unchanged and leaves the entry alone. *)
  let store_answer ~cache ~key response =
    let open Abb.Future.Infix_monad in
    match Openapi.Response.status response with
    | 200 -> store cache key response (etag response) >>| fun () -> Ok response
    | _ -> return (Ok response)

  let dispatch_answer ~body ~headers ~io ~cache ~key ~uri =
    Io.call ?body ~headers ~meth:`Get io uri
    >>= function
    | Error _ as err -> return err
    | Ok response ->
        cache.Cache_handle.on_miss ();
        store_answer ~cache ~key response

  (* A stored validator turns the request into a conditional one: a 304 answers with the merged
     response and refreshes the entry, and any other answer follows the store rule. *)
  let revalidate ~validator ~body ~headers ~io ~cache ~key ~uri entry =
    let open Abb.Future.Infix_monad in
    let headers = ("if-none-match", validator) :: headers in
    Io.call ?body ~headers ~meth:`Get io uri
    >>= function
    | Error _ as err -> return err
    | Ok response -> (
        match Openapi.Response.status response with
        | 304 ->
            cache.Cache_handle.on_hit ();
            let response =
              Openapi.Response.make
                ~headers:
                  (overlay_headers
                     ~stored:(Openapi.Response.headers entry.Entry.response)
                     ~fresh:(Openapi.Response.headers response))
                ~request_uri:uri
                ~status:200
                (Openapi.Response.value entry.Entry.response)
            in
            (* The merged headers carry the replacement validator when the 304 supplies one and the
               retained validator when it does not. *)
            store cache key response (etag response) >>| fun () -> Ok response
        | _ ->
            cache.Cache_handle.on_miss ();
            store_answer ~cache ~key response)

  let call ?body ~headers ~meth t uri =
    match (meth, t.cache) with
    | `Get, Some (_, _) when caller_conditional headers ->
        (* A caller that supplies [if-none-match] owns the conditional request, so the cache is
           bypassed entirely. A later duplicate header name takes precedence on the wire, so the
           layer must not add its own validator or store the answer. *)
        Io.call ?body ~headers ~meth t.io uri
    | `Get, Some (cache, identity) -> (
        let key = Key.make ~identity ~meth uri in
        Lru.lookup cache.Cache_handle.lru key
        >>= function
        | Some (Ok ({ Entry.etag = Some validator; response = _ } as entry)) ->
            revalidate ~validator ~body ~headers ~io:t.io ~cache ~key ~uri entry
        | Some (Error e) -> return (Error (`Io_err e))
        | Some (Ok { Entry.etag = None; response = _ }) | None ->
            dispatch_answer ~body ~headers ~io:t.io ~cache ~key ~uri)
    | `Get, None | (`Post | `Delete | `Patch | `Put), _ -> Io.call ?body ~headers ~meth t.io uri
end

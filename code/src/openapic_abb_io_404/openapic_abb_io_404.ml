module type KEY = sig
  type identity
  type t

  val make : identity:identity -> meth:[ `Get | `Post | `Delete | `Patch | `Put ] -> Uri.t -> t
  val equal : t -> t -> bool
end

module Make (Io : Openapic.IO) (Key : KEY) = struct
  (* The layer drives [lookup] and [store] only, so a fetch never runs. The weight of an entry
     is the whole kilobytes of its body, at least one. *)
  module Cache_source = struct
    type k = Key.t
    type args = unit
    type v = string Openapi.Response.t
    type err = Io.err

    let fetch () = failwith "openapic_abb_io_404: the 404 layer never fetches"
    let equal_k = Key.equal
    let weight response = CCInt.max 1 (CCString.length (Openapi.Response.value response) / 1024)
  end

  module Cache = Abb_cache.Make (Abb)
  module Expiring = Cache.Expiring.Make (Cache_source)

  (* The cache the layer answers its [`Get] requests from, the rule that decides which URIs may
     store a 404, and the hooks that report each request the layer answers. *)
  module Cache_handle = struct
    type t = {
      expiring : Expiring.t;
      cacheable : Uri.t -> bool;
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
      ~duration
      ?(cacheable = CCFun.const true)
      ?(on_hit = CCFun.const ())
      ?(on_miss = CCFun.const ())
      ?(on_evict = CCFun.const ())
      () =
    Cache_handle.
      {
        expiring =
          Expiring.create
            {
              Cache.Expiring.on_hit = CCFun.const ();
              on_miss = CCFun.const ();
              on_evict;
              duration;
              capacity;
            };
        cacheable;
        on_hit;
        on_miss;
      }

  type t = {
    io : Io.t;
    cache : (Cache_handle.t * Key.identity) option;
  }

  let create () = { io = Io.create (); cache = None }
  let make_io ~io ~cache ~identity = { io; cache = Some (cache, identity) }

  (* [Openapi.Response] carries the URI the inner call answered, so the replay rebuilds the
     response with the URI of the request the caller issued. *)
  let replay ~response ~uri =
    Openapi.Response.make
      ~headers:(Openapi.Response.headers response)
      ~request_uri:uri
      ~status:(Openapi.Response.status response)
      (Openapi.Response.value response)

  let dispatch ~body ~headers ~meth ~io ~cache ~key ~uri =
    let open Abb.Future.Infix_monad in
    Io.call ?body ~headers ~meth io uri
    >>= function
    | Error _ as err -> return err
    | Ok response ->
        if Openapi.Response.status response = 404 && cache.Cache_handle.cacheable uri then
          Expiring.store cache.Cache_handle.expiring key response >>| fun _ -> Ok response
        else return (Ok response)

  let call ?body ~headers ~meth t uri =
    match (meth, t.cache) with
    | `Get, Some (cache, identity) -> (
        let key = Key.make ~identity ~meth uri in
        let open Abb.Future.Infix_monad in
        Expiring.lookup cache.Cache_handle.expiring key
        >>= function
        | Some (Ok response) ->
            cache.Cache_handle.on_hit ();
            return (Ok (replay ~response ~uri))
        (* A settled cache error cannot arise through this layer, which stores only settled [Ok]
           responses; surface it as an [Io_err] rather than hide it. *)
        | Some (Error e) -> return (Error (`Io_err e))
        | None ->
            cache.Cache_handle.on_miss ();
            dispatch ~body ~headers ~meth ~io:t.io ~cache ~key ~uri)
    | `Get, None | (`Post | `Delete | `Patch | `Put), _ -> Io.call ?body ~headers ~meth t.io uri
end

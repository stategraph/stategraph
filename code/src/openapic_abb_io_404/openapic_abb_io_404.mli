(** An IO layer that answers a [get] from a cache of stored 404 responses.

    The layer wraps an inner {!Openapic.IO} module and a cache of responses keyed by {!KEY.t}. A
    [get] whose key holds an unexpired stored 404 is answered from the cache: the stored status,
    body and headers are replayed with the current request URI, and the inner IO is not called. A
    stored 404 is replayed even when the caller supplies its own [if-none-match] header.

    The layer installs no pending future: every lookup answers from a settled stored response, and
    the layer stores only settled [Ok] responses with status 404, so the cache never holds a
    pending, aborted or exceptional entry. A hit does not refresh the TTL: an entry lives for the
    fixed duration measured from the moment it was stored. The replay can therefore answer with a
    404 after the server-side answer changes. The cache is bounded in kilobytes and the weight of an
    entry is the size of its body in kilobytes, at least one. *)

(** The key a response is stored under. *)
module type KEY = sig
  (** The identity the key is scoped to, for example the installation that issued the request. *)
  type identity

  type t

  (** [make ~identity ~meth uri] is the key of a request for [uri] with method [meth]. The cache
      hashes and compares the key structurally, so the key must not hold a value that hashes or
      compares by identity. *)
  val make : identity:identity -> meth:[ `Get | `Post | `Delete | `Patch | `Put ] -> Uri.t -> t

  val equal : t -> t -> bool
end

(** [Make (Io) (Key)] is an {!Openapic.IO} that answers a [get] from the 404s the cache holds.

    Only [`Get] consults the cache. Every other method goes to [Io] with its headers and body
    unchanged. A request with any other method leaves a stored [`Get] entry unchanged, so a same-URI
    write does not invalidate a stored 404.

    A [`Get] whose key is absent, or whose stored entry has expired, goes to [Io] with its headers
    and body unchanged. A status 404 answer for a URI that [cacheable] accepts is stored under the
    key with its headers and body; a status 404 for any other URI is returned and not stored. Any
    other status and any inner error are returned unchanged and leave the entry alone. A [`Get]
    whose key holds an unexpired 404 is answered with the stored status, body and headers and the
    current request URI, and [Io] is not called. The stored headers are replayed verbatim: the layer
    overlays no header and strips no rate-limit header. A caller-supplied [if-none-match] header
    does not bypass the lookup: the stored 404 is still replayed. *)
module Make (Io : Openapic.IO) (Key : KEY) : sig
  include Openapic.IO with type err = Io.err

  (** The cache the layer answers its [`Get] requests against. A capacity of zero stores no entries,
      and a negative capacity raises [Invalid_argument]. *)
  module Cache_handle : sig
    type t
  end

  (** [create_cache ~capacity ~duration ?cacheable ?on_hit ?on_miss ?on_evict ()] is an empty cache
      that holds [capacity] kilobytes, where each entry lives for [duration] measured from the
      moment it was stored. A capacity of zero stores no entries, and a negative capacity raises
      [Invalid_argument]. Only a 404 answer for a URI that [cacheable] accepts is stored; the
      default accepts every URI. [on_hit] runs once for each [`Get] a stored 404 answers, [on_miss]
      once for each [`Get] the layer sends to [Io], and [on_evict] once for each entry that expires
      or that the capacity bound drops. *)
  val create_cache :
    capacity:int ->
    duration:Duration.t ->
    ?cacheable:(Uri.t -> bool) ->
    ?on_hit:(unit -> unit) ->
    ?on_miss:(unit -> unit) ->
    ?on_evict:(unit -> unit) ->
    unit ->
    Cache_handle.t

  (** [make_io ~io ~cache ~identity] is a transport value that sends its requests through [io] and
      answers each [`Get] from [cache] under a key built from [identity]. *)
  val make_io : io:Io.t -> cache:Cache_handle.t -> identity:Key.identity -> t
end

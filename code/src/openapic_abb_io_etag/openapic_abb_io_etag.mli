(** An IO layer that revalidates a [get] against the etag of the response it cached.

    The layer wraps an inner {!Openapic.IO} module and a cache of responses keyed by {!KEY.t}. It
    installs no pending future: every lookup answers from a settled stored response, so an aborted
    or failed request can never be served as a hit. The cache is bounded in kilobytes and the weight
    of an entry is the size of its body in kilobytes, at least one. *)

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

(** [Make (Io) (Key)] is an {!Openapic.IO} that revalidates a [get] that the cache holds.

    Only [`Get] consults the cache. Every other method goes to [Io] with its headers and body
    unchanged.

    A [`Get] whose key is absent goes to [Io] with its headers unchanged, and every status 200
    answer is stored with the [etag] header of the response, or with no validator when the response
    has no [etag] header. A [`Get] whose key is present and whose stored entry has a validator goes
    to [Io] with an [if-none-match] header that carries the validator. A status 304 answer becomes a
    status 200 response that carries the stored body, the current request URI and the 304's headers
    laid over the stored headers. The merged response replaces the entry and carries the [etag] of
    the 304 when the 304 supplies one, otherwise the stored validator. A [`Get] whose key is present
    and whose stored entry has no validator goes to [Io] with its headers unchanged, and its status
    200 answer replaces the entry.

    A [`Get] that carries a caller-supplied [if-none-match] header goes to [Io] with its headers and
    body unchanged. It does not look up, store or touch the cache. An answer that is neither 200 nor
    304, and an inner error, leave the entry unchanged. *)
module Make (Io : Openapic.IO) (Key : KEY) : sig
  include Openapic.IO with type err = Io.err

  (** The cache the layer revalidates its [`Get] requests against. A capacity of zero stores no
      entries, and a negative capacity raises [Invalid_argument]. *)
  module Cache_handle : sig
    type t
  end

  (** [create_cache ~capacity ?on_hit ?on_miss ?on_evict ()] is an empty cache that holds [capacity]
      kilobytes. A capacity of zero stores no entries, and a negative capacity raises
      [Invalid_argument]. [on_hit] runs once for each [`Get] that a stored validator answers with a
      status 304, [on_miss] once for each [`Get] that reaches [Io] and is not answered with a status
      304, and [on_evict] once for each entry the capacity bound drops. An inner error reports
      neither. *)
  val create_cache :
    capacity:int ->
    ?on_hit:(unit -> unit) ->
    ?on_miss:(unit -> unit) ->
    ?on_evict:(unit -> unit) ->
    unit ->
    Cache_handle.t

  (** [make_io ~io ~cache ~identity] is a transport value that sends its requests through [io] and
      revalidates each [`Get] against [cache] under a key built from [identity]. *)
  val make_io : io:Io.t -> cache:Cache_handle.t -> identity:Key.identity -> t
end

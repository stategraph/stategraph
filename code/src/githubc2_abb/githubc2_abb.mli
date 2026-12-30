module Authorization : sig
  type t =
    [ `Token of string
    | `Bearer of string
    ]
end

(** How a call can fail. It is {!Openapic_abb.call_err}, so an error built by either client flows
    into the same handlers. [`Rate_limit_err] comes from [call]: the client's rate-limit instance
    computed a pre-request pause above the ceiling the instance itself holds, and the request is
    refused instead of slept. *)
type call_err = Openapic_abb.call_err [@@deriving show]

(** The transport the etag layer wraps. A [Curl_io] value is stateless. *)
module Curl_io = Openapic_abb.Curl_io

(** The GitHub client: GitHub's media type and pagination over an [Openapic_abb.Make (Etag_io)]
    client that sends through the transport value [create] was handed. *)
type t

(** The transport value {!create} accepts. It sends through the 404 layer over the etag layer over
    the curl transport, and holds the installation the requests are keyed to. *)
module Transport : sig
  type t
end

(** The cache bundle the clients revalidate their [`Get] requests against: an etag cache of
    revalidated responses and a 404 cache of stored 404 answers, keyed alike. *)
module Api_cache : sig
  type t

  (** What a layer reports: the layer that answered ([`Etag] or [`Io_404]) and whether it answered
      from a stored entry ([`Hit]), sent the request to GitHub ([`Miss]), or dropped a stored entry
      ([`Evict]). *)
  type event = [ `Etag | `Io_404 ] * [ `Hit | `Miss | `Evict ]

  (** [create ~capacity_mb ~capacity_404_kb ~ttl_404_seconds ()] is an empty bundle that holds
      [capacity_mb] megabytes of etag entries and [capacity_404_kb] kilobytes of stored 404 answers,
      where each 404 entry lives for [ttl_404_seconds] measured from the moment it was stored. A
      capacity of zero stores no entries, and a negative capacity raises [Invalid_argument]. Only a
      404 answer from the contents, branch or repository probe endpoints is stored, so every other
      endpoint reaches GitHub on each attempt. [on_event] reports each answered [`Get] and each
      evicted entry. *)
  val create :
    ?on_event:(event -> unit) ->
    capacity_mb:int ->
    capacity_404_kb:int ->
    ttl_404_seconds:int ->
    unit ->
    t
end

(** [make_io ~cache ~installation_id ()] is a transport value that sends its requests through the
    curl transport, revalidates each [`Get] against the etag cache and answers a stored 404 from the
    404 cache, both under keys scoped to [installation_id]. *)
val make_io : cache:Api_cache.t -> installation_id:int -> unit -> Transport.t

module Rate_limit : sig
  (** [make ~max_wait ?log_wait_threshold ?on_pause ?sleep ()] is a GitHub pacing instance packed
      for {!Openapic_abb.create}. [max_wait] is the ceiling: a computed pause above it answers
      [`Rate_limit_exceeded] and the request is refused. Every computed pause reports once through
      [on_pause], including a refused one, and only a pause of at least [log_wait_threshold] is
      logged. [sleep] stands in for the wall clock. *)
  val make :
    max_wait:float ->
    ?log_wait_threshold:float ->
    ?on_pause:(float -> unit) ->
    ?sleep:(float -> unit Abb.Future.t) ->
    unit ->
    Openapic_abb.Rate_limit_state.t

  (** Exposed for testing. *)
  module Tests : sig
    (** The pause a response asks of the next request, before [decide] maps it onto the client's
        [`Cont | `Rate_limit_exceeded] decision. [`No_wait] asks for no pause, [`Wait secs] is a
        pause under the ceiling and [`Fail secs] a pause above it, which refuses the request. *)
    type pause =
      [ `No_wait
      | `Wait of float
      | `Fail of float
      ]

    (** [pause ~headers ~now ~max_wait] is the pause a response with [headers] asks of the next
        request at [now] under the ceiling [max_wait]. [retry-after] wins wherever it appears; the
        [x-ratelimit-*] pair spreads the budget left in the window across the calls that remain, so
        a burst paces itself instead of running at full speed until the window empties. An
        unreadable [retry-after] is a 30-second pause. A computed pause above [max_wait] is a
        [`Fail]: the request is refused rather than stalled for minutes.

        {v
          headers:[ ("retry-after", "5") ] ~now:1000.0 ~max_wait:10.0            ->  `Wait 5.0
          headers:[ ("x-ratelimit-remaining", "0");
                    ("x-ratelimit-reset", "1005") ] ~now:1000.0 ~max_wait:10.0  ->  `Wait 5.0
          headers:[ ("x-ratelimit-remaining", "4999");
                    ("x-ratelimit-reset", "1100") ] ~now:1000.0 ~max_wait:10.0  ->  `Wait 0.02
        v} *)
    val pause : headers:(string * string) list -> now:float -> max_wait:float -> pause
  end
end

(** [create auth] builds a GitHub client. [auth] is required. Callers that omit [io] are unchanged.

    The client paces itself with GitHub's own policy: [max_wait] is the ceiling of the pause it
    takes before a request (default 10 seconds) and a longer computed pause fails the request with
    [`Rate_limit_err]. An unreadable [retry-after] counts as a 30-second pause, so it fails while
    the ceiling stays below it. [log_wait_threshold], [on_pause] and [sleep] are that policy's
    controls, and [on_pause] is where a caller plugs in its own metric. [rate_limit] replaces that
    default instance with one of the caller's own, and then the four pacing arguments are ignored.

    A supplied [io] is forwarded unchanged. A cached IO from {!make_io} binds one installation at
    construction, so mint one IO for each installation. A caller that supplied a [Curl_io.t] value
    builds the required transport with {!make_io}. An omitted [io] creates the uncached transport,
    which revalidates nothing. See [Openapic.Make.create] for the rule that the client applies when
    [io] is omitted.

    The client always asks for GitHub's own media type, which the raw client does not set. *)
val create :
  ?user_agent:string ->
  ?base_url:Uri.t ->
  ?call_timeout:float ->
  ?rate_limit:Openapic_abb.Rate_limit_state.t ->
  ?io:Transport.t ->
  ?max_wait:float ->
  ?log_wait_threshold:float ->
  ?on_pause:(float -> unit) ->
  ?sleep:(float -> unit Abb.Future.t) ->
  Authorization.t ->
  t

(** The per-request timeout [call] enforces, if one was configured. *)
val call_timeout : t -> float option

val call : t -> 'a Openapi.Request.t -> ('a Openapi.Response.t, [> call_err ]) result Abb.Future.t

module Tests : sig
  (** [authorization t] is the value of the [authorization] header that [call] attaches to requests
      that carry a credential, for example ["Bearer abc"] or ["token abc"]. [""] when the request
      carries no [authorization] header. *)
  val authorization : t -> string

  (** [user_agent t] is the value of the [user-agent] header that [call] attaches to requests:
      ["Githubc2_abb"] unless the caller named one at [create]. *)
  val user_agent : t -> string
end

(** Iterate all of the pages in a paginated response and combine them. They are returned in the
    order they were received. *)
val collect_all :
  t ->
  [> `OK of 'a list ] Openapi.Request.t ->
  ('a list, [> call_err | `Error ]) result Abb.Future.t

val fold :
  t ->
  init:'a ->
  f:('a -> 'b Openapi.Response.t -> ('a, ([> call_err ] as 'e)) result Abb.Future.t) ->
  'b Openapi.Request.t ->
  ('a, 'e) result Abb.Future.t

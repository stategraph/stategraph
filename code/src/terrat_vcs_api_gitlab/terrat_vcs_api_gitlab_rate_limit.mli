(** GitLab's own rate limit policy, as an instance of {!Openapic_abb.RATE_LIMIT}. A response is
    folded in when it arrives and the pause it asks for is taken before the next request goes out,
    so a rate limit reported by one call is waited out before the next one is sent. *)

(** [make ~max_wait ?on_wait ?sleep ()] is a GitLab pacing instance packed for
    {!Openapic_abb.create}. [max_wait] is the ceiling: a computed pause above it answers
    [`Rate_limit_exceeded] and the request is refused. [on_wait] reports each pause the instance
    takes, before it sleeps it; a refused pause is not reported, because the request it would have
    paced is refused and the refusal is counted by the caller. [sleep] stands in for the wall clock.
*)
val make :
  max_wait:float ->
  ?on_wait:(float -> unit) ->
  ?sleep:(float -> unit Abb.Future.t) ->
  unit ->
  Openapic_abb.Rate_limit_state.t

(** Whether a GitLab response is a rate limit. GitLab rejects a call it rate limits with 403 or 429,
    and reports the limit with the unprefixed [retry-after] or [ratelimit-remaining] and
    [ratelimit-reset] headers. Without this the retry loop never treats a rate limit reply as
    retryable at all. *)
val is_rate_limit_error : 'a Openapi.Response.t -> bool

(** The number of calls left in the rate-limit window that a GitLab response reports, or [None] when
    it reports none. *)
val get_rate_limit_remaining : 'a Openapi.Response.t -> float option

(** Exposed for testing. *)
module Tests : sig
  (** The pause a GitLab response asks of the next request, before [Instance.decide] maps it onto
      the client's [`Cont | `Rate_limit_exceeded] decision. [`No_wait] asks for no pause,
      [`Wait secs] is a pause under the ceiling and [`Fail secs] a pause above it, which refuses the
      request. *)
  type pause =
    [ `No_wait
    | `Wait of float
    | `Fail of float
    ]

  (** [pause ~headers ~status ~now ~max_wait] is the pause a response with [headers] and [status]
      asks of the next request at [now] under the ceiling [max_wait]. A status that is not a rate
      limit asks for no pause at all. [retry-after] wins wherever it appears; otherwise an exhausted
      [ratelimit-remaining] waits until [ratelimit-reset]. An unreadable [retry-after] is a
      one-minute pause. A pause above [max_wait] is a [`Fail].

      {v
        headers:[ ("retry-after", "5") ] ~status:429 ~now:1000.0 ~max_wait:20.0  ->  `Wait 5.0
        headers:[ ("retry-after", "3600") ] ~status:429 ~now:1000.0 ~max_wait:20.0  ->  `Fail 3600.0
          headers:[ ("ratelimit-remaining", "0") ] ~status:200 ~now:1000.0 ~max_wait:20.0  ->
          `No_wait
      v} *)
  val pause : headers:(string * string) list -> status:int -> now:float -> max_wait:float -> pause

  (** The state the instance holds. The packed module aliases [update] and [decide] from here, so
      the suite can pin the recording gate, the ceiling and the pause without unpacking the
      existential that [make] returns. *)
  module Instance : sig
    type t

    val create :
      max_wait:float -> on_wait:(float -> unit) -> sleep:(float -> unit Abb.Future.t) -> t

    (** [update t ~status ~headers] records the pair when [status] is a rate limit and clears it
        otherwise, so a 200 that happens to carry [ratelimit-*] headers paces nothing. *)
    val update : t -> status:int -> headers:(string * string) list -> unit

    (** [decide t] takes the recorded pair once, applies the ceiling, logs, reports through
        [on_wait] and answers [`Cont]; a pause it takes is slept first. A pause above the ceiling
        answers [`Rate_limit_exceeded] with nothing slept and nothing reported. *)
    val decide : t -> Openapic_abb.decision Abb.Future.t
  end
end

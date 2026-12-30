(** [make ~max_wait ?log_wait_threshold ?on_pause ?sleep ()] is a GitHub pacing instance packed for
    {!Openapic_abb.create}. [max_wait] is the ceiling: a computed pause above it answers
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
      [`Cont | `Rate_limit_exceeded] decision. [`No_wait] asks for no pause, [`Wait secs] is a pause
      under the ceiling and [`Fail secs] a pause above it, which refuses the request. *)
  type pause =
    [ `No_wait
    | `Wait of float
    | `Fail of float
    ]

  (** [pause ~headers ~now ~max_wait] is the pause a response with [headers] asks of the next
      request at [now] under the ceiling [max_wait]. [retry-after] wins wherever it appears; the
      [x-ratelimit-*] pair spreads the budget left in the window across the calls that remain. An
      unreadable [retry-after] is a 30-second pause. A pause above [max_wait] is a [`Fail].

      {v
        headers:[ ("retry-after", "5") ] ~now:1000.0 ~max_wait:10.0           ->  `Wait 5.0
        headers:[ ("x-ratelimit-remaining", "0");
                  ("x-ratelimit-reset", "1005") ] ~now:1000.0 ~max_wait:10.0  ->  `Wait 5.0
        headers:[ ("x-ratelimit-remaining", "4999");
                  ("x-ratelimit-reset", "1100") ] ~now:1000.0 ~max_wait:10.0  ->  `Wait 0.02
      v} *)
  val pause : headers:(string * string) list -> now:float -> max_wait:float -> pause
end

include
  Terrat_vcs_api.S
    with type Account.Id.t = int
     and type Config.vcs_config = Terrat_config.Gitlab.t
     and type Client.native = Openapic_abb.t
     and type User.Id.t = string
     and type Pull_request.Id.t = int
     and type Repo.Id.t = int

(** GitLab's own rate limit policy, as an instance of {!Openapic_abb.RATE_LIMIT}. A response is
    folded in when it arrives and the pause it asks for is taken before the next request goes out,
    so a rate limit reported by one call is waited out before the next one is sent. *)
module Rate_limit : sig
  (** [make ~max_wait ?on_wait ?sleep ()] is a GitLab pacing instance packed for
      {!Openapic_abb.create}. [max_wait] is the ceiling: a computed pause above it answers
      [`Rate_limit_exceeded] and the request is refused. [on_wait] reports each pause the instance
      takes, before it sleeps it; a refused pause is not reported, because the request it would have
      paced is refused and the refusal is counted by the caller. [sleep] stands in for the wall
      clock. *)
  val make :
    max_wait:float ->
    ?on_wait:(float -> unit) ->
    ?sleep:(float -> unit Abb.Future.t) ->
    unit ->
    Openapic_abb.Rate_limit_state.t

  (** Exposed for testing. *)
  module Tests : sig
    (** The pause a GitLab response asks of the next request, before [Instance.decide] maps it onto
        the client's [`Cont | `Rate_limit_exceeded] decision. [`No_wait] asks for no pause,
        [`Wait secs] is a pause under the ceiling and [`Fail secs] a pause above it, which refuses
        the request. *)
    type pause =
      [ `No_wait
      | `Wait of float
      | `Fail of float
      ]

    (** [pause ~headers ~status ~now ~max_wait] is the pause a response with [headers] and [status]
        asks of the next request at [now] under the ceiling [max_wait]. A status that is not a rate
        limit asks for no pause at all. [retry-after] wins wherever it appears; otherwise an
        exhausted [ratelimit-remaining] waits until [ratelimit-reset]. An unreadable [retry-after]
        is a one-minute pause. A pause above [max_wait] is a [`Fail].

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
end

(** [openapic_client ?call_timeout ~vcs_config ~token ()] is a GitLab API client for [token], paced
    by {!Rate_limit}. Every request first asks the instance how long to pause, and every response is
    folded back into it. The trailing [()] keeps [?call_timeout] erasable.

    The ceiling of a pause is [call_timeout], or 30 seconds when the caller gives none: a pause
    above it refuses the request with [`Rate_limit_err] rather than overrunning the call budget.
    Every pause the instance takes is observed in [rate_limit_retry_wait_seconds]. *)
val openapic_client :
  ?call_timeout:float -> vcs_config:Terrat_config.Gitlab.t -> token:string -> unit -> Openapic_abb.t

(** Whether a failed call to the forge is a transport fault worth trying again. [`Missing_response]
    is the answer the client has no binding for: the request reached the forge and the status it
    answered with is not one the API declares. A rate limit and a timeout have their own answers at
    the call sites and are not retried here. A 4xx among them is a verdict on the work, not a fault,
    and trying it again cannot change it; a 5xx is the forge failing while it answers. *)
val retryable_missing_response :
  ('a, [> `Missing_response of string Openapi.Response.t ]) result -> bool

(** The retrying call every request to the forge goes through: it tries again while the forge still
    answers with a fault or a 5xx and backs off between tries. A rate limit is paced by the client's
    instance before the request goes out, so this loop holds no rate-limit wait of its own; a pause
    the instance refuses arrives as [`Rate_limit_err], which stops the retries and is counted in
    [rate_limit_err_total]. *)
val call :
  ?tries:int ->
  Openapic_abb.t ->
  'a Openapi.Request.t ->
  ('a Openapi.Response.t, [> Openapic_abb.call_err ]) result Abb.Future.t

(** Whether a merge request can merge, from the [detailed_merge_status] and [has_conflicts] of the
    GitLab merge request API. Only a conflict makes it unmergeable. Approvals, discussions, draft
    state and pipelines do not. [None] while GitLab still computes the merge, or when it does not
    report [has_conflicts].

    GitLab reports in [detailed_merge_status] the first check that fails, and it runs the conflict
    check after the policy checks. A merge request that is not approved thus reports [not_approved]
    whether or not it conflicts. [detailed_merge_status] only tells whether the merge is computed,
    and [has_conflicts] gives the answer.

    {v
      ~detailed_merge_status:(Some "not_approved") ~has_conflicts:(Some false)  ->  Some true
      ~detailed_merge_status:(Some "not_approved") ~has_conflicts:(Some true)   ->  Some false
      ~detailed_merge_status:(Some "checking")     ~has_conflicts:(Some false)  ->  None
    v} *)
val mergeable_of_status :
  detailed_merge_status:string option -> has_conflicts:bool option -> bool option

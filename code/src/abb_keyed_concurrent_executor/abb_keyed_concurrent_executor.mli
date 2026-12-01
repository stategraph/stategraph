(** A keyed concurrent executor allows the concurrent execution of work that is serialized based on
    its derived keys. This allows a piece of work to serialize across multiple dimensions. For
    example, consider a system with users. When renaming a user, the operation to perform the rename
    could have the new username and the old username as keys, guaranteeing no other rename
    operations interfer.

    Order is guaranteed across keys. For example, consider a queue with 3 items in it with the
    following keys: 1) [A], 2) [A, B], 3) [B, C]. Once (1) is executing, (2) cannot be, however (3)
    could be, based purely on the overlapping keys. But (2) would lock a key that (3) depends on.
    Therefore, (3) should only run after (2).

    {b Domain-safety:} cross-task communication uses the [Chan]-based request/reply pattern from RFD
    675 (via {!Abb_service_local}), so callers and the executor's server task may live on different
    domains. The work function passed to {!Make.enqueue} runs on the server task's domain — any
    mutable state your closure captures must be safe to access there. The same constraint applies to
    the keys passed to {!Make.enqueue}: they are consumed on the server's domain. *)

type enqueue_err = [ `Closed ] [@@deriving show]

module Make (S : Abb_intf.S) (Key : Map.OrderedType) (_ : Abb_time.Time_make(S.Future).S) : sig
  type t

  (** The hooks an executor reports its work through. Each keyed hook receives the keys of the task
      it reports, in the order the caller supplied them to {!enqueue}. *)
  module Logger : sig
    type t = {
      exec_task : Key.t list -> unit;
      complete_task : Key.t list -> unit;
      work_done : Key.t list -> unit;
      running_tasks : int -> unit;
      enqueue : Key.t list -> unit;
      queue_time : float -> unit;
    }
  end

  (** Create an executor with the specified number of slots. [?logger] receives the executor's
      reports. *)
  val create : ?logger:Logger.t -> slots:int -> unit -> t S.Future.t

  (** Enqueue a piece of work and answer the value the work function returns. If the queue is
      draining, [enqueue] answers [`Closed]. An empty key list does not block on any other key,
      including other empty key lists.

      A work function that raises fails the caller's future with that exception, and the executor
      keeps running.

      {b Recursion:} a work function that enqueues onto the same executor with a key it already
      holds waits for a key that is not released until the work function returns, so it waits
      forever. *)
  val enqueue :
    t -> keys:Key.t list -> (unit -> 'a S.Future.t) -> ('a, [> enqueue_err ]) result S.Future.t

  (** [enqueue' t ~keys f] is [enqueue t ~keys f] passed to {!S.Future.fork}. The outer future is
      determined as soon as the work is accepted, and the inner future holds [f]'s outcome. Use it
      to start work now and observe the outcome later, without writing the [fork] at the call site —
      the shape {!Abb_bounded_executor.S.run'} has.

      A queue that is already draining answers the same [`Closed] as {!enqueue}. *)
  val enqueue' :
    t ->
    keys:Key.t list ->
    (unit -> 'a S.Future.t) ->
    ('a, [> enqueue_err ]) result S.Future.t S.Future.t

  (** Destroy the executor immediately. Do not wait for any executing or queued work to complete. If
      the executor has already been destroyed, this is a noop. A {!drain_and_destroy} parked on this
      executor answers [()] rather than hanging. *)
  val destroy : t -> unit

  (** Prevent the queue from accepting any more work, wait for all work to complete (queued and
      in-flight), and destroy the queue. Return when queue has been destroyed. If the executor has
      already been destroyed, this is a noop. Work accepted before the drain reaches the server
      still completes. *)
  val drain_and_destroy : t -> unit S.Future.t
end

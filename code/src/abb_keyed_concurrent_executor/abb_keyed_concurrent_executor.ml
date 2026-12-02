type enqueue_err = [ `Closed ] [@@deriving show]

module Queue : sig
  type 'a t

  val empty : 'a t
  val enqueue : 'a -> 'a t -> 'a t
  val dequeue : 'a t -> ('a * 'a t) option
  val prepend : 'a list -> 'a t -> 'a t
end = struct
  type 'a t = {
    front : 'a list;
    rear : 'a list;
  }

  let empty = { front = []; rear = [] }
  let enqueue v t = { t with rear = v :: t.rear }

  let rec dequeue = function
    | { front = []; rear = [] } -> None
    | { front = v :: rest; rear } -> Some (v, { front = rest; rear })
    | { front = []; rear = _ :: _ as rear } -> dequeue { front = CCList.rev rear; rear = [] }

  (* [front] may be empty while [rear] is not, so grow [front] rather than
     replace it. *)
  let prepend vs t = { t with front = vs @ t.front }
end

module Make (S : Abb_intf.S) (Key : Map.OrderedType) (Time : Abb_time.Time_make(S.Future).S) =
struct
  module Fut = S.Future
  module Fut_comb = Abb_fc.Make (Fut)
  module Service = Abb_service_local.Make (S)
  module Key_set = CCSet.Make (Key)

  module Logger = struct
    type t = {
      exec_task : Key.t list -> unit;
      complete_task : Key.t list -> unit;
      work_done : Key.t list -> unit;
      running_tasks : int -> unit;
      enqueue : Key.t list -> unit;
      queue_time : float -> unit;
    }
  end

  module Task = struct
    type t =
      | Task : {
          keys : Key.t list;
          req : (unit -> 'a Fut.t, 'a) Service.Request.t;
          enqueued_at : float;
        }
          -> t

    (* The keys are the only part of a task the queue scan reads, so read them
       without unpacking the existential at every branch. *)
    let keys (Task { keys; _ }) = keys
  end

  module Msg = struct
    type t =
      | Enqueue of Task.t
      | Drain of (unit, unit) Service.Request.t
      | Completed of { keys : Key.t list }
  end

  module Server = struct
    type t = {
      slots : int;
      used_slots : int;
      locked_keys : Key_set.t;
      queue : Task.t Queue.t;
      logger : Logger.t option;
    }

    let make ?logger slots =
      { slots; used_slots = 0; locked_keys = Key_set.empty; queue = Queue.empty; logger }

    (* Run one task as its own chain and report it as it starts and completes.
       The answer travels back through the request handle, so a task of any
       result type shares the queue with a task of another one. *)
    let exec logger chan (Task.Task { keys; req; enqueued_at }) =
      let open Fut.Infix_monad in
      Time.monotonic ()
      >>= fun now ->
      let queue_time = now -. enqueued_at in
      CCOption.iter (fun { Logger.exec_task = log; _ } -> log keys) logger;
      CCOption.iter (fun { Logger.queue_time = log; _ } -> log queue_time) logger;
      Fut.fork
        (Fut_comb.with_finally
           (fun () -> Service.respond req (fun () -> Service.Request.payload req ()))
           ~finally:(fun () ->
             CCOption.iter (fun { Logger.complete_task = log; _ } -> log keys) logger;
             S.Chan.send chan (Msg.Completed { keys }) >>= fun _ -> Fut.return ()))
      >>= fun _ -> Fut.return ()

    let task_can_run would_lock_keys locked_keys keys =
      (not (CCList.exists (CCFun.flip Key_set.mem locked_keys) keys))
      && not (CCList.exists (CCFun.flip Key_set.mem would_lock_keys) keys)

    (* Put the tasks a pass could not dispatch back at the head of the queue, in
       the order they were deferred, ahead of the tasks the pass did not reach. *)
    let requeue_deferred deferred t =
      match deferred with
      | [] -> t
      | deferred -> { t with queue = Queue.prepend (CCList.rev deferred) t.queue }

    (* Dispatch what the queue allows, one task at a time, then requeue what is
       left. The slots guard is first, so a pass that cannot dispatch does not
       touch the queue. *)
    let rec exec_available_work' chan t would_lock_keys deferred =
      if t.slots <= t.used_slots then Fut.return (requeue_deferred deferred t)
      else
        match Queue.dequeue t.queue with
        | None -> Fut.return (requeue_deferred deferred t)
        | Some (task, queue) ->
            let t = { t with queue } in
            if task_can_run would_lock_keys t.locked_keys (Task.keys task) then
              let open Fut.Infix_monad in
              let locked_keys = Key_set.add_list t.locked_keys (Task.keys task) in
              exec t.logger chan task
              >>= fun () ->
              exec_available_work'
                chan
                { t with used_slots = t.used_slots + 1; locked_keys }
                would_lock_keys
                deferred
            else
              exec_available_work'
                chan
                t
                (Key_set.add_list would_lock_keys (Task.keys task))
                (task :: deferred)

    (* Report the gauge once per dispatch pass, so the count the logger sees is
       the number of tasks running after that pass. *)
    let log_running_tasks t =
      CCOption.iter (fun { Logger.running_tasks = log; _ } -> log t.used_slots) t.logger

    let exec_available_work chan t =
      let open Fut.Infix_monad in
      exec_available_work' chan t Key_set.empty []
      >>| fun t ->
      log_running_tasks t;
      t

    (* Release a completed task's keys and its slot. *)
    let complete keys t =
      let locked_keys = CCList.fold_left (CCFun.flip Key_set.remove) t.locked_keys keys in
      { t with used_slots = t.used_slots - 1; locked_keys }

    (* Reply to a parked drain request by sending [`Det ()] over its
       reply chan.  This is the [respond] pattern with no user function
       to run -- we already have the value. *)
    let answer_drain req = Service.respond req (fun () -> Fut.return ())
    let answer_drains drains = Fut_comb.List.iter ~f:answer_drain drains

    let rec loop_drain drains t chan =
      let open Fut.Infix_monad in
      S.Chan.recv chan
      >>= function
      | Ok (Msg.Drain drain) -> loop_drain (drain :: drains) t chan
      | Ok (Msg.Completed { keys }) -> (
          exec_available_work chan (complete keys t)
          >>= function
          | { used_slots = 0; _ } -> answer_drains drains
          | t -> loop_drain drains t chan)
      | Ok (Msg.Enqueue task) ->
          (* The caller was told "accepted" and parks on its reply channel, and
             [drain_and_destroy] promises to wait for queued work, so run the
             late task instead of dropping it. *)
          let (Task.Task { keys; _ }) = task in
          CCOption.iter (fun { Logger.enqueue = log; _ } -> log keys) t.logger;
          let t = { t with queue = Queue.enqueue task t.queue } in
          exec_available_work chan t >>= fun t -> loop_drain drains t chan
      | Error `Chan_closed ->
          (* A [destroy] while a drain is parked settles the parked caller
             instead of crashing the server task. *)
          answer_drains drains

    let rec loop t chan =
      let open Fut.Infix_monad in
      S.Chan.recv chan
      >>= function
      | Ok (Msg.Enqueue task) ->
          let (Task.Task { keys; _ }) = task in
          CCOption.iter (fun { Logger.enqueue = log; _ } -> log keys) t.logger;
          let t = { t with queue = Queue.enqueue task t.queue } in
          exec_available_work chan t >>= fun t -> loop t chan
      | Ok (Msg.Drain drain) when t.used_slots = 0 -> answer_drain drain
      | Ok (Msg.Drain drain) -> loop_drain [ drain ] t chan
      | Ok (Msg.Completed { keys }) ->
          CCOption.iter (fun { Logger.work_done = log; _ } -> log keys) t.logger;
          exec_available_work chan (complete keys t) >>= fun t -> loop t chan
      | Error `Chan_closed -> Fut.return ()
  end

  type t = {
    (* [draining] is read by [enqueue] on the caller's domain and
       written by [drain_and_destroy] on potentially a different domain
       (under RFD-675 multi-domain, [enqueue] callers may run unpinned
       while [drain_and_destroy] runs on the scheduler).  An [Atomic.t]
       gives the cross-domain visibility a [mutable bool] does not: a
       stale read would tell an [enqueue] caller its work is accepted
       after the drain has already answered.  The Atomic does NOT
       serialize the flip with the [Drain]-send below: that ordering is
       provided by setting the flag {i before} the [Service.call]. *)
    draining : bool Atomic.t;
    w : Msg.t S.Chan.t;
  }

  let create ?logger ~slots () =
    let open Fut.Infix_monad in
    (* Service Chan carries only control traffic; the work queue lives
       inside [Server.t].  Pick a capacity that absorbs bursts without
       parking [enqueue] callers. *)
    Service.create ~capacity:100_000 (Server.loop (Server.make ?logger slots))
    >>= fun w -> Fut.return { draining = Atomic.make false; w }

  let enqueue { draining; w } ~keys task =
    if Atomic.get draining then Fut.return (Error `Closed)
    else
      let open Fut.Infix_monad in
      Time.monotonic ()
      >>= fun enqueued_at ->
      Service.call w (fun req -> Msg.Enqueue (Task.Task { keys; req; enqueued_at })) task
      >>= function
      | Ok v -> Fut_comb.return_ok v
      | Error `Chan_closed -> Fut.return (Error `Closed)

  (* The accept-time shape, the way [Abb_bounded_executor.run'] gives it: the outer future is
     determined when the work is accepted, and the inner one holds the work's outcome. A caller that
     does not join therefore does not hold a queue slot open. *)
  let enqueue' t ~keys task = Fut.fork (enqueue t ~keys task)
  let destroy { w; _ } = S.Chan.close w

  let drain_and_destroy ({ w; _ } as t) =
    let open Fut.Infix_monad in
    (* Flip [draining] BEFORE issuing the [Drain] call.  An [enqueue] that
       reads the flag after the flip short-circuits with [Error `Closed]
       without touching the Chan; one that read it before the flip is a
       late task, and [loop_drain] runs it. *)
    Atomic.set t.draining true;
    Service.call w (fun req -> Msg.Drain req) ()
    >>= function
    | Ok () -> Fut.return ()
    | Error `Chan_closed -> Fut.return ()
end

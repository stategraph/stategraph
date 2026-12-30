let src = Logs.Src.create "terrat_vcs_api_gitlab_rate_limit"

module Logs = (val Logs.src_log src : Logs.LOG)

let one_minute = Duration.(to_f (of_min 1))
let is_rate_limit_status status = status = 403 || status = 429

type pause =
  [ `No_wait
  | `Wait of float
  | `Fail of float
  ]

let pause ~headers ~status ~now ~max_wait =
  let get k = CCList.Assoc.get ~eq:CCString.equal_caseless k headers in
  (* The reset instant can already have passed, which is a wait of zero rather
     than a negative sleep. *)
  let decide wait =
    let wait = CCFloat.max 0.0 wait in
    if wait > max_wait then `Fail wait else `Wait wait
  in
  if is_rate_limit_status status then
    match (get "retry-after", get "ratelimit-remaining", get "ratelimit-reset") with
    | Some retry_after, _, _ ->
        decide @@ CCOption.map_or ~default:one_minute CCFloat.of_int (CCInt.of_string retry_after)
    | None, Some "0", Some retry_time ->
        decide
        @@ CCOption.map_or
             ~default:one_minute
             (fun reset -> reset -. now)
             (CCFloat.of_string_opt retry_time)
    | _, _, _ -> `No_wait
  else `No_wait

module Instance = struct
  type t = {
    max_wait : float;
    on_wait : float -> unit;
    sleep : float -> unit Abb.Future.t;
    pending : (int * (string * string) list) option Atomic.t;
  }

  let create ~max_wait ~on_wait ~sleep = { max_wait; on_wait; sleep; pending = Atomic.make None }

  (* The status is kept with the headers so that [decide] hands the policy core the same pair
     [update] was given: the gate has already been applied, and the core still sees a rate-limit
     status. *)
  let update t ~status ~headers =
    Atomic.set t.pending (if is_rate_limit_status status then Some (status, headers) else None)

  let decide t =
    (* The pause belongs to the request about to go out, so it is taken once. *)
    match Atomic.exchange t.pending None with
    | None -> Abb.Future.return `Cont
    | Some (status, headers) -> (
        let open Abb.Future.Infix_monad in
        Abb.Sys.time ()
        >>= fun now ->
        match pause ~headers ~status ~now ~max_wait:t.max_wait with
        | `No_wait -> Abb.Future.return `Cont
        | `Fail wait ->
            Logs.warn (fun m -> m "RATE_LIMIT : ERR : wait=%0.2f : max_wait=%0.2f" wait t.max_wait);
            Abb.Future.return `Rate_limit_exceeded
        | `Wait wait ->
            Logs.debug (fun m ->
                m "RATE_LIMIT : WAIT : wait=%0.2f : max_wait=%0.2f" wait t.max_wait);
            t.on_wait wait;
            t.sleep wait >>| fun () -> `Cont)
end

(* [RATE_LIMIT.create] takes no argument, so the knobs are captured here and [create] mints the
   cold-start state from them. [make] packs that same state, so the contract's [create] is what
   builds the instance rather than a second, unused path. *)
let make ~max_wait ?(on_wait = ignore) ?(sleep = Abb.Sys.sleep) () =
  let module R = struct
    type t = Instance.t

    let create () = Instance.create ~max_wait ~on_wait ~sleep
    let update = Instance.update
    let decide = Instance.decide
  end in
  Openapic_abb.Rate_limit_state.Rate_limit ((module R), R.create ())

let is_rate_limit_error resp =
  let headers = Openapi.Response.headers resp in
  let get k = CCList.Assoc.get ~eq:CCString.equal_caseless k headers in
  is_rate_limit_status (Openapi.Response.status resp)
  &&
  match (get "retry-after", get "ratelimit-remaining", get "ratelimit-reset") with
  | Some _, _, _ | None, Some "0", Some _ -> true
  | _, _, _ -> false

let get_rate_limit_remaining resp =
  let headers = Openapi.Response.headers resp in
  let get k = CCList.Assoc.get ~eq:CCString.equal_caseless k headers in
  CCOption.map CCFloat.of_int @@ CCOption.flat_map CCInt.of_string @@ get "ratelimit-remaining"

(* The test-only surface of the module. *)
module Tests = struct
  type nonrec pause = pause

  let pause = pause

  module Instance = Instance
end

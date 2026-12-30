let src = Logs.Src.create "githubc2_abb_rate_limit"

module Logs = (val Logs.src_log src : Logs.LOG)

(* The wait substituted for a retry-after header that is present but unreadable.  A
   wait we cannot read is a wait we will not gamble on. *)
let unreadable_wait = 30.0

(* The pause the policy computes for a response. The wait amount stays in this module: the
   transport needs only a go or a refusal, and this is what the suite pins. [`Fail secs] is a
   pause of [secs] seconds above the ceiling. *)
type pause =
  [ `No_wait
  | `Wait of float
  | `Fail of float
  ]

let pause ~headers ~now ~max_wait =
  let get k = CCList.Assoc.get ~eq:CCString.equal_caseless k headers in
  (* The reset instant can already have passed, which is a wait of zero rather than a
     negative sleep. *)
  let clamp wait = CCFloat.max 0.0 wait in
  let decide wait =
    let wait = clamp wait in
    if wait > max_wait then `Fail wait else `Wait wait
  in
  match get "retry-after" with
  | Some retry_after ->
      decide @@ CCOption.map_or ~default:unreadable_wait Fun.id (CCFloat.of_string_opt retry_after)
  | None -> (
      match (get "x-ratelimit-remaining", get "x-ratelimit-reset") with
      | Some remaining, Some reset -> (
          match (CCFloat.of_string_opt remaining, CCFloat.of_string_opt reset) with
          | Some remaining, Some reset ->
              if remaining <= 0.0 then decide (reset -. now)
              else
                (* The +1 counts the request that is about to be made. *)
                decide ((reset -. now) /. (remaining +. 1.0))
          | _ -> `No_wait)
      | _ -> `No_wait)

let make
    ~max_wait
    ?(log_wait_threshold = CCFloat.max_float)
    ?(on_pause = ignore)
    ?(sleep = Abb.Sys.sleep)
    () =
  let module M : Openapic_abb.RATE_LIMIT = struct
    type t = { last_headers : (string * string) list option Atomic.t }

    let create () = { last_headers = Atomic.make None }

    (* GitHub gates on no status, so every response's headers reach the state. *)
    let update t ~status:_ ~headers = Atomic.set t.last_headers (Some headers)

    let decide t =
      let open Abb.Future.Infix_monad in
      match Atomic.get t.last_headers with
      | None -> Abb.Future.return `Cont
      | Some headers -> (
          Abb.Sys.time ()
          >>= fun now ->
          match pause ~headers ~now ~max_wait with
          | `No_wait -> Abb.Future.return `Cont
          | `Wait wait when wait >= log_wait_threshold ->
              Logs.warn (fun m -> m "RATE_LIMIT : WAIT : wait=%0.2f : max_wait=%0.2f" wait max_wait);
              on_pause wait;
              sleep wait >>| fun () -> `Cont
          | `Wait wait ->
              on_pause wait;
              sleep wait >>| fun () -> `Cont
          | `Fail wait ->
              Logs.warn (fun m -> m "RATE_LIMIT : ERR : wait=%0.2f : max_wait=%0.2f" wait max_wait);
              on_pause wait;
              Abb.Future.return `Rate_limit_exceeded)
  end
  in
  Openapic_abb.Rate_limit_state.Rate_limit ((module M), M.create ())

(* The test-only surface of the module. *)
module Tests = struct
  type nonrec pause = pause

  let pause = pause
end

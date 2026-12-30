let src = Logs.Src.create "pgsql.io"

module Logs = (val Logs.src_log src : Logs.LOG)

let buf_size = 1024 * 8
let buf_size_threshold = 1024 * 8

exception Nested_tx_not_supported

module Backend_key_data = struct
  (* Captured for the unimplemented PostgreSQL CancelRequest flow. *)
  type t = {
    pid : int32;
    secret_key : int32;
  }
  [@@warning "-69"]
end

type notification = {
  pid : int32;
  channel : string;
  payload : string;
}

type t = {
  mutable connected : bool;
  decoder : Pgsql_codec.Decode.t;
  buf : Bytes.t;
  scratch : Buffer.t;
  r : Abbs_io_buffered.reader Abbs_io_buffered.t;
  w : Abbs_io_buffered.writer Abbs_io_buffered.t;
  backend_key_data : Backend_key_data.t;
  mutable unique_id : int;
  notice_response : (char * string) list -> unit;
  (* Asynchronous NotificationResponse frames (LISTEN/NOTIFY) are enqueued here as
     they are decoded -- during [wait_for_notification] and during any ordinary
     query/fetch on this connection.  [wait_for_notification] pops the front (or
     blocks for the next); [get_notification] pops without blocking. *)
  notifications : notification Queue.t;
  (* Set once [listen] has been issued on this connection; a conservative "this
     connection may have active LISTENs" flag (not a per-channel set).  Lets the
     pool skip an [UNLISTEN *] round trip on return when no LISTEN was ever used.
     Cleared by [unlisten_all]. *)
  mutable listening : bool;
  mutable expected_frames : (Pgsql_codec.Frame.Backend.t -> bool) list;
  mutable in_tx : bool;
  (* Atomic so that concurrent claim attempts from different domains
     resolve via a single CAS — at most one wins and proceeds, the
     others see [busy=true] and raise. *)
  busy : bool Atomic.t;
  buf_size_threshold : int;
  id : Uuidm.t;
  (* Per-connection prepared-statement cache: query text -> server-side
     statement name.  A PostgreSQL prepared statement created by [Parse] lives
     for the session, so a query executed more than once on the same connection
     can skip re-parsing (and re-planning) by reusing its cached name.  The cache
     is cleared on transaction rollback (a statement first parsed inside a
     rolled-back transaction is dropped by the server) and evicted on a
     stale-statement error. *)
  stmt_cache : (string, string) Hashtbl.t;
  (* Wire bytes, in each direction.  The two counters are incremented at the four
     places this module touches the socket: the two reads in [wait_for_frames] and
     [wait_for_frame_needed_bytes], and the two writes in [send_frame] and
     [send_frames].

     They are plain [mutable int] and not [Atomic], because [busy] gives one
     connection to one caller at a time, thus no two writers exist. *)
  mutable rx_bytes : int;
  mutable tx_bytes : int;
}
[@@warning "-69"]

let add_expected_frame t frame = t.expected_frames <- frame :: t.expected_frames
let add_expected_frames t frames = t.expected_frames <- List.rev frames @ t.expected_frames

let consume_expected_frames t =
  let expected_frames = t.expected_frames in
  t.expected_frames <- [];
  List.rev expected_frames

let gen_unique_id t prefix =
  let ret = prefix ^ string_of_int t.unique_id in
  t.unique_id <- t.unique_id + 1;
  ret

let stmt_cache_find t query = Hashtbl.find_opt t.stmt_cache query
let stmt_cache_add t query name = Hashtbl.replace t.stmt_cache query name
let stmt_cache_remove t query = Hashtbl.remove t.stmt_cache query
let stmt_cache_clear t = Hashtbl.reset t.stmt_cache

(* Defined up here (rather than near the other lifecycle functions) so the Io
   module can call it directly when it needs to fail a connection.

   Closing the reader closes the socket the writer shares, and drops the bytes the writer has not sent:
   a flush could wait on a link that does not move. *)
let destroy t =
  if t.connected then (
    t.connected <- false;
    Abbs_fc.ignore (Abbs_io_buffered.close t.r))
  else Abb.Future.return ()

(* Destroy the connection and answer [err].  Every path that finds the connection unusable goes
   through here: with [connected] cleared on its own, a later [destroy] does nothing and the socket
   stays open. *)
let fail t err =
  let open Abb.Future.Infix_monad in
  destroy t >>| fun () -> Error err

type integrity_err = {
  code : string;
  message : string;
  detail : string option;
  constraint_name : string option;
  table_name : string option;
  schema_name : string option;
  column_name : string option;
}
[@@deriving show]

type pgsql_err = {
  code : string;
  message : string;
  detail : string option;
  hint : string option;
}
[@@deriving show]

module Io = struct
  type err = [ `Parse_error of Pgsql_codec.Decode.err ] [@@deriving show]

  let encode_frame buf frame =
    Buffer.clear buf;
    Pgsql_codec.Encode.frontend_msg buf frame;
    Buffer.to_bytes buf

  let write_buf bytes = Abb_intf.Write_buf.{ buf = bytes; pos = 0; len = Bytes.length bytes }

  (* An abort or an exception can stop a send with part of a message written.  The server then waits
     for the rest of the message, with its transaction open, and no frame can follow on this
     connection: a [Sync] or a [ROLLBACK] would be read as the rest of the message, and their answer
     would never come.  Destroy the connection, so the server ends the session and rolls the
     transaction back. *)
  let sent_whole conn send = Abbs_fc.on_failure send ~failure:(fun () -> destroy conn)

  let send_frame conn frame =
    if conn.connected then
      let send_frame' =
        Logs.debug (fun m ->
            m "%s Tx %a" (Uuidm.to_string conn.id) Pgsql_codec.Frame.Frontend.pp frame);
        let open Abbs_fc.Infix_result_monad in
        let bytes = encode_frame conn.scratch frame in
        conn.tx_bytes <- conn.tx_bytes + Bytes.length bytes;
        Abbs_io_buffered.write conn.w ~bufs:[ write_buf bytes ]
        >>= fun _ -> Abbs_io_buffered.flushed conn.w
      in
      let open Abb.Future.Infix_monad in
      sent_whole conn (fun () -> send_frame')
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error `E_io | Error `E_no_space | Error (`Unexpected _) -> fail conn `Disconnected
    else Abbs_fc.return_err `Disconnected

  (* Send several frames as a single buffered write + flush.  Each frame is
     encoded into its own fresh byte buffer (encode_frame copies out via
     Buffer.to_bytes), so reusing [conn.scratch] across frames is safe.  This
     keeps a Parse/Bind/Execute/Sync batch in one socket write rather than one
     write+flush per frame, which avoids the latency of many small TLS records
     and Nagle/delayed-ACK stalls between them. *)
  let send_frames conn frames =
    if conn.connected then
      let send_frames' =
        List.iter
          (fun frame ->
            Logs.debug (fun m ->
                m "%s Tx %a" (Uuidm.to_string conn.id) Pgsql_codec.Frame.Frontend.pp frame))
          frames;
        let open Abbs_fc.Infix_result_monad in
        let bufs = List.map (fun frame -> write_buf (encode_frame conn.scratch frame)) frames in
        conn.tx_bytes <-
          conn.tx_bytes + List.fold_left (fun a b -> a + b.Abb_intf.Write_buf.len) 0 bufs;
        Abbs_io_buffered.write conn.w ~bufs >>= fun _ -> Abbs_io_buffered.flushed conn.w
      in
      let open Abb.Future.Infix_monad in
      sent_whole conn (fun () -> send_frames')
      >>= function
      | Ok _ as r -> Abb.Future.return r
      | Error `E_io | Error `E_no_space | Error (`Unexpected _) -> fail conn `Disconnected
    else Abbs_fc.return_err `Disconnected

  let backend_msg conn len buf =
    if Pgsql_codec.Decode.buffer_length conn.decoder > conn.buf_size_threshold then
      Abb.Thread.run (fun () -> Pgsql_codec.Decode.backend_msg conn.decoder ~pos:0 ~len buf)
    else Abb.Future.return (Pgsql_codec.Decode.backend_msg conn.decoder ~pos:0 ~len buf)

  (* Pull asynchronous NotificationResponse frames out of a freshly decoded frame
     list, delivering each (in arrival order) to the connection's registered
     handler and dropping it when none is registered.  This is the single point
     every decoded frame passes through, so centralising it here means no
     downstream consume loop ever sees a NotificationResponse: a notification
     interleaved into any query/fetch/copy stream is enqueued here instead of
     being mistaken for an unexpected frame and tearing down the connection.
     Returns the remaining frames. *)
  let dispatch_notifications conn frames =
    CCList.filter
      (function
        | Pgsql_codec.Frame.Backend.NotificationResponse { pid; channel; payload } ->
            Queue.add { pid; channel; payload } conn.notifications;
            false
        | _ -> true)
      frames

  (* When a bad frame follows good ones, the decoder returns the good ones and reports the error on
     the next call.  Make that call now: the good frames can complete the operation, and the
     connection would then go back to the pool with a stream that nobody can read.  The bytes that
     remain hold no complete frame, so this call loses nothing. *)
  let destroy_on_pending_parse_error conn = function
    | [] -> Abb.Future.return ()
    | _ :: _ -> (
        match Pgsql_codec.Decode.backend_msg conn.decoder ~pos:0 ~len:0 conn.buf with
        | Ok _ -> Abb.Future.return ()
        | Error _ -> destroy conn)

  (* [backend_msg] with notification extraction folded in.  Used by every frame
     consumer so notifications are queued (never delivered to a consume loop). *)
  let backend_msg_dispatch conn len buf =
    let open Abb.Future.Infix_monad in
    backend_msg conn len buf
    >>= function
    | Ok frames ->
        let remaining = dispatch_notifications conn frames in
        destroy_on_pending_parse_error conn frames >>| fun () -> Ok remaining
    | Error _ as err -> Abb.Future.return err

  (* Decode synchronously, never via [Abb.Thread.run].  [wait_for_notification]
     relies on read -> decode -> enqueue running as one uninterruptible step on the
     scheduler's single domain: an abort (from a wrapping [Abbs_fc
     .timeout]) is then processed as a separate step that can only land while we are
     blocked on the socket read -- where no bytes have been consumed -- and never
     between consuming bytes off the socket and enqueueing the notification they
     decode to.  Offloading the decode to another domain would open exactly that
     gap (the bytes get consumed and the enqueue continuation gets skipped on
     abort), so we decode inline.  Notification traffic is small, so this never
     blocks the loop the way a large query response could. *)
  let backend_msg_sync conn len buf =
    Abb.Future.return (Pgsql_codec.Decode.backend_msg conn.decoder ~pos:0 ~len buf)

  let rec wait_for_frames conn =
    let open Abb.Future.Infix_monad in
    backend_msg_dispatch conn 0 conn.buf
    >>= fun ret ->
    match ret with
    | Ok [] -> (
        Abbs_io_buffered.read conn.r ~buf:conn.buf ~pos:0 ~len:(Bytes.length conn.buf)
        >>= function
        | Ok 0 | Error `E_io | Error (`Unexpected _) -> fail conn `Disconnected
        | Ok n ->
            (* Logs.debug (fun m -> m "Rx = %S%!" (Bytes.to_string (Bytes.sub conn.buf 0 n))); *)
            conn.rx_bytes <- conn.rx_bytes + n;
            backend_msg_dispatch conn n conn.buf >>= fun ret -> wait_for_frames' conn ret)
    | r -> wait_for_frames' conn r

  and wait_for_frames' conn = function
    | Ok [] when Pgsql_codec.Decode.needed_bytes conn.decoder = None -> wait_for_frames conn
    | Ok [] -> wait_for_frame_needed_bytes conn
    | Ok fs as r ->
        List.iter
          (fun frame ->
            Logs.debug (fun m ->
                m "%s Rx %a" (Uuidm.to_string conn.id) Pgsql_codec.Frame.Backend.pp frame))
          fs;
        Abb.Future.return r
    | Error err -> fail conn (`Parse_error err)

  and wait_for_frame_needed_bytes conn =
    (* Read all the needed bytes, this is an important performance optimization
       for large queries responses. *)
    match Pgsql_codec.Decode.needed_bytes conn.decoder with
    | Some needed_bytes -> (
        let open Abb.Future.Infix_monad in
        let b = Buffer.create needed_bytes in
        let buf = Bytes.create buf_size in
        let needed_bytes = ref needed_bytes in
        Abbs_fc.retry
          ~f:(fun () ->
            let open Abbs_fc.Infix_result_monad in
            Abbs_io_buffered.read conn.r ~buf ~pos:0 ~len:(Bytes.length buf)
            >>| fun n ->
            Buffer.add_subbytes b buf 0 n;
            needed_bytes := !needed_bytes - n;
            n)
          ~while_:(function
            | Ok 0 | Error _ -> false
            | Ok _ -> !needed_bytes > 0)
          ~betwixt:(fun _ -> Abbs_fc.unit)
        >>= function
        | Ok 0 | Error `E_io | Error (`Unexpected _) -> fail conn `Disconnected
        | Ok _ -> (
            let buf = Buffer.to_bytes b in
            conn.rx_bytes <- conn.rx_bytes + Bytes.length buf;
            backend_msg_dispatch conn (Bytes.length buf) buf
            >>= fun ret ->
            match ret with
            | Ok [] -> wait_for_frames conn
            | Ok _ as r -> Abb.Future.return r
            | Error err -> fail conn (`Parse_error err)))
    | None -> assert false

  let rec consume_until ?(fs = []) conn f =
    let open Abbs_fc.Infix_result_monad in
    (if fs <> [] then Abbs_fc.return_ok fs else wait_for_frames conn)
    >>= fun received_fs ->
    match CCList.drop_while (fun fr -> not (f fr)) received_fs with
    | [] -> consume_until conn f
    | _fr :: fs ->
        (* Printf.printf "fr = %s\n%!" (Pgsql_codec.Frame.Backend.show fr);
         * List.iter (fun frame -> Printf.printf "Fs %s\n%!" (Pgsql_codec.Frame.Backend.show frame)) fs; *)
        Abbs_fc.return_ok fs

  (* The backend's ReadyForQuery status byte ('I' idle, 'T' in tx, 'E' failed
     tx) is the authoritative transaction state.  Trust it over our own in_tx
     flag.  Gating the drain on in_tx (rather than resyncing from the server)
     means a stale in_tx makes us reject the real ReadyForQuery and wait forever
     for one that will never come -- a permanent idle-in-transaction hang.  Loud
     log on disagreement so the desync is visible in production. *)
  let resync_in_tx conn status =
    let backend_in_tx = status = 'T' || status = 'E' in
    if backend_in_tx <> conn.in_tx then (
      (* The connection was in an unexpected state: our in_tx flag disagreed with
         the backend's authoritative transaction status.  Resync the flag so this
         op fails fast (instead of hanging on a ReadyForQuery that never comes),
         but also FAIL THE CONNECTION -- a desync means we can no longer trust the
         frame stream, so mark it dead.  The pool destroys dead connections on
         return rather than handing the corruption to the next caller. *)
      Logs.err (fun m ->
          m
            "%s CONNECTION DESYNC DETECTED : in_tx=%b backend_status=%c : failing and closing the \
             connection"
            (Uuidm.to_string conn.id)
            conn.in_tx
            status);
      conn.in_tx <- backend_in_tx;
      (* Fail the connection: a desync means we can no longer trust the frame
         stream.  [destroy] flips [connected] AND closes the writer, so the
         underlying socket is released (not leaked) and the connection is never
         reused.  Idempotent, so a later [destroy] from the pool is a safe
         no-op. *)
      destroy conn)
    else (
      conn.in_tx <- backend_in_tx;
      Abb.Future.return ())

  (* Drain frames up to the next ReadyForQuery -- [consume] runs the actual
     consume loop with the status-capturing predicate we pass it -- then resync
     conn.in_tx from the backend's authoritative status.  Shared by
     [error_response] and [reset] so the ReadyForQuery / in_tx handling lives in
     exactly one place. *)
  let drain_to_ready_for_query conn ~consume =
    let open Abbs_fc.Infix_result_monad in
    conn.expected_frames <- [];
    let status = ref None in
    consume (function
      | Pgsql_codec.Frame.Backend.ReadyForQuery { status = s } ->
          status := Some s;
          true
      | _ -> false)
    >>= fun res ->
    let open Abb.Future.Infix_monad in
    (match !status with
      | Some s -> resync_in_tx conn s
      | None -> Abb.Future.return ())
    >>= fun () ->
    assert (res = []);
    Abbs_fc.return_ok ()

  let error_response conn fs = drain_to_ready_for_query conn ~consume:(consume_until ~fs conn)

  let handle_err_frame msgs =
    let c = CCList.Assoc.get_exn ~eq:Char.equal 'C' msgs in
    let m = CCList.Assoc.get_exn ~eq:Char.equal 'M' msgs in
    let d = CCList.Assoc.get ~eq:Char.equal 'D' msgs in
    let h = CCList.Assoc.get ~eq:Char.equal 'H' msgs in
    let n = CCList.Assoc.get ~eq:Char.equal 'n' msgs in
    let t = CCList.Assoc.get ~eq:Char.equal 't' msgs in
    let s = CCList.Assoc.get ~eq:Char.equal 's' msgs in
    let col = CCList.Assoc.get ~eq:Char.equal 'c' msgs in
    let pgsql_err = { code = c; message = m; detail = d; hint = h } in
    let integrity_err =
      {
        code = c;
        message = m;
        detail = d;
        constraint_name = n;
        table_name = t;
        schema_name = s;
        column_name = col;
      }
    in
    match c with
    (* Unique/exclusion violations *)
    | "23505" | "23P01" -> `Unique_violation_err integrity_err
    (* Foreign key / restrict *)
    | "23503" | "23001" -> `Foreign_key_err integrity_err
    (* Other integrity constraints *)
    | "23000" | "23502" | "23514" | "40002" -> `Integrity_err integrity_err
    (* Deadlock / serialization failure *)
    | "40001" | "40P01" -> `Deadlock_detected pgsql_err
    (* Lock timeout *)
    | "55P03" -> `Lock_timeout pgsql_err
    (* Statement timeout *)
    | "57014" -> `Statement_timeout
    (* Syntax / access errors *)
    | c when String.length c >= 2 && String.sub c 0 2 = "42" -> `Syntax_err pgsql_err
    (* All other SQLSTATE codes *)
    | _ -> `Pgsql_err pgsql_err

  (* The frames that carry no answer to the operation in flight, at any position in a response.
     PostgreSQL reports a changed [GUC_REPORT] setting with a [ParameterStatus], and a [RAISE NOTICE]
     with a [NoticeResponse].  Either frame can come before the [CommandComplete] of the statement,
     and either can come between it and the [ReadyForQuery].  One response arrives as one list of
     frames ([wait_for_frames]), so a matcher that lists these classes arm by arm lets a sibling
     tail reject a frame that its own phase matcher accepts.  One predicate keyed on the frame type
     is the one place that says which classes are tolerable.  The [NoticeResponse] arm hands its
     message list to [conn.notice_response] before it answers [true], so a frame this predicate
     accepts is reported exactly once and then dropped.

     [ErrorResponse] is not here.  It ends the operation, drains the wire to [ReadyForQuery], and
     mutates the connection state, so no boolean predicate can express it. *)
  let skip_or_report_frame conn = function
    | Pgsql_codec.Frame.Backend.ParameterStatus _ -> true
    | Pgsql_codec.Frame.Backend.NoticeResponse { msgs } ->
        conn.notice_response msgs;
        true
    | _ -> false

  let rec consume_matching ?(skip_leading_unmatched = false) conn fs =
    let open Abbs_fc.Infix_result_monad in
    wait_for_frames conn
    >>= fun received_fs -> match_frames ~skip_leading_unmatched conn fs received_fs

  and match_frames ~skip_leading_unmatched conn fs received_fs =
    match (fs, received_fs) with
    | [], _ -> Abbs_fc.return_ok received_fs
    | _, [] -> consume_matching ~skip_leading_unmatched conn fs
    | f :: fs, r_f :: r_fs when f r_f -> match_frames ~skip_leading_unmatched:false conn fs r_fs
    | _, (Pgsql_codec.Frame.Backend.ErrorResponse { msgs } :: _ as r_fs) ->
        let open Abb.Future.Infix_monad in
        error_response conn r_fs >>= fun _ -> Abbs_fc.return_err (handle_err_frame msgs)
    | _, r_f :: r_fs when skip_or_report_frame conn r_f ->
        match_frames ~skip_leading_unmatched conn fs r_fs
    | _, _ :: r_fs when skip_leading_unmatched -> match_frames ~skip_leading_unmatched conn fs r_fs
    | _, _ ->
        let open Abb.Future.Infix_monad in
        reset conn >>= fun _ -> Abbs_fc.return_err (`Unmatching_frame received_fs)

  and reset conn =
    let open Abbs_fc.Infix_result_monad in
    send_frame conn Pgsql_codec.Frame.Frontend.Sync
    >>= fun () ->
    drain_to_ready_for_query conn ~consume:(fun is_ready ->
        consume_matching ~skip_leading_unmatched:true conn [ is_ready ])

  (* Pop the oldest queued notification, or -- if the queue is empty -- block
     reading from the connection (enqueueing every NotificationResponse via
     [dispatch_notifications]) until one arrives, then return it.
     [`Disconnected] if the connection drops.  A notice or a reported GUC change
     answers nothing, so it is dropped and the wait continues; any other
     non-notification frame resets and reports [`Unmatching_frame].  Takes no
     timeout: callers wrap it in [Abbs_fc.timeout].

     Abort safety (a wrapping [timeout] aborts this future as a notification may be
     arriving): the only suspension point is the [Abbs_io_buffered.read] below, apart
     from the [destroy] after a parse error, which ends the connection anyway.
     Everything from a completed read through [backend_msg_sync] (synchronous
     decode) and [dispatch_notifications] (synchronous enqueue) runs inline in a
     single scheduler step on the one driving domain, so an abort -- handled as a
     separate step -- can only land *while blocked on the read*, before any bytes
     are consumed off the socket.  It can never land after bytes are consumed but
     before the notification they decode to is enqueued.  Hence an aborted wait
     either consumed nothing (the notification is still on the socket for the next
     read) or fully enqueued it; the connection and decoder are never left
     half-consumed.  [backend_msg_sync] (not [backend_msg]) is essential here: a
     threaded decode would break this single-step atomicity. *)
  let rec wait_for_notification conn =
    match Queue.take_opt conn.notifications with
    | Some n -> Abbs_fc.return_ok n
    | None ->
        let open Abb.Future.Infix_monad in
        backend_msg_sync conn 0 conn.buf >>= fun ret -> wait_for_notification_frames conn ret

  and wait_for_notification_frames conn ret =
    let open Abb.Future.Infix_monad in
    match ret with
    | Error err -> fail conn (`Parse_error err)
    | Ok frames -> (
        let remaining = dispatch_notifications conn frames in
        destroy_on_pending_parse_error conn frames
        >>= fun () ->
        match Queue.take_opt conn.notifications with
        | Some n -> Abbs_fc.return_ok n
        | None -> (
            match remaining with
            | [] -> (
                Abbs_io_buffered.read conn.r ~buf:conn.buf ~pos:0 ~len:(Bytes.length conn.buf)
                >>= function
                | Ok 0 | Error `E_io | Error (`Unexpected _) -> fail conn `Disconnected
                | Ok n ->
                    backend_msg_sync conn n conn.buf
                    >>= fun ret -> wait_for_notification_frames conn ret)
            | fs -> (
                (* A notice or a reported GUC change answers nothing, so it is dropped and the wait
                   continues: [reset] would send a [Sync] this wait never asked for and fail the
                   caller with the frame it was handed. *)
                match CCList.filter (fun fr -> not (skip_or_report_frame conn fr)) fs with
                | [] -> wait_for_notification conn
                | fs -> reset conn >>= fun _ -> Abbs_fc.return_err (`Unmatching_frame fs))))
end

type frame_err =
  [ `Unmatching_frame of Pgsql_codec.Frame.Backend.t list
  | Io.err
  | `Disconnected
  ]
[@@deriving show]

type sql_parse_err =
  [ `Empty_variable_name
  | `Unclosed_quote of string
  | `Unknown_variable of string
  ]
[@@deriving show]

type err =
  [ `Pgsql_err of pgsql_err
  | frame_err
  | `Disconnected
  | `Bad_result of string option list
  | `Integrity_err of integrity_err
  | `Unique_violation_err of integrity_err
  | `Foreign_key_err of integrity_err
  | `Deadlock_detected of pgsql_err
  | `Lock_timeout of pgsql_err
  | `Statement_timeout
  | `Syntax_err of pgsql_err
  | sql_parse_err
  ]
[@@deriving show]

(* Declared apart from [err] because it carries one: a savepoint statement failing with a
   [savepoint_err] would make [err] recursive. *)
type savepoint_err =
  [ `Savepoint_not_in_tx
  | `Savepoint_stmt_err of err
  ]
[@@deriving show]

let binary_of_numeric z =
  let module Bv = Pgsql_codec.Binary_value.Encode in
  if Z.equal z Z.zero then (
    let buf = Bytes.create 8 in
    Bytes.fill buf 0 8 '\000';
    Bytes.to_string buf)
  else
    let sign = if Z.sign z < 0 then 0x4000 else 0x0000 in
    let abs_z = Z.abs z in
    let base = Z.of_int 10000 in
    let rec collect_digits z acc =
      if Z.equal z Z.zero then acc
      else
        let q, r = Z.div_rem z base in
        collect_digits q (Z.to_int r :: acc)
    in
    let digits = collect_digits abs_z [] in
    let ndigits = List.length digits in
    let weight = ndigits - 1 in
    let buf = Buffer.create (8 + (ndigits * 2)) in
    Buffer.add_string buf (Bv.int2 ndigits);
    Buffer.add_string buf (Bv.int2 weight);
    Buffer.add_string buf (Bv.int2 sign);
    Buffer.add_string buf (Bv.int2 0);
    List.iter (fun d -> Buffer.add_string buf (Bv.int2 d)) digits;
    Buffer.contents buf

module Typed_sql = struct
  module Var = struct
    module Oid = Pgsql_codec_type.Oid

    type 'a t = {
      name : string;
      oid : Pgsql_codec_type.Oid.t;
      oid_num : int;
      binary : bool;
      f : 'a -> string option list -> string option list;
    }

    type 'a v = string -> 'a t

    let make oid f name = { name; oid; f; oid_num = oid.Pgsql_codec_type.Oid.oid; binary = true }

    let make_text oid f name =
      { name; oid; f; oid_num = oid.Pgsql_codec_type.Oid.oid; binary = false }

    let make_array oid f name =
      { name; oid; f; oid_num = oid.Pgsql_codec_type.Oid.array_oid; binary = true }

    module Bv = Pgsql_codec.Binary_value.Encode

    let smallint = make Oid.int2 (fun n vs -> Some (Bv.int2 n) :: vs)
    let integer = make Oid.int4 (fun n vs -> Some (Bv.int4 n) :: vs)
    let bigint = make Oid.int8 (fun n vs -> Some (Bv.int8 n) :: vs)
    let decimal = make Oid.numeric (fun n vs -> Some (binary_of_numeric n) :: vs)
    let numeric = decimal
    let real = make Oid.float4 (fun n vs -> Some (Bv.float4 n) :: vs)
    let double = make Oid.float8 (fun n vs -> Some (Bv.float8 n) :: vs)
    let smallserial = smallint
    let serial = integer
    let bigserial = bigint
    let money = make Oid.money (fun n vs -> Some (Bv.int8 n) :: vs)
    let text = make Oid.text (fun s vs -> Some s :: vs)
    let varchar = make Oid.varchar (fun s vs -> Some s :: vs)
    let char = make Oid.char (fun s vs -> Some s :: vs)
    let bytea = make Oid.bytea (fun s vs -> Some s :: vs)
    let json = make Oid.json (fun v vs -> Some (Yojson.Safe.to_string v) :: vs)
    let jsonpath = make_text Oid.jsonpath (fun s vs -> Some s :: vs)
    let tsquery = make_text Oid.tsquery (fun s vs -> Some s :: vs)
    let uuid = make Oid.uuid (fun uuid vs -> Some (Uuidm.to_binary_string uuid) :: vs)
    let boolean = make Oid.bool (fun b vs -> Some (Bv.bool b) :: vs)
    let date = make_text Oid.date (fun s vs -> Some s :: vs)
    let time = make_text Oid.time (fun s vs -> Some s :: vs)
    let timetz = make_text Oid.timetz (fun s vs -> Some s :: vs)
    let timestamp = make_text Oid.timestamp (fun s vs -> Some s :: vs)
    let timestamptz = make_text Oid.timestamptz (fun s vs -> Some s :: vs)
    let ud t f = { t with f = (fun v vs -> t.f (f v) vs) }

    let option t =
      {
        t with
        f =
          (fun o vs ->
            match o with
            | None -> None :: vs
            | Some v -> t.f v vs);
      }

    (* An element type that is sent in binary gives the binary array format:
       a header, then a length and the raw bytes of each element. An element
       type that is sent as text ([make_text]) does not have a binary form that
       [f] can give. For such a type, the array is sent in the text format
       [{"a","b",NULL}]: each element is put in double quotes, and a backslash
       escapes each backslash and double quote in it (#2469). *)
    let array t =
      if t.binary then
        make_array
          t.oid
          (fun arr vs ->
            let module Bv = Pgsql_codec.Binary_value.Encode in
            let buf = Buffer.create 64 in
            Buffer.add_string buf (Bv.int4 1l);
            Buffer.add_string buf (Bv.int4 0l);
            Buffer.add_string buf (Bv.int4 (Int32.of_int t.oid_num));
            Buffer.add_string buf (Bv.int4 (Int32.of_int (List.length arr)));
            Buffer.add_string buf (Bv.int4 1l);
            List.iter
              (fun v ->
                match t.f v [] with
                | [ Some encoded ] ->
                    Buffer.add_string buf (Bv.int4 (Int32.of_int (String.length encoded)));
                    Buffer.add_string buf encoded
                | [ None ] -> Buffer.add_string buf (Bv.int4 (-1l))
                | _ -> assert false)
              arr;
            Some (Buffer.contents buf) :: vs)
          t.name
      else
        let quote s =
          let buf = Buffer.create (CCString.length s + 2) in
          Buffer.add_char buf '"';
          CCString.iter
            (fun c ->
              if c = '"' || c = '\\' then Buffer.add_char buf '\\';
              Buffer.add_char buf c)
            s;
          Buffer.add_char buf '"';
          Buffer.contents buf
        in
        {
          (make_array
             t.oid
             (fun arr vs ->
               let elems =
                 CCList.map
                   (fun v ->
                     match t.f v [] with
                     | [ Some s ] -> quote s
                     | [ None ] -> "NULL"
                     | _ -> assert false)
                   arr
               in
               Some ("{" ^ CCString.concat "," elems ^ "}") :: vs)
             t.name)
          with
          binary = false;
        }

    let str_array = array
  end

  (* We use text format for most return types rather than binary. Because
     pgsql_io does not control the SQL query, it is easy to specify the wrong
     Ret type for a column. With binary format, integer types are not robust to
     mismatches: a smallint and an integer have different binary encodings, so
     using the wrong Ret type causes runtime failures. With text format, parsing
     a text "42" works the same whether the column is smallint, integer, or
     bigint. We use binary format only for types where text parsing would lose
     information or be significantly less efficient (text, bytea, uuid). *)
  module Ret = struct
    module B = struct
      let text s = Some s
      let bytea s = Some s
      let uuid s = Uuidm.of_binary_string s
      let int s = Pgsql_codec.Binary_value.Decode.int2 s
      let int32 s = Pgsql_codec.Binary_value.Decode.int4 s
      let int64 s = Pgsql_codec.Binary_value.Decode.int8 s
      let float s = Pgsql_codec.Binary_value.Decode.float4 s
      let double s = Pgsql_codec.Binary_value.Decode.float8 s
      let bool s = Pgsql_codec.Binary_value.Decode.bool s
    end

    type 'a t = {
      binary : bool;
      f : string option list -> ('a * string option list) option;
    }

    let text_ret parse =
      {
        binary = false;
        f =
          (function
          | Some s :: rest -> CCOption.map (fun v -> (v, rest)) (parse s)
          | _ -> None);
      }

    let bin_ret parse =
      {
        binary = true;
        f =
          (function
          | Some s :: rest -> CCOption.map (fun v -> (v, rest)) (parse s)
          | _ -> None);
      }

    let u t f =
      {
        binary = t.binary;
        f =
          (fun xs ->
            match t.f xs with
            | Some (v, rest) -> (
                match f v with
                | Some v' -> Some (v', rest)
                | None -> None)
            | None -> None);
      }

    let smallint = text_ret (fun s -> CCOption.wrap int_of_string s)
    let integer = text_ret (fun s -> Int32.of_string_opt s)
    let bigint = text_ret (fun s -> Int64.of_string_opt s)

    let decimal =
      text_ret (fun s ->
          match CCOption.wrap Z.of_string s with
          | Some z -> Some z
          | None -> None)

    let numeric = decimal
    let real = text_ret (fun s -> float_of_string_opt s)
    let double = text_ret (fun s -> float_of_string_opt s)
    let smallserial = smallint
    let serial = integer
    let bigserial = bigint
    let money = text_ret (fun s -> Int64.of_string_opt s)
    let text = bin_ret B.text
    let varchar = text_ret (fun s -> Some s)
    let char = text_ret (fun s -> Some s)
    let bytea = bin_ret B.bytea
    let json = text_ret (fun s -> CCOption.wrap Yojson.Safe.from_string s)
    let jsonb = text_ret (fun s -> CCOption.wrap Yojson.Safe.from_string s)
    let uuid = bin_ret B.uuid

    let boolean =
      text_ret (fun s ->
          match s with
          | "t" -> Some true
          | "f" -> Some false
          | _ -> None)

    let smallint_b = bin_ret B.int
    let integer_b = bin_ret B.int32
    let bigint_b = bin_ret B.int64
    let real_b = bin_ret B.float
    let double_b = bin_ret B.double
    let smallserial_b = smallint_b
    let serial_b = integer_b
    let bigserial_b = bigint_b
    let money_b = bigint_b
    let boolean_b = bin_ret B.bool
    let varchar_b = bin_ret B.text
    let char_b = bin_ret B.text
    let ud f = { binary = false; f = (fun xs -> f xs) }

    let ud' f =
      {
        binary = false;
        f =
          (function
          | Some s :: rest -> CCOption.map (fun v -> (v, rest)) (f s)
          | _ -> None);
      }

    let option t =
      {
        binary = t.binary;
        f =
          (function
          | None :: xs -> Some (None, xs)
          | xs -> (
              match t.f xs with
              | Some (v, xs) -> Some (Some v, xs)
              | None -> None));
      }

    let debug f t =
      {
        binary = t.binary;
        f =
          (fun v ->
            f v;
            t.f v);
      }
  end

  type ('q, 'qr, 'p, 'pr) t =
    | Sql : ('qr, 'qr, 'pr, 'pr) t
    | Const : (('q, 'qr, 'p, 'pr) t * string) -> ('q, 'qr, 'p, 'pr) t
    | Variable : (('q, 'a -> 'qr, 'p, 'pr) t * 'a Var.t) -> ('q, 'qr, 'p, 'pr) t
    | Ret : (('q, 'qr, 'p, 'a -> 'pr) t * 'a Ret.t) -> ('q, 'qr, 'p, 'pr) t

  let sql = Sql
  let ( /^ ) t s = Const (t, s)
  let ( /% ) t v = Variable (t, v)
  let ( // ) t r = Ret (t, r)

  let rec concat : type q qr p pr qr' pr'.
      (q, qr, p, pr) t -> (qr, qr', pr, pr') t -> (q, qr', p, pr') t =
   fun t1 t2 ->
    match t2 with
    | Sql -> t1
    | Ret (t, r) -> Ret (concat t1 t, r)
    | Const (t, s) -> Const (concat t1 t, s)
    | Variable (t, v) -> Variable (concat t1 t, v)

  let ( /^^ ) t1 t2 = concat t1 t2

  let rec kbind' : type q qr p pr. (string option list -> qr) -> (q, qr, p, pr) t -> q =
   fun k t ->
    match t with
    | Sql -> k []
    | Ret (t, _) -> kbind' k t
    | Const (t, _s) -> kbind' k t
    | Variable (t, v) ->
        kbind'
          (fun vs v' ->
            let ret = v.Var.f v' vs in
            k ret)
          t

  let kbind : type q qr p pr. (string option list -> qr) -> (q, qr, p, pr) t -> q =
   fun f t -> kbind' (fun vs -> f (List.rev vs)) t

  let rec extract_variables : type q qr p pr. (q, qr, p, pr) t -> string list = function
    | Sql -> []
    | Ret (t, _) -> extract_variables t
    | Variable (t, v) -> v.Var.name :: extract_variables t
    | Const (t, _s) -> extract_variables t

  let rec to_query' : type q qr p pr. (q, qr, p, pr) t -> string = function
    | Sql -> ""
    | Ret (t, _) -> to_query' t
    | Variable (t, _) -> to_query' t
    | Const (t, s) ->
        let str = to_query' t in
        if str <> "" then str ^ " " ^ s else s

  let read_variable_name str idx len =
    let rec rvn' idx =
      if idx < len then
        match str.[idx] with
        | ('_' | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9') as ch -> ch :: rvn' (idx + 1)
        | _ -> []
      else []
    in
    match rvn' idx with
    | [] -> Error `Empty_variable_name
    | name -> Ok (CCString.of_list name)

  let rec replace_variables vars query buf idx len =
    if idx < len then (
      match query.[idx] with
      | ('"' | '\'') as ch ->
          Buffer.add_char buf ch;
          consume_until ch vars query buf (idx + 1) len
      | '\\' ->
          Buffer.add_char buf query.[idx + 1];
          replace_variables vars query buf (idx + 2) len
      | '$' when idx + 1 < len && query.[idx + 1] = '$' ->
          (* Variables start with $ but $$ unchanged, since it is used in
             postgresql for dollar-quoted string delims *)
          Buffer.add_string buf "$$";
          replace_variables vars query buf (idx + 2) len
      | '$' -> replace_variable_name vars query buf (idx + 1) len
      | ch ->
          Buffer.add_char buf ch;
          replace_variables vars query buf (idx + 1) len)
    else Ok (Buffer.contents buf)

  and consume_until chr vars query buf idx len =
    if idx < len then (
      match query.[idx] with
      | '\\' ->
          Buffer.add_char buf '\\';
          Buffer.add_char buf query.[idx + 1];
          consume_until chr vars query buf (idx + 2) len
      | ch when ch = chr ->
          Buffer.add_char buf ch;
          replace_variables vars query buf (idx + 1) len
      | ch ->
          Buffer.add_char buf ch;
          consume_until chr vars query buf (idx + 1) len)
    else Error (`Unclosed_quote (Buffer.contents buf))

  and replace_variable_name vars query buf idx len =
    let open CCResult.Infix in
    read_variable_name query idx len
    >>= fun name ->
    match CCArray.find_idx (CCString.equal name) vars with
    | Some (var_idx, _) ->
        Buffer.add_string buf ("$" ^ CCInt.to_string (var_idx + 1));
        replace_variables vars query buf (idx + CCString.length name) len
    | None -> Error (`Unknown_variable name)

  let to_query t =
    let query =
      to_query' t
      |> CCString.split_on_char '\n'
      |> CCList.filter (fun line -> not (CCString.prefix ~pre:"--" (CCString.trim line)))
      |> CCString.concat "\n"
    in
    let variables = CCArray.of_list (CCList.rev (extract_variables t)) in
    replace_variables
      variables
      query
      (Buffer.create (CCString.length query))
      0
      (CCString.length query)

  let rec to_data_type_list' : type q qr p pr. (q, qr, p, pr) t -> int32 list = function
    | Sql -> []
    | Ret (t, _) -> to_data_type_list' t
    | Variable (t, v) -> Int32.of_int v.Var.oid_num :: to_data_type_list' t
    | Const (t, _s) -> to_data_type_list' t

  let to_data_type_list t = List.rev (to_data_type_list' t)

  let rec to_format_codes' : type q qr p pr. (q, qr, p, pr) t -> bool list = function
    | Sql -> []
    | Ret (t, _) -> to_format_codes' t
    | Variable (t, v) -> v.Var.binary :: to_format_codes' t
    | Const (t, _) -> to_format_codes' t

  let to_format_codes t = List.rev (to_format_codes' t)

  let rec to_result_format_codes' : type q qr p pr. (q, qr, p, pr) t -> bool list = function
    | Sql -> []
    | Ret (t, r) -> r.Ret.binary :: to_result_format_codes' t
    | Variable (t, _) -> to_result_format_codes' t
    | Const (t, _) -> to_result_format_codes' t

  let to_result_format_codes t = List.rev (to_result_format_codes' t)
end

module Row_func = struct
  module F = struct
    type ('f, 'r) t =
      | Sql : ('r, 'r) t
      | Ret : (('f, 'a -> 'r) t * 'a Typed_sql.Ret.t) -> ('f, 'r) t

    let rec t_of_sql : type q qr f r. (q, qr, f, r) Typed_sql.t -> (f, r) t = function
      | Typed_sql.Sql -> Sql
      | Typed_sql.Ret (t, r) -> Ret (t_of_sql t, r)
      | Typed_sql.Const (t, _) -> t_of_sql t
      | Typed_sql.Variable (t, _) -> t_of_sql t

    let rec kbind' : type f r. f -> string option list -> (f, r) t -> r option =
     fun f vs t ->
      match t with
      | Sql when vs = [] -> Some f
      | Sql -> None
      | Ret (t', r) ->
          let open CCOption.Infix in
          r.Typed_sql.Ret.f vs >>= fun (v, vs') -> kbind' f vs' t' >>= fun f' -> Some (f' v)

    let kbind f data t = kbind' f (List.rev data) t
  end

  type ('f, 'fr, 'acc, 'r) t = {
    func : ('f, 'fr) F.t;
    f : 'acc -> 'f;
    post_f : 'acc -> 'fr -> 'acc;
    init : 'acc;
    fin : 'acc -> 'r;
  }

  let make sql ~init ~f ~post_f ~fin =
    let func = F.t_of_sql sql in
    { func; f; init; post_f; fin }

  let ignore sql = make sql ~init:() ~f:(fun () -> ()) ~post_f:(fun () () -> ()) ~fin:(fun () -> ())
  let fold sql ~init ~f = make sql ~init ~f ~post_f:(fun _ acc -> acc) ~fin:(fun v -> v)
  let map sql ~f = make sql ~init:[] ~f:(fun _ -> f) ~post_f:(fun acc fr -> fr :: acc) ~fin:List.rev
end

module Cursor = struct
  type conn = t

  type ('p, 'pr, 'acc, 'qr) t = {
    conn : conn;
    row_func : ('p, 'pr, 'acc, 'qr) Row_func.t;
    portal : string;
  }

  let make conn row_func portal = { conn; row_func; portal }

  let rec consume_exec conn row_func st =
    let open Abbs_fc.Infix_result_monad in
    Io.wait_for_frames conn >>= fun frames -> consume_exec_frames conn row_func st frames

  and consume_exec_frames conn row_func st = function
    | [] -> consume_exec conn row_func st
    | Pgsql_codec.Frame.Backend.CommandComplete _ :: fs -> consume_exec_end conn row_func st fs
    | Pgsql_codec.Frame.Backend.DataRow _ :: _ as fs ->
        let open Abb.Future.Infix_monad in
        Io.reset conn >>= fun _ -> Abbs_fc.return_err (`Unmatching_frame fs)
    | Pgsql_codec.Frame.Backend.ErrorResponse { msgs } :: _ as fs ->
        let open Abb.Future.Infix_monad in
        Io.error_response conn fs >>= fun _ -> Abbs_fc.return_err (Io.handle_err_frame msgs)
    | frame :: fs when Io.skip_or_report_frame conn frame -> consume_exec_frames conn row_func st fs
    | fs ->
        let open Abb.Future.Infix_monad in
        Io.reset conn >>= fun _ -> Abbs_fc.return_err (`Unmatching_frame fs)

  and consume_exec_end conn row_func st = function
    | [] ->
        let open Abbs_fc.Infix_result_monad in
        Io.wait_for_frames conn >>= fun frames -> consume_exec_end conn row_func st frames
    | [ Pgsql_codec.Frame.Backend.ReadyForQuery _ ] -> Abbs_fc.return_ok (row_func.Row_func.fin st)
    | Pgsql_codec.Frame.Backend.ErrorResponse { msgs } :: _ as fs ->
        let open Abb.Future.Infix_monad in
        Io.error_response conn fs >>= fun _ -> Abbs_fc.return_err (Io.handle_err_frame msgs)
    (* A frame that answers nothing follows the [CommandComplete], so the tail carries two frames
       and the singleton arm above cannot match it. *)
    | frame :: fs when Io.skip_or_report_frame conn frame -> consume_exec_end conn row_func st fs
    | fs ->
        let open Abb.Future.Infix_monad in
        Io.reset conn >>= fun _ -> Abbs_fc.return_err (`Unmatching_frame fs)

  (* Consume the response to an already-sent Execute (+ its preceding frames).
     The frames for the portal must already be flushed; this only reads. *)
  let consume_execute t =
    let open Abbs_fc.Infix_result_monad in
    Io.consume_matching t.conn (consume_expected_frames t.conn)
    >>= fun fs ->
    let st = t.row_func.Row_func.init in
    (consume_exec_frames t.conn t.row_func st fs
      : (unit, err) result Abb.Future.t
      :> (unit, [> err ]) result Abb.Future.t)

  let execute t =
    let open Abbs_fc.Infix_result_monad in
    Io.send_frames
      t.conn
      Pgsql_codec.Frame.Frontend.[ Execute { portal = t.portal; max_rows = Int32.zero }; Sync ]
    >>= fun () -> consume_execute t

  let rec consume_fetch conn row_func st =
    let open Abbs_fc.Infix_result_monad in
    Io.wait_for_frames conn >>= fun frames -> consume_fetch_frames conn row_func st frames

  and consume_fetch_frames conn row_func st = function
    | [] -> consume_fetch conn row_func st
    | Pgsql_codec.Frame.Backend.CommandComplete _ :: fs -> consume_fetch_end conn row_func st fs
    | Pgsql_codec.Frame.Backend.DataRow { data } :: fs ->
        consume_fetch_process_frame conn row_func st fs data
    | Pgsql_codec.Frame.Backend.ErrorResponse { msgs } :: _ as fs ->
        let open Abb.Future.Infix_monad in
        Io.error_response conn fs >>= fun _ -> Abbs_fc.return_err (Io.handle_err_frame msgs)
    | frame :: fs when Io.skip_or_report_frame conn frame ->
        consume_fetch_frames conn row_func st fs
    | fs ->
        let open Abb.Future.Infix_monad in
        Io.reset conn >>= fun _ -> Abbs_fc.return_err (`Unmatching_frame fs)

  and consume_fetch_process_frame conn row_func st fs data =
    let open Abb.Future.Infix_monad in
    (* A row decode failure (None) OR a raising row function (e.g. one that uses
       get_or_failwith / get_exn) must NOT abandon the rest of the response: the
       remaining DataRows + CommandComplete + ReadyForQuery would be left on the
       wire, desyncing the next operation and leaving the connection idle in an
       open transaction.  So drain to ReadyForQuery first, then surface the
       failure.  Note: run_db's serializer propagates a raised exception but does
       NOT clean up the connection, so cleaning up here is the only safe place. *)
    match
      try `Ok (Row_func.F.kbind (row_func.Row_func.f st) data row_func.Row_func.func)
      with exn -> `Exn (exn, Printexc.get_raw_backtrace ())
    with
    | `Ok (Some fr) -> consume_fetch_frames conn row_func (row_func.Row_func.post_f st fr) fs
    | `Ok None -> drain_fetch_response conn fs >>= fun () -> Abbs_fc.return_err (`Bad_result data)
    | `Exn (exn, bt) ->
        drain_fetch_response conn fs >>= fun () -> Printexc.raise_with_backtrace exn bt

  (* Consume and discard frames up to (and including) the next ReadyForQuery,
     WITHOUT sending a Sync (the fetch's own Sync is already outstanding, so its
     ReadyForQuery is already on its way).  Best effort: a read error just ends
     the drain. *)
  and drain_fetch_response conn fs =
    let open Abb.Future.Infix_monad in
    Io.consume_until ~fs conn (function
      | Pgsql_codec.Frame.Backend.ReadyForQuery _ -> true
      | _ -> false)
    >>= fun _ -> Abb.Future.return ()

  and consume_fetch_end conn row_func st = function
    | [] ->
        let open Abbs_fc.Infix_result_monad in
        Io.wait_for_frames conn >>= fun frames -> consume_fetch_end conn row_func st frames
    | [ Pgsql_codec.Frame.Backend.ReadyForQuery _ ] -> Abbs_fc.return_ok (row_func.Row_func.fin st)
    | Pgsql_codec.Frame.Backend.ErrorResponse { msgs } :: _ as fs ->
        let open Abb.Future.Infix_monad in
        Io.error_response conn fs >>= fun _ -> Abbs_fc.return_err (Io.handle_err_frame msgs)
    (* A frame that answers nothing follows the [CommandComplete], so the tail carries two frames
       and the singleton arm above cannot match it. *)
    | frame :: fs when Io.skip_or_report_frame conn frame -> consume_fetch_end conn row_func st fs
    | fs ->
        let open Abb.Future.Infix_monad in
        Io.reset conn >>= fun _ -> Abbs_fc.return_err (`Unmatching_frame fs)

  (* Consume the response to an already-sent Execute (+ its preceding frames),
     processing returned rows. *)
  let consume_fetch t =
    let open Abbs_fc.Infix_result_monad in
    Io.consume_matching t.conn (consume_expected_frames t.conn)
    >>= fun fs ->
    let st = t.row_func.Row_func.init in
    (consume_fetch_frames t.conn t.row_func st fs
      : ('a list, err) result Abb.Future.t
      :> ('a list, [> err ]) result Abb.Future.t)

  let fetch ?(n = 0) t =
    let open Abbs_fc.Infix_result_monad in
    Io.send_frames
      t.conn
      Pgsql_codec.Frame.Frontend.[ Execute { portal = t.portal; max_rows = Int32.of_int n }; Sync ]
    >>= fun () -> consume_fetch t

  let destroy t =
    let open Abbs_fc.Infix_result_monad in
    Io.send_frames t.conn Pgsql_codec.Frame.Frontend.[ Close { typ = 'P'; name = t.portal }; Sync ]
    >>= fun () ->
    add_expected_frames
      t.conn
      Pgsql_codec.Frame.Backend.
        [
          equal CloseComplete;
          (function
          | ReadyForQuery _ -> true
          | _ -> false);
        ];
    Io.consume_matching t.conn (consume_expected_frames t.conn) >>| fun _ -> ()

  let with_cursor t ~f =
    Abbs_fc.with_finally (fun () -> f t) ~finally:(fun () -> Abbs_fc.ignore (destroy t))
end

module Prepared_stmt = struct
  type conn = t

  type ('q, 'qr, 'p, 'pr) t = {
    conn : conn;
    sql : ('q, 'qr, 'p, 'pr) Typed_sql.t;
    id : string;
  }

  (* Create *)
  let create conn sql =
    let open Abbs_fc.Infix_result_monad in
    let stmt = gen_unique_id conn "s" in
    Abb.Future.return (Typed_sql.to_query sql)
    >>= fun query ->
    let frame =
      Pgsql_codec.Frame.Frontend.(
        Parse { stmt; query; data_types = Typed_sql.to_data_type_list sql })
    in
    Io.send_frame conn frame
    >>| fun () ->
    add_expected_frame conn Pgsql_codec.Frame.Backend.(equal ParseComplete);
    { conn; sql; id = stmt }

  let bind t rf =
    Typed_sql.kbind
      (fun vs ->
        let open Abbs_fc.Infix_result_monad in
        let portal = gen_unique_id t.conn "p" in
        let bind_frame =
          Pgsql_codec.Frame.Frontend.(
            Bind
              {
                portal;
                stmt = t.id;
                format_codes = Typed_sql.to_format_codes t.sql;
                values = vs;
                result_format_codes = Typed_sql.to_result_format_codes t.sql;
              })
        in
        Io.send_frame t.conn bind_frame
        >>| fun () ->
        add_expected_frame t.conn Pgsql_codec.Frame.Backend.(equal BindComplete);
        Cursor.make t.conn rf portal)
      t.sql

  let destroy t =
    let open Abbs_fc.Infix_result_monad in
    Io.send_frames t.conn Pgsql_codec.Frame.Frontend.[ Close { typ = 'S'; name = t.id }; Sync ]
    >>= fun () ->
    add_expected_frames
      t.conn
      Pgsql_codec.Frame.Backend.
        [
          equal CloseComplete;
          (function
          | ReadyForQuery _ -> true
          | _ -> false);
        ];
    Io.consume_matching t.conn (consume_expected_frames t.conn) >>| fun _ -> ()

  (* A server-side prepared statement that no longer exists (26000, e.g. dropped
     by a rolled-back transaction) or whose cached plan is stale after DDL
     (0A000) means our cached name is no longer usable. *)
  let is_stale_stmt = function
    | `Pgsql_err { code; _ } -> CCString.equal code "26000" || CCString.equal code "0A000"
    | _ -> false

  (* On a cache hit only Bind/Execute/Sync are sent, so a single BindComplete is
     expected; on a miss the prepended Parse also yields a ParseComplete. *)
  let add_expected_run_frames conn ~cached =
    match cached with
    | Some _ -> add_expected_frame conn Pgsql_codec.Frame.Backend.(equal BindComplete)
    | None ->
        add_expected_frames
          conn
          Pgsql_codec.Frame.Backend.[ equal ParseComplete; equal BindComplete ]

  (* After a successful run remember a freshly parsed statement so later queries
     can reuse it; a cache hit is already stored. *)
  let cache_run_stmt conn ~cached query stmt =
    match cached with
    | None -> stmt_cache_add conn query stmt
    | Some _ -> ()

  (* Run a one-shot query through the connection's prepared-statement cache.  On
     a cache hit only Bind/Execute/Sync are sent (reusing the server-side
     statement and its plan); on a miss a Parse is prepended and the name is
     cached after a successful execution.  The statement is intentionally NOT
     closed so it can be reused, and the unnamed portal (auto-closed at Sync /
     end of transaction) avoids a portal Close.  On a stale-statement error the
     entry is evicted and, when not inside a transaction, the query is retried
     once with a fresh Parse. *)
  let rec run_cached conn sql vs ~row_func ~consume ~force_fresh =
    let open Abbs_fc.Infix_result_monad in
    Abb.Future.return (Typed_sql.to_query sql)
    >>= fun query ->
    let cached = if force_fresh then None else stmt_cache_find conn query in
    let stmt =
      match cached with
      | Some s -> s
      | None -> gen_unique_id conn "s"
    in
    let portal = "" in
    let bind_frame =
      Pgsql_codec.Frame.Frontend.(
        Bind
          {
            portal;
            stmt;
            format_codes = Typed_sql.to_format_codes sql;
            values = vs;
            result_format_codes = Typed_sql.to_result_format_codes sql;
          })
    in
    let exec_frame = Pgsql_codec.Frame.Frontend.(Execute { portal; max_rows = Int32.zero }) in
    let frames =
      match cached with
      | Some _ -> Pgsql_codec.Frame.Frontend.[ bind_frame; exec_frame; Sync ]
      | None ->
          Pgsql_codec.Frame.Frontend.(
            Parse { stmt; query; data_types = Typed_sql.to_data_type_list sql }
            :: [ bind_frame; exec_frame; Sync ])
    in
    Io.send_frames conn frames
    >>= fun () ->
    add_expected_run_frames conn ~cached;
    let cursor = Cursor.make conn row_func portal in
    let open Abb.Future.Infix_monad in
    consume cursor
    >>= function
    | Ok _ as ok ->
        cache_run_stmt conn ~cached query stmt;
        Abb.Future.return ok
    | Error e when Option.is_some cached && is_stale_stmt e ->
        stmt_cache_remove conn query;
        if conn.in_tx then Abbs_fc.return_err e
        else run_cached conn sql vs ~row_func ~consume ~force_fresh:true
    | Error _ as err -> Abb.Future.return err

  let execute conn sql =
    Typed_sql.kbind
      (fun vs ->
        if Atomic.compare_and_set conn.busy false true then
          Abbs_fc.with_finally
            (fun () ->
              run_cached
                conn
                sql
                vs
                ~row_func:(Row_func.ignore sql)
                ~consume:Cursor.consume_execute
                ~force_fresh:false)
            ~finally:(fun () ->
              Atomic.set conn.busy false;
              Abb.Future.return ())
        else raise (Failure ("SQL connection busy: " ^ CCResult.get_exn @@ Typed_sql.to_query sql)))
      sql

  let bind_execute t =
    Typed_sql.kbind
      (fun vs ->
        let open Abbs_fc.Infix_result_monad in
        let portal = gen_unique_id t.conn "p" in
        let bind_frame =
          Pgsql_codec.Frame.Frontend.(
            Bind
              {
                portal;
                stmt = t.id;
                format_codes = Typed_sql.to_format_codes t.sql;
                values = vs;
                result_format_codes = Typed_sql.to_result_format_codes t.sql;
              })
        in
        Io.send_frame t.conn bind_frame
        >>= fun () ->
        add_expected_frame t.conn Pgsql_codec.Frame.Backend.(equal BindComplete);
        let cursor = Cursor.make t.conn (Row_func.ignore t.sql) portal in
        Cursor.execute cursor)
      t.sql

  let fetch conn sql ~f =
    Typed_sql.kbind
      (fun vs ->
        if Atomic.compare_and_set conn.busy false true then
          Abbs_fc.with_finally
            (fun () ->
              run_cached
                conn
                sql
                vs
                ~row_func:(Row_func.map sql ~f)
                ~consume:Cursor.consume_fetch
                ~force_fresh:false)
            ~finally:(fun () ->
              Atomic.set conn.busy false;
              Abb.Future.return ())
        else raise (Failure ("SQL connection busy: " ^ CCResult.get_exn @@ Typed_sql.to_query sql)))
      sql

  let kbind :
      conn ->
      ('q, ('ret, [> err ]) result Abb.Future.t, 'p, 'pr) Typed_sql.t ->
      ('p, 'pr, 'acc, 'r) Row_func.t ->
      (('p, 'pr, 'acc, 'r) Cursor.t -> ('ret, [> err ]) result Abb.Future.t) ->
      'q =
   fun conn sql rf f ->
    Typed_sql.kbind
      (fun vs ->
        let open Abbs_fc.Infix_result_monad in
        create conn sql
        >>= fun stmt ->
        Abbs_fc.with_finally
          (fun () ->
            let portal = gen_unique_id conn "p" in
            let bind_frame =
              Pgsql_codec.Frame.Frontend.(
                Bind
                  {
                    portal;
                    stmt = stmt.id;
                    format_codes = Typed_sql.to_format_codes sql;
                    values = vs;
                    result_format_codes = Typed_sql.to_result_format_codes sql;
                  })
            in
            Io.send_frame conn bind_frame
            >>= fun () ->
            add_expected_frame conn Pgsql_codec.Frame.Backend.(equal BindComplete);
            let cursor = Cursor.make conn rf portal in
            f cursor)
          ~finally:(fun () -> Abbs_fc.ignore (destroy stmt)))
      sql
end

module Auth_scram = struct
  type auth_mechanism =
    | SCRAM_SHA256
    | SCRAM_SHA256_PLUS (* Placeholder for future channel-binding support; never constructed yet. *)
  [@@warning "-37"]

  (* SCRAM protocol intermediate values. Some fields are populated for completeness
     but not yet read because the channel-binding flow is unimplemented (see
     SCRAM_SHA256_PLUS above). *)
  type client_first = {
    channel_binding : string option;
    user : string;
    passwd : string;
    nonce : string;
    message : string;
  }
  [@@warning "-69"]

  type server_first = {
    nonce : string;
    salt : string;
    iter : int;
    message : string;
  }
  [@@warning "-69"]

  type client_final = {
    server_key : string;
    auth_message : string;
    message : string;
  }
  [@@warning "-69"]

  (* Notation and function naming come from RFC 5802, to avoid
     messing up the implementation:
        https://www.rfc-editor.org/rfc/rfc5802#section-2.2 *)
  let hmac key msg =
    let hash = Cryptokit.MAC.hmac_sha256 key in
    Cryptokit.hash_string hash msg

  let h hf msg = Cryptokit.hash_string hf msg

  let hi str salt iter =
    let ui = hmac str (salt ^ "\x00\x00\x00\x01") in
    let u = Bytes.of_string ui in
    let rec loop it ui =
      match it with
      | 0 -> String.of_bytes u
      | _k ->
          let ui = hmac str ui in
          Cryptokit.xor_string ui 0 u 0 (Bytes.length u);
          loop (it - 1) ui
    in
    loop (iter - 1) ui

  (* The next functions are an implementation of
        https://www.rfc-editor.org/rfc/rfc5802#page-7 *)
  let salt_passwd passwd server_first = hi passwd server_first.salt server_first.iter

  let auth_message client_first_message_bare server_first_message client_final_message_without_proof
      =
    (* client_first_message_bare = n=$USER,r=$CLIENT_NONCE
       server_first_message = r=$NONCE,s=$SALT,i=$ITER
       client_final_message_without_proof = c=$CHANNEL_BINDING,r=$NONCE *)
    Printf.sprintf
      "%s,%s,%s"
      client_first_message_bare
      server_first_message
      client_final_message_without_proof

  let client_key salted_passwd = hmac salted_passwd "Client Key"
  let server_key salted_passwd = hmac salted_passwd "Server Key"

  let server_signature server_key auth_message =
    hmac server_key auth_message |> Base64.encode_string

  let stored_key client_key =
    let hash = Cryptokit.Hash.sha256 () in
    h hash client_key

  let client_proof client_key client_signature =
    let result = Bytes.of_string client_signature in
    Cryptokit.xor_string client_key 0 result 0 (Bytes.length result);
    result |> String.of_bytes |> Base64.encode_string

  (* SCRAM Steps

     Check RFCs 5802 or 7677 to get a better idea on each 
     exchange format.

     https://www.rfc-editor.org/rfc/rfc5802#section-5
     https://www.rfc-editor.org/rfc/rfc7677.html#section-3 *)
  let client_first auth_mechanism user passwd =
    let nonce_len = 16 in
    let random_data = CCString.init nonce_len (fun _ -> Char.chr @@ Random.int 256) in
    let nonce = Base64.encode_string random_data in
    let channel_binding =
      match auth_mechanism with
      | SCRAM_SHA256 -> None
      | SCRAM_SHA256_PLUS -> Some "p=tls-server-end-point"
    in
    let prefix = CCOption.value channel_binding ~default:"n" in
    let message = Printf.sprintf "%s,,n=%s,r=%s" prefix user nonce in
    let client_request = { channel_binding; nonce; user; passwd; message } in
    (client_request, message)

  let parse_server_reply message =
    (* The first server response looks like this:
        |----------nonce-----------|
      r=<client_nonce><server_nonce>,s=<salt>,i=<iter> *)
    let fields = CCString.split ~by:"," message in
    let prefixes = [ "r="; "s="; "i=" ] in
    let remove_prefix prefix item =
      if CCString.prefix ~pre:prefix item then Some (CCString.drop (String.length prefix) item)
      else None
    in
    let extract prefixes fields =
      match List.map2 remove_prefix prefixes fields with
      | [ Some n; Some s; Some i ] ->
          let salt = Base64.decode_exn s in
          let iter = int_of_string i in
          Some (n, salt, iter)
      | _ -> None
    in
    match extract prefixes fields with
    | Some (nonce, salt, iter) -> Some { nonce; salt; iter; message }
    | _ -> None

  let client_final client_first server_first =
    let salted_password = salt_passwd client_first.passwd server_first in
    let client_first_message_bare =
      Printf.sprintf "n=%s,r=%s" client_first.user client_first.nonce
    in
    let client_final_without_proof = Printf.sprintf "c=biws,r=%s" server_first.nonce in
    let auth_message =
      auth_message client_first_message_bare server_first.message client_final_without_proof
    in
    let client_key = client_key salted_password in
    let server_key = server_key salted_password in
    let stored_key = stored_key client_key in
    let client_signature = hmac stored_key auth_message in
    let proof = client_proof client_key client_signature in
    let message = Printf.sprintf "%s,p=%s" client_final_without_proof proof in
    let record = { server_key; auth_message; message } in
    (record, message)

  let verify_server_final client_final server_final =
    let is_verifier = CCString.chop_prefix ~pre:"v=" server_final in
    let is_error = CCString.chop_prefix ~pre:"e=" server_final in
    match (is_verifier, is_error) with
    | Some signature_from_server, _ ->
        let signature_from_client =
          server_signature client_final.server_key client_final.auth_message
        in
        (* If both match then it's proof that the server has access to the
           client's key *)
        if signature_from_client = signature_from_server then Ok ()
        else Error "Invalid server signature"
    | _, Some error_reason -> Error error_reason
    | _ -> Error "Unsuported final server message format for AuthenticationSASLFinal"
end

type create_err =
  [ `Unexpected of (exn[@printer fun fmt v -> fprintf fmt "%s" (Printexc.to_string v)])
  | `Connection_failed
  | `Connect_missing_password_err
  | `Tls_negotiate_err of Abb_tls.err
  | `Tls_required_but_denied_err
  | `Tls_unexpected_response of int * string
  | `Unsupported_auth_gss_err
  | `Unsupported_auth_sasl_err
  | `Unsupported_auth_scm_credential_err
  | `Unsupported_auth_sspi_err
  | frame_err
  ]
[@@deriving show]

(* Disable Nagle's algorithm.  The extended-query protocol sends several small
   frames (Parse/Bind/Execute/Sync) per query; with Nagle on, these small writes
   interact badly with delayed ACKs and stall ~40ms each. *)
let set_tcp_nodelay ~host tcp =
  match Abb.Socket.Tcp.nodelay tcp true with
  | Ok () -> ()
  | Error _ -> Logs.warn (fun m -> m "Failed to set TCP_NODELAY on connection to %s" host)

let rec create_sm
    ?tls_config
    ?passwd
    ~notice_response
    ~buf_size_threshold
    ~host
    ~port
    ~user
    database =
  let open Abbs_fc.Infix_result_monad in
  Logs.info (fun m -> m "Connecting to %s" host);
  Abbs_happy_eyeballs.connect host [ port ]
  >>= fun (_, tcp) ->
  set_tcp_nodelay ~host tcp;
  match tls_config with
  | None ->
      let r, w = Abbs_io_buffered.Of.of_tcp_socket ~size:buf_size tcp in
      Logs.info (fun m -> m "Initiating clear text protocol");
      create_sm_perform_login r w ?passwd ~notice_response ~buf_size_threshold ~user database
  | Some (`Require tls_config) ->
      Logs.info (fun m -> m "Requiring encrypted protocol");
      create_sm_ssl_conn
        ?passwd
        ~buf_size_threshold
        ~required:true
        ~notice_response
        ~host
        ~port
        ~user
        tls_config
        tcp
        database
  | Some (`Prefer tls_config) ->
      Logs.info (fun m -> m "Preferring encrypted protocol");
      create_sm_ssl_conn
        ?passwd
        ~buf_size_threshold
        ~required:false
        ~notice_response
        ~host
        ~port
        ~user
        tls_config
        tcp
        database

and create_sm_ssl_conn
    ?passwd
    ~buf_size_threshold
    ~required
    ~notice_response
    ~host
    ~port:_
    ~user
    tls_config
    tcp
    database =
  let open Abbs_fc.Infix_result_monad in
  let buf = Buffer.create 5 in
  let bytes = Io.encode_frame buf Pgsql_codec.Frame.Frontend.SSLRequest in
  let r, w = Abbs_io_buffered.Of.of_tcp_socket ~size:buf_size tcp in
  Abbs_io_buffered.write w ~bufs:[ Io.write_buf bytes ]
  >>= fun _ ->
  Abbs_io_buffered.flushed w
  >>= fun () ->
  let bytes = Bytes.create 5 in
  Abbs_io_buffered.read r ~buf:bytes ~pos:0 ~len:(Bytes.length bytes)
  >>= function
  | n when n = 1 && Bytes.get bytes 0 = 'S' -> (
      Logs.info (fun m -> m "Secure connection state machine initiated");
      match Abbs_tls.client_tcp ~size:buf_size tcp tls_config host with
      | Ok (r, w) ->
          create_sm_perform_login r w ?passwd ~notice_response ~buf_size_threshold ~user database
      | Error (#Abb_tls.err as err) -> Abbs_fc.return_err (`Tls_negotiate_err err))
  | n when n = 1 && Bytes.get bytes 0 = 'N' && not required ->
      Logs.info (fun m -> m "Clear text connection state machine initiated");
      create_sm_perform_login r w ?passwd ~notice_response ~buf_size_threshold ~user database
  | n when n = 1 && Bytes.get bytes 0 = 'N' && required ->
      Logs.info (fun m -> m "Secure connection denied");
      Abbs_fc.return_err `Tls_required_but_denied_err
  | n ->
      Logs.info (fun m -> m "Create connection unexpected response");
      Abbs_fc.return_err (`Tls_unexpected_response (n, Bytes.sub_string bytes 0 n))

and create_sm_perform_login r w ?passwd ~notice_response ~buf_size_threshold ~user database =
  let open Abbs_fc.Infix_result_monad in
  let decoder = Pgsql_codec.Decode.create () in
  let buf = Bytes.create buf_size in
  let scratch = Buffer.create buf_size in
  let t =
    {
      connected = true;
      decoder;
      buf;
      scratch;
      r;
      w;
      backend_key_data = Backend_key_data.{ pid = Int32.zero; secret_key = Int32.zero };
      unique_id = 0;
      notice_response;
      notifications = Queue.create ();
      listening = false;
      expected_frames = [];
      in_tx = false;
      busy = Atomic.make false;
      buf_size_threshold;
      id = Ouuid.v4 ();
      stmt_cache = Hashtbl.create 64;
      rx_bytes = 0;
      tx_bytes = 0;
    }
  in
  (* The session always uses UTF8, whatever the server default is. [Var.array]
     escapes the text array format byte by byte, which is correct only when no
     multibyte character has a byte that is a backslash or a double quote. *)
  let msgs = [ ("user", user); ("database", database); ("client_encoding", "UTF8") ] in
  let startup = Pgsql_codec.Frame.Frontend.(StartupMessage { msgs }) in
  Logs.debug (fun m -> m "Sent startup frame");
  Io.send_frame t startup >>= fun () -> create_sm_login ?passwd ~user t

and create_sm_login ?passwd ~user t =
  let open Abbs_fc.Infix_result_monad in
  Io.wait_for_frames t
  >>= fun frames ->
  Logs.debug (fun m -> m "Received frames");
  create_sm_process_login_frames ?passwd ~user t frames

(* TODO: Maybe it's worth aglutinating step_02 and step_03
   under the same recursive function, left it for a future
   refactor *)
and create_sm_scram_sha256_step_03 ?passwd ~user client_final t =
  let module B = Pgsql_codec.Frame.Backend in
  let open Abbs_fc.Infix_result_monad in
  Io.wait_for_frames t
  >>= function
  | B.AuthenticationSASLFinal { data } :: fs -> (
      Logs.debug (fun m -> m "Received AuthenticationSASLFinal");
      match Auth_scram.verify_server_final client_final data with
      | Ok _ ->
          (* Should be waiting for the next frame as an AuthenticationOk *)
          create_sm_process_login_frames ?passwd ~user t fs
      | _ -> Abbs_fc.return_err `Unsupported_auth_sasl_err)
  | fs -> Abbs_fc.return_err (`Unmatching_frame fs)

and create_sm_scram_sha256_step_02 ?passwd ~user client_request t =
  let module B = Pgsql_codec.Frame.Backend in
  let open Abbs_fc.Infix_result_monad in
  Io.wait_for_frames t
  >>= function
  | B.AuthenticationSASLContinue { data } :: _fs -> (
      Logs.debug (fun m -> m "Received AuthenticationSASLContinue %S" data);
      match Auth_scram.parse_server_reply data with
      | Some server_response ->
          let client_final, data = Auth_scram.client_final client_request server_response in
          Logs.debug (fun m -> m "Sending SASLResponse");
          Io.send_frame t Pgsql_codec.Frame.Frontend.(SASLResponse { data })
          >>= fun () -> create_sm_scram_sha256_step_03 ?passwd ~user client_final t
      | _ ->
          Logs.debug (fun m -> m "Received unexpected SASL response");
          Abbs_fc.return_err `Unsupported_auth_sasl_err)
  | fs -> Abbs_fc.return_err (`Unmatching_frame fs)

and create_sm_process_login_frames ?passwd ~user t =
  let open Pgsql_codec.Frame.Backend in
  function
  | [] -> create_sm_login ?passwd ~user t
  | AuthenticationOk :: fs ->
      Logs.info (fun m -> m "Received AuthenticationOk");
      create_sm_process_login_frames ?passwd ~user t fs
  | AuthenticationCleartextPassword :: fs -> (
      Logs.info (fun m -> m "Received AuthenticationCleartextPassword");
      let open Abbs_fc.Infix_result_monad in
      match passwd with
      | Some password ->
          Io.send_frame t Pgsql_codec.Frame.Frontend.(PasswordMessage { password })
          >>= fun () -> create_sm_process_login_frames ?passwd ~user t fs
      | None -> Abbs_fc.return_err `Connect_missing_password_err)
  | AuthenticationMD5Password { salt } :: fs -> (
      Logs.info (fun m -> m "Received AuthenticationMD5Password");
      let open Abbs_fc.Infix_result_monad in
      match passwd with
      | Some password ->
          let passuser = Digest.to_hex (Digest.string (password ^ user)) in
          let passusersalt = Digest.to_hex (Digest.string (passuser ^ salt)) in
          let password = "md5" ^ passusersalt in
          Io.send_frame t Pgsql_codec.Frame.Frontend.(PasswordMessage { password })
          >>= fun () -> create_sm_process_login_frames ?passwd ~user t fs
      | None -> Abbs_fc.return_err `Connect_missing_password_err)
  | frame :: fs when Io.skip_or_report_frame t frame ->
      create_sm_process_login_frames ?passwd ~user t fs
  | BackendKeyData { pid; secret_key } :: fs ->
      let t = { t with backend_key_data = Backend_key_data.{ pid; secret_key } } in
      create_sm_process_login_frames ?passwd ~user t fs
  | [ ReadyForQuery _ ] ->
      Logs.info (fun m -> m "Received ReadyForQuery");
      Abbs_fc.return_ok t
  | AuthenticationSCMCredential :: _ -> Abbs_fc.return_err `Unsupported_auth_scm_credential_err
  | AuthenticationGSS :: _ -> Abbs_fc.return_err `Unsupported_auth_gss_err
  | AuthenticationSASL { auth_mechanisms } :: _fs
    when CCList.mem ~eq:CCString.equal "SCRAM-SHA-256" auth_mechanisms -> (
      match passwd with
      | Some password ->
          Logs.info (fun m -> m "Received AuthenticationSASL");
          let open Abbs_fc.Infix_result_monad in
          let client_first, data = Auth_scram.client_first Auth_scram.SCRAM_SHA256 user password in
          let auth_mechanism = "SCRAM-SHA-256" in
          Logs.debug (fun m -> m "Sending SASLInitialResponse");
          Io.send_frame t Pgsql_codec.Frame.Frontend.(SASLInitialResponse { auth_mechanism; data })
          >>= fun () -> create_sm_scram_sha256_step_02 ?passwd ~user client_first t
      | None -> Abbs_fc.return_err `Connect_missing_password_err)
  | AuthenticationSASL { auth_mechanisms = _ } :: _ -> Abbs_fc.return_err `Unsupported_auth_sasl_err
  | AuthenticationSSPI :: _ -> Abbs_fc.return_err `Unsupported_auth_sspi_err
  | fs -> Abbs_fc.return_err (`Unmatching_frame fs)

let create
    ?tls_config
    ?passwd
    ?(port = 5432)
    ?(notice_response = fun _ -> ())
    ?(buf_size_threshold = buf_size_threshold)
    ~host
    ~user
    database =
  let open Abb.Future.Infix_monad in
  assert (buf_size_threshold > 0);
  create_sm ?tls_config ?passwd ~notice_response ~buf_size_threshold ~host ~port ~user database
  >>= function
  | Ok _ as r -> Abb.Future.return r
  | Error `Disconnected | Error #Abb_happy_eyeballs.connect_err | Error `E_io | Error `E_no_space ->
      Abbs_fc.return_err `Connection_failed
  | ( Error `Connect_missing_password_err
    | Error (`Tls_negotiate_err _)
    | Error `Tls_required_but_denied_err
    | Error (`Tls_unexpected_response _)
    | Error (`Unmatching_frame _)
    | Error `Unsupported_auth_gss_err
    | Error `Unsupported_auth_sasl_err
    | Error `Unsupported_auth_scm_credential_err
    | Error `Unsupported_auth_sspi_err
    | Error (`Unexpected _)
    | Error (`Parse_error _) ) as err -> Abb.Future.return err

let connected t = t.connected
let id t = t.id
let io_bytes t = (t.rx_bytes, t.tx_bytes)

let reset_io_bytes t =
  t.rx_bytes <- 0;
  t.tx_bytes <- 0

let ping t =
  if t.connected then
    let open Abb.Future.Infix_monad in
    Io.reset t
    >>= function
    | Ok () -> Abb.Future.return true
    | Error _ ->
        (* Reset didn't work?  End this connection.  There are just too many
           possible reasons it could have failed. *)
        destroy t >>| fun () -> false
  else Abb.Future.return false

let tx_commit t =
  let open Abbs_fc.Infix_result_monad in
  Io.send_frame t Pgsql_codec.Frame.Frontend.(Query { query = "COMMIT" })
  >>= fun () ->
  t.in_tx <- false;
  add_expected_frames
    t
    Pgsql_codec.Frame.Backend.
      [ equal (CommandComplete { tag = "COMMIT" }); equal (ReadyForQuery { status = 'I' }) ];
  Io.consume_matching t (consume_expected_frames t)

let tx_rollback t =
  let open Abbs_fc.Infix_result_monad in
  (* A prepared statement first created inside this transaction is dropped by the
     server on rollback, so any cached name may now be stale.  Clear the whole
     cache (re-Parse on next use is cheap) rather than tracking per-statement
     transaction membership. *)
  stmt_cache_clear t;
  Io.reset t
  >>= fun () ->
  t.in_tx <- false;
  Io.send_frame t Pgsql_codec.Frame.Frontend.(Query { query = "ROLLBACK" })
  >>= fun () ->
  Io.consume_matching
    ~skip_leading_unmatched:true
    t
    Pgsql_codec.Frame.Backend.
      [ equal (CommandComplete { tag = "ROLLBACK" }); equal (ReadyForQuery { status = 'I' }) ]

let run_tx t ~f =
  Abbs_fc.on_failure
    (fun () ->
      let open Abb.Future.Infix_monad in
      t.in_tx <- true;
      Logs.info (fun m -> m "Starting tx");
      Io.send_frame t Pgsql_codec.Frame.Frontend.(Query { query = "BEGIN" })
      >>= fun _ ->
      Io.consume_matching
        ~skip_leading_unmatched:true
        t
        Pgsql_codec.Frame.Backend.
          [ equal (CommandComplete { tag = "BEGIN" }); equal (ReadyForQuery { status = 'T' }) ]
      >>= function
      | Ok [] -> (
          Logs.debug (fun m -> m "%s Tx code executing" (Uuidm.to_string t.id));
          f ()
          >>= function
          | Ok _ as r ->
              let open Abbs_fc.Infix_result_monad in
              tx_commit t >>? fun _ -> r
          | Error _ as r -> tx_rollback t >>= fun _ -> Abb.Future.return r)
      | Ok fs ->
          Logs.debug (fun m -> m "%s Tx received unexpected frames, failing" (Uuidm.to_string t.id));
          tx_rollback t >>= fun _ -> Abbs_fc.return_err (`Unmatching_frame fs)
      | Error _ as err -> tx_rollback t >>= fun _ -> Abb.Future.return err)
    ~failure:(fun () ->
      Logs.info (fun m -> m "%s Tx failed, rolling back" (Uuidm.to_string t.id));
      Abbs_fc.ignore (tx_rollback t))

let tx t ~f =
  (* The transaction ended with the connection.  [in_tx] can still be set, because the [ROLLBACK] that
     clears it was never sent. *)
  if not t.connected then Abbs_fc.return_err `Disconnected
  else if t.in_tx then (
    Logs.info (fun m -> m "%s In tx already, failing" (Uuidm.to_string t.id));
    raise Nested_tx_not_supported)
  else run_tx t ~f

(* PostgreSQL identifiers cannot be passed as bind parameters, so LISTEN/UNLISTEN
   channel names are interpolated as a quoted identifier: wrap in double quotes
   and double any embedded double quote. *)
let quote_ident ident = "\"" ^ CCString.concat "\"\"" (CCString.split_on_char '"' ident) ^ "\""

(* [ROLLBACK TO SAVEPOINT] is the only savepoint statement PostgreSQL accepts in an aborted
   transaction, and it restores the transaction. [25P02] is the SQLSTATE for "current transaction is
   aborted"; [handle_err_frame] has no arm for it, so it arrives as the catch-all [`Pgsql_err]
   ([pgsql_io.ml:393]). *)
let is_aborted_tx_err = function
  | `Pgsql_err { code; _ } -> CCString.equal code "25P02"
  | _ -> false

(* [tag] is the statement's verb -- [SAVEPOINT], [RELEASE] or [ROLLBACK TO] -- and the name is an
   identifier, not a bind parameter, so it is quoted the same way [quote_ident] quotes a LISTEN
   channel. *)
let savepoint_stmt tag name = Printf.sprintf "%s %s" tag (quote_ident name)

(* Move the transaction back to [name]: [ROLLBACK TO] discards the work done since it and leaves the
   savepoint itself in place, which is the difference from [tx_rollback] that matters here -- the
   enclosing transaction stays usable, so a caller can still write the outcome of the failed body. *)
let savepoint_rollback t name =
  let open Abbs_fc.Infix_result_monad in
  (* [tx_rollback] clears the cache for the same reason, and doing it here costs one re-Parse on the
     failure path: a statement first parsed since the savepoint may no longer exist on the server. *)
  stmt_cache_clear t;
  Io.send_frame t Pgsql_codec.Frame.Frontend.(Query { query = savepoint_stmt "ROLLBACK TO" name })
  >>= fun () ->
  add_expected_frames
    t
    Pgsql_codec.Frame.Backend.
      [ equal (CommandComplete { tag = "ROLLBACK" }); equal (ReadyForQuery { status = 'T' }) ];
  Io.consume_matching ~skip_leading_unmatched:true t (consume_expected_frames t) >>| fun _ -> ()

(* Keep the work done since [name] and drop the savepoint. *)
let savepoint_release t name =
  let open Abbs_fc.Infix_result_monad in
  Io.send_frame t Pgsql_codec.Frame.Frontend.(Query { query = savepoint_stmt "RELEASE" name })
  >>= fun () ->
  add_expected_frames
    t
    Pgsql_codec.Frame.Backend.
      [ equal (CommandComplete { tag = "RELEASE" }); equal (ReadyForQuery { status = 'T' }) ];
  Io.consume_matching t (consume_expected_frames t) >>| fun _ -> ()

(* Open [name]. Its [CommandComplete] tag is [SAVEPOINT], and the transaction is still open
   afterwards, so the ready status is [T]. *)
let savepoint_open t name =
  let open Abbs_fc.Infix_result_monad in
  Io.send_frame t Pgsql_codec.Frame.Frontend.(Query { query = savepoint_stmt "SAVEPOINT" name })
  >>= fun () ->
  add_expected_frames
    t
    Pgsql_codec.Frame.Backend.
      [ equal (CommandComplete { tag = "SAVEPOINT" }); equal (ReadyForQuery { status = 'T' }) ];
  Io.consume_matching t (consume_expected_frames t) >>| fun _ -> ()

(* Run [f] inside a savepoint named [name], which must already be inside a transaction.

   On [Ok] the savepoint is released and the work done since it is kept. On [Error] it is rolled
   back -- discarding the work done since it -- and the error is given back; the enclosing
   transaction is still usable, which is the reason a caller that must record the outcome of a
   failed body asks for one. An exception or an abort in [f] is a failure too, so it rolls back as
   well before it propagates. An [Ok] whose body left the transaction aborted -- it swallowed a
   statement error -- is downgraded to a rollback, and [Ok] is still returned.

   [name] is the caller's to scope: PostgreSQL keeps only the most recent savepoint of a given name,
   so a name shared with an enclosing savepoint makes the release or the rollback address the inner
   one.

   Each savepoint statement maps through [stmt_err], so a failure of the machinery is told apart
   from a failure of the body. That failure wins over the body's own error: the body's error is a
   value the caller can act on, and the transaction it would act in is gone. *)
let savepoint t ~name ~f =
  let open Abb.Future.Infix_monad in
  let stmt_err err = Abbs_fc.return_err (`Savepoint_stmt_err err) in
  let keep ok =
    (* A body that swallowed a statement error leaves the transaction aborted, and [RELEASE] then
       fails with 25P02. That is not worth failing a caller that has already answered [Ok], so
       downgrade to a rollback: it is accepted in an aborted transaction, it restores usability,
       and it discards what the body wrote since the savepoint. *)
    savepoint_release t name
    >>= fun released ->
    match released with
    | Ok () -> Abb.Future.return ok
    | Error err when is_aborted_tx_err err -> (
        savepoint_rollback t name
        >>= fun rolled ->
        match rolled with
        | Ok () -> Abb.Future.return ok
        | Error err -> stmt_err err)
    | Error err -> stmt_err err
  in
  let discard body_err =
    savepoint_rollback t name
    >>= fun rolled ->
    match rolled with
    | Ok () -> Abb.Future.return body_err
    | Error err -> stmt_err err
  in
  if not t.in_tx then Abbs_fc.return_err `Savepoint_not_in_tx
  else
    savepoint_open t name
    >>= fun opened ->
    match opened with
    | Error err -> stmt_err err
    | Ok () ->
        (* [on_failure] covers the body only. [savepoint_open] is outside it, and [bind] drops the
           continuation of an aborted future, so an abort during the open issues no [ROLLBACK TO].
           [Abbs_fc.protect_finally] would guard that open, but it cannot replace [on_failure]: its
           [finally] receives the setup value and no outcome, so it cannot tell [Ok] from [Error],
           and it needs a flag to avoid a second rollback. *)
        Abbs_fc.on_failure
          (fun () ->
            f ()
            >>= function
            | Ok _ as ok -> keep ok
            | Error _ as body_err -> discard body_err)
          ~failure:(fun () -> Abbs_fc.ignore (savepoint_rollback t name))

(* Run [f] while holding the connection's single-op guard, releasing it on
   success, failure, or abort.  [with_finally] registers the release as the
   promise's abort handler, so a caller that bounds a blocked op with
   [Abbs_fc.timeout] still releases the guard when the timeout
   aborts the op.  Mirrors the guard inlined by [Prepared_stmt.execute]/[fetch]. *)
let with_busy conn ~what f =
  if Atomic.compare_and_set conn.busy false true then
    Abbs_fc.with_finally f ~finally:(fun () ->
        Atomic.set conn.busy false;
        Abb.Future.return ())
  else raise (Failure ("SQL connection busy: " ^ what))

let listen conn ~channel =
  with_busy conn ~what:"listen" (fun () ->
      let open Abbs_fc.Infix_result_monad in
      (* Mark before issuing: even if the consume below fails, the server may have
         registered the LISTEN, so we must remember to clean it up on return. *)
      conn.listening <- true;
      Io.send_frame
        conn
        Pgsql_codec.Frame.Frontend.(Query { query = "LISTEN " ^ quote_ident channel })
      >>= fun () ->
      add_expected_frames
        conn
        Pgsql_codec.Frame.Backend.
          [ equal (CommandComplete { tag = "LISTEN" }); equal (ReadyForQuery { status = 'I' }) ];
      Io.consume_matching conn (consume_expected_frames conn) >>| fun _ -> ())

let unlisten conn ~channel =
  with_busy conn ~what:"unlisten" (fun () ->
      let open Abbs_fc.Infix_result_monad in
      Io.send_frame
        conn
        Pgsql_codec.Frame.Frontend.(Query { query = "UNLISTEN " ^ quote_ident channel })
      >>= fun () ->
      add_expected_frames
        conn
        Pgsql_codec.Frame.Backend.
          [ equal (CommandComplete { tag = "UNLISTEN" }); equal (ReadyForQuery { status = 'I' }) ];
      Io.consume_matching conn (consume_expected_frames conn) >>| fun _ -> ())

let unlisten_all conn =
  with_busy conn ~what:"unlisten_all" (fun () ->
      let open Abbs_fc.Infix_result_monad in
      Io.send_frame conn Pgsql_codec.Frame.Frontend.(Query { query = "UNLISTEN *" })
      >>= fun () ->
      add_expected_frames
        conn
        Pgsql_codec.Frame.Backend.
          [ equal (CommandComplete { tag = "UNLISTEN" }); equal (ReadyForQuery { status = 'I' }) ];
      Io.consume_matching conn (consume_expected_frames conn)
      >>| fun _ ->
      conn.listening <- false;
      ())

let notify conn ~channel ?(payload = "") () =
  let open Abbs_fc.Infix_result_monad in
  (* pg_notify takes both arguments as values, so they ride the normal bind path
     -- no identifier/literal escaping.  The void result column decodes as empty
     text and is discarded.  Goes through [Prepared_stmt.fetch], which holds the
     busy guard itself. *)
  let sql =
    Typed_sql.(
      sql
      // Ret.text
      /^ "SELECT pg_notify($channel, $payload)"
      /% Var.text "channel"
      /% Var.text "payload")
  in
  Prepared_stmt.fetch conn sql ~f:(fun (_ : string) -> ()) channel payload
  >>| fun (_ : unit list) -> ()

let wait_for_notification conn =
  with_busy conn ~what:"wait_for_notification" (fun () -> Io.wait_for_notification conn)

let get_notification conn = Queue.take_opt conn.notifications
let has_listens conn = conn.listening
let drain_notifications conn = Queue.clear conn.notifications

module Copy_to = struct
  type t = string option

  let null = None
  let smallint n = Some (Pgsql_codec.Binary_value.Encode.int2 n)
  let integer n = Some (Pgsql_codec.Binary_value.Encode.int4 n)
  let bigint n = Some (Pgsql_codec.Binary_value.Encode.int8 n)
  let real f = Some (Pgsql_codec.Binary_value.Encode.float4 f)
  let double f = Some (Pgsql_codec.Binary_value.Encode.float8 f)
  let money n = Some (Pgsql_codec.Binary_value.Encode.int8 n)
  let boolean b = Some (Pgsql_codec.Binary_value.Encode.bool b)
  let text s = Some s
  let varchar = text
  let char = text
  let json v = text (Yojson.Safe.to_string v)
  let jsonb v = Some ("\x01" ^ Yojson.Safe.to_string v)
  let bytea s = Some s
  let uuid u = Some (Uuidm.to_binary_string u)
end

let binary_copy_header = "PGCOPY\n\xff\r\n\000" ^ "\000\000\000\000" ^ "\000\000\000\000"
let binary_copy_trailer = "\xff\xff"

let encode_binary_tuple buf fields =
  Buffer.add_string buf (Pgsql_codec.Binary_value.Encode.int2 (List.length fields));
  List.iter
    (function
      | None -> Buffer.add_string buf "\xff\xff\xff\xff"
      | Some data ->
          Buffer.add_string
            buf
            (Pgsql_codec.Binary_value.Encode.int4 (Int32.of_int (String.length data)));
          Buffer.add_string buf data)
    fields

let copy_data_flush_size = 1024 * 1024

let rec send_copy_rows conn iter =
  let buf = Buffer.create copy_data_flush_size in
  send_copy_rows' conn buf iter

and send_copy_rows' conn buf = function
  | [] ->
      Buffer.add_string buf binary_copy_trailer;
      let data = Buffer.contents buf in
      Io.send_frame conn (Pgsql_codec.Frame.Frontend.CopyData { data })
  | row :: rest ->
      encode_binary_tuple buf row;
      if Buffer.length buf >= copy_data_flush_size then (
        let open Abbs_fc.Infix_result_monad in
        let data = Buffer.contents buf in
        Buffer.clear buf;
        Io.send_frame conn (Pgsql_codec.Frame.Frontend.CopyData { data })
        >>= fun () -> send_copy_rows' conn buf rest)
      else send_copy_rows' conn buf rest

let rec consume_copy conn =
  let open Abbs_fc.Infix_result_monad in
  Io.wait_for_frames conn >>= fun frames -> consume_copy_frames conn frames

and consume_copy_frames conn = function
  | [] -> consume_copy conn
  | Pgsql_codec.Frame.Backend.CommandComplete { tag } :: fs -> consume_copy_end conn tag fs
  | Pgsql_codec.Frame.Backend.ErrorResponse { msgs } :: _ as fs ->
      let open Abb.Future.Infix_monad in
      Io.error_response conn fs >>= fun _ -> Abbs_fc.return_err (Io.handle_err_frame msgs)
  | frame :: fs when Io.skip_or_report_frame conn frame -> consume_copy_frames conn fs
  | fs ->
      let open Abb.Future.Infix_monad in
      Io.reset conn >>= fun _ -> Abbs_fc.return_err (`Unmatching_frame fs)

and consume_copy_end conn tag = function
  | [] ->
      let open Abbs_fc.Infix_result_monad in
      Io.wait_for_frames conn >>= fun frames -> consume_copy_end conn tag frames
  | Pgsql_codec.Frame.Backend.ReadyForQuery _ :: _ ->
      let n = Scanf.sscanf tag "COPY %d" Fun.id in
      Abbs_fc.return_ok n
  | Pgsql_codec.Frame.Backend.ErrorResponse { msgs } :: _ as fs ->
      let open Abb.Future.Infix_monad in
      Io.error_response conn fs >>= fun _ -> Abbs_fc.return_err (Io.handle_err_frame msgs)
  (* A reported GUC change made while the COPY ran is reported after its [CommandComplete], so it
     reaches this tail and not the phase matcher above. *)
  | frame :: fs when Io.skip_or_report_frame conn frame -> consume_copy_end conn tag fs
  | fs ->
      let open Abb.Future.Infix_monad in
      Io.reset conn >>= fun _ -> Abbs_fc.return_err (`Unmatching_frame fs)

let copy_to ~table ~cols t iter =
  let open Abbs_fc.Infix_result_monad in
  let cols_str = String.concat ", " cols in
  let query = Printf.sprintf "COPY %s (%s) FROM STDIN WITH (FORMAT binary)" table cols_str in
  Io.send_frame t (Pgsql_codec.Frame.Frontend.Query { query })
  >>= fun () ->
  Io.consume_matching
    t
    Pgsql_codec.Frame.Backend.
      [
        (function
        | CopyInResponse _ -> true
        | _ -> false);
      ]
  >>= fun _fs ->
  Io.send_frame t (Pgsql_codec.Frame.Frontend.CopyData { data = binary_copy_header })
  >>= fun () ->
  send_copy_rows t iter
  >>= fun () ->
  Io.send_frame t Pgsql_codec.Frame.Frontend.CopyDone
  >>= fun () ->
  (consume_copy_frames t [] : (int, err) result Abb.Future.t :> (int, [> err ]) result Abb.Future.t)

type copy_format =
  [ `Text
  | `Csv
  | `Binary
  ]

let copy_format_name = function
  | `Text -> "text"
  | `Csv -> "csv"
  | `Binary -> "binary"

let copy_in_response = function
  | Pgsql_codec.Frame.Backend.CopyInResponse _ -> true
  | _ -> false

let copy_out_response = function
  | Pgsql_codec.Frame.Backend.CopyOutResponse _ -> true
  | _ -> false

module Copy_out = struct
  (* After [CopyOutResponse], PostgreSQL sends a [CopyData] for each row, [CopyDone],
     [CommandComplete], then [ReadyForQuery]. *)
  let rec frames conn ~f acc = function
    | [] ->
        let open Abbs_fc.Infix_result_monad in
        Io.wait_for_frames conn >>= frames conn ~f acc
    | Pgsql_codec.Frame.Backend.CopyData { data } :: fs -> (
        let open Abb.Future.Infix_monad in
        f acc data
        >>= function
        | Ok acc -> frames conn ~f acc fs
        | Error _ as err -> destroy conn >>| fun () -> err)
    | Pgsql_codec.Frame.Backend.CopyDone :: fs -> frames conn ~f acc fs
    | Pgsql_codec.Frame.Backend.CommandComplete { tag } :: fs ->
        let open Abbs_fc.Infix_result_monad in
        consume_copy_end conn tag fs >>| fun (_ : int) -> acc
    | Pgsql_codec.Frame.Backend.ErrorResponse { msgs } :: _ as fs ->
        let open Abb.Future.Infix_monad in
        Io.error_response conn fs >>= fun _ -> Abbs_fc.return_err (Io.handle_err_frame msgs)
    | frame :: fs when Io.skip_or_report_frame conn frame -> frames conn ~f acc fs
    | fs ->
        let open Abb.Future.Infix_monad in
        Io.reset conn >>= fun _ -> Abbs_fc.return_err (`Unmatching_frame fs)

  let fold conn ~select ~format ~init ~f =
    let query =
      Printf.sprintf "COPY (%s) TO STDOUT WITH (FORMAT %s)" select (copy_format_name format)
    in
    with_busy conn ~what:"copy out" (fun () ->
        let open Abbs_fc.Infix_result_monad in
        Io.send_frame conn (Pgsql_codec.Frame.Frontend.Query { query })
        >>= fun () ->
        Io.consume_matching conn [ copy_out_response ] >>= fun fs -> frames conn ~f init fs)
end

module Copy_in = struct
  type sink = { conn : t }

  let write { conn } data = Io.send_frame conn (Pgsql_codec.Frame.Frontend.CopyData { data })

  (* [CopyFail] ends the statement with an error: PostgreSQL answers [ErrorResponse], then
     [ReadyForQuery], which leaves the connection usable. *)
  let fail conn =
    let open Abb.Future.Infix_monad in
    Io.send_frame conn (Pgsql_codec.Frame.Frontend.CopyFail { message = "the client failed" })
    >>= function
    | Ok () -> Abbs_fc.ignore (Io.error_response conn [])
    | Error _ -> Abb.Future.return ()

  (* The count of rows of the command tag goes with the result of [f], for {!copy_pipe}. *)
  let with_sink_rows conn ~table ~cols ~format ~f =
    let query =
      Printf.sprintf
        "COPY %s (%s) FROM STDIN WITH (FORMAT %s)"
        table
        (String.concat ", " cols)
        (copy_format_name format)
    in
    with_busy conn ~what:"copy in" (fun () ->
        let open Abbs_fc.Infix_result_monad in
        Io.send_frame conn (Pgsql_codec.Frame.Frontend.Query { query })
        >>= fun () ->
        Io.consume_matching conn [ copy_in_response ]
        >>= fun _ ->
        let open Abb.Future.Infix_monad in
        f { conn }
        >>= function
        | Ok r ->
            let open Abbs_fc.Infix_result_monad in
            Io.send_frame conn Pgsql_codec.Frame.Frontend.CopyDone
            >>= fun () -> consume_copy_frames conn [] >>| fun n -> (r, n)
        | Error _ as err -> fail conn >>| fun () -> err)

  let with_sink conn ~table ~cols ~format ~f =
    let open Abbs_fc.Infix_result_monad in
    with_sink_rows conn ~table ~cols ~format ~f >>| fun (r, (_ : int)) -> r
end

(* The pieces of data wait in the accumulator, newest first, until they reach
   [copy_data_flush_size]. *)
let copy_pipe ~src ~select ~dst ~table ~cols =
  let open Abbs_fc.Infix_result_monad in
  let send sink pieces = Copy_in.write sink (CCString.concat "" (CCList.rev pieces)) in
  Copy_in.with_sink_rows dst ~table ~cols ~format:`Binary ~f:(fun sink ->
      Copy_out.fold src ~select ~format:`Binary ~init:([], 0) ~f:(fun (pieces, size) data ->
          let pieces = data :: pieces and size = size + CCString.length data in
          if size >= copy_data_flush_size then send sink pieces >>| fun () -> ([], 0)
          else Abbs_fc.return_ok (pieces, size))
      >>= fun (pieces, _) ->
      match pieces with
      | [] -> Abbs_fc.return_ok ()
      | _ :: _ -> send sink pieces)
  >>| fun ((), rows) -> rows

let clean_string s =
  s
  |> CCString.split_on_char '\n'
  |> CCList.filter (fun line -> not (CCString.prefix ~pre:"--" (CCString.trim line)))
  |> CCString.concat "\n"

let split_statements script =
  script
  |> CCString.split ~by:";\n\n"
  |> CCList.map CCString.trim
  |> CCList.filter (fun s -> not (CCString.is_empty s))

let execute_script db script =
  Abbs_fc.List_result.iter
    ~f:(fun stmt -> Prepared_stmt.execute db Typed_sql.(sql /^ stmt))
    (split_statements script)

module Abb = Abb_scheduler_luv
module Fc = Abb_fc.Make (Abb.Future)
module Oth_abb = Abb_test_oth.Make (Abb)

let login = "R\000\000\000\008\000\000\000\000Z\000\000\000\005I"
let begin_ok = "C\000\000\000\010BEGIN\000Z\000\000\000\005T"

(* ParseComplete, BindComplete, CommandComplete and ReadyForQuery *)
let execute_ok = "1\000\000\000\0042\000\000\000\004C\000\000\000\013SELECT 1\000Z\000\000\000\005I"

(* No backend message has the type '?'. *)
let bad_frame = "?\000\000\000\004"

let send sock s =
  let open Abb.Future.Infix_monad in
  let buf = Bytes.of_string s in
  Abb.Socket.Tcp.send sock ~bufs:Abb_intf.Write_buf.[ { buf; pos = 0; len = Bytes.length buf } ]
  >>| fun ret -> ignore (Oth_abb.Assert.ok_pp ~pp:Abb_intf.Errors.pp_send ret)

let recv sock =
  let open Abb.Future.Infix_monad in
  let buf = Bytes.create 4096 in
  Abb.Socket.Tcp.recv sock ~buf ~pos:0 ~len:(Bytes.length buf)
  >>| Oth_abb.Assert.ok_pp ~pp:Abb_intf.Errors.pp_recv

(* A server that answers the startup message and then each message of the client with the next of
   [replies].  With [hang_up] it then sends no more, but still reads.  It returns the length of what
   it reads last, which is 0 when the client closed the socket.  Each message of the client is small
   and is sent with one write. *)
let serve ~hang_up listener replies =
  let open Abb.Future.Infix_monad in
  Abb.Socket.accept listener
  >>= fun accepted ->
  let sock = CCResult.get_exn accepted in
  Fc.List.iter ~f:(fun reply -> recv sock >>= fun _ -> send sock reply) (login :: replies)
  >>= fun () ->
  if hang_up then Unix.shutdown (Abb.Socket.Tcp.to_native sock) Unix.SHUTDOWN_SEND;
  recv sock >>= fun n -> Abb.Socket.close sock >>| fun _ -> n

(* Run [f] on a connection to a server that sends [replies], and check that the connection is closed
   on both sides afterwards. *)
let test ?(hang_up = false) ~name ~replies f =
  Oth_abb.test ~name (fun () ->
      let open Abb.Future.Infix_monad in
      let listener =
        CCResult.get_exn (Abb.Socket.Tcp.create ~domain:Abb_intf.Socket.Domain.Inet4)
      in
      let loopback = Abb_intf.Socket.Sockaddr.(Inet { addr = Unix.inet_addr_loopback; port = 0 }) in
      ignore (CCResult.get_exn (Abb.Socket.Tcp.bind listener loopback));
      ignore (CCResult.get_exn (Abb.Socket.listen listener ~backlog:1));
      let port =
        match Abb.Socket.getsockname listener with
        | Abb_intf.Socket.Sockaddr.(Inet { addr = _; port }) -> port
        | Abb_intf.Socket.Sockaddr.Unix _ -> Oth_abb.Assert.false_ "expected an IP address"
      in
      Abb.Future.fork (serve ~hang_up listener replies)
      >>= fun server ->
      Pgsql_io.create ~port ~host:"127.0.0.1" ~user:"test" "testdb"
      >>= fun created ->
      let conn = Oth_abb.Assert.ok_pp ~pp:Pgsql_io.pp_create_err created in
      f conn
      >>= fun () ->
      Oth_abb.Assert.Eq.bool ~expected:false ~actual:(Pgsql_io.connected conn);
      Fc.timeout ~timeout:(Abb.Sys.sleep 5.0) server
      >>= fun last_read ->
      Abb.Socket.close listener
      >>| fun _ ->
      match last_read with
      | `Ok n -> Oth_abb.Assert.Eq.int ~expected:0 ~actual:n
      | `Timeout -> Oth_abb.Assert.false_ "the client did not close the socket")

let execute conn = Pgsql_io.Prepared_stmt.execute conn Pgsql_io.Typed_sql.(sql /^ "SELECT 1")

let assert_err ~expected ret =
  Oth_abb.Assert.Eq.string
    ~expected:(Pgsql_io.show_err expected)
    ~actual:(Pgsql_io.show_err (Oth_abb.Assert.error ret))

let parse_error = `Parse_error (`Unknown_type '?')

let test_bad_frame =
  test ~name:"a parse error closes the connection" ~replies:[ bad_frame ] (fun conn ->
      let open Abb.Future.Infix_monad in
      execute conn >>| assert_err ~expected:parse_error)

let test_bad_frame_after_response =
  test
    ~name:"a parse error after a complete response closes the connection"
    ~replies:[ execute_ok ^ bad_frame ]
    (fun conn ->
      let open Abb.Future.Infix_monad in
      execute conn >>| Oth_abb.Assert.ok_pp ~pp:Pgsql_io.pp_err)

let test_tx_after_parse_error =
  test
    ~name:"a tx after a parse error in a tx returns Disconnected"
    ~replies:[ begin_ok; bad_frame ]
    (fun conn ->
      let open Abb.Future.Infix_monad in
      Pgsql_io.tx conn ~f:(fun () -> execute conn)
      >>= fun ret ->
      assert_err ~expected:parse_error ret;
      Pgsql_io.tx conn ~f:(fun () -> execute conn) >>| assert_err ~expected:`Disconnected)

let test_hang_up =
  test ~name:"a hang-up closes the connection" ~hang_up:true ~replies:[ "" ] (fun conn ->
      let open Abb.Future.Infix_monad in
      execute conn >>| assert_err ~expected:`Disconnected)

(* A frame that lacks its last byte, so that the client reads with a known number of bytes left. *)
let test_hang_up_in_frame =
  test
    ~name:"a hang-up in a frame closes the connection"
    ~hang_up:true
    ~replies:[ "Z\000\000\000\005" ]
    (fun conn ->
      let open Abb.Future.Infix_monad in
      execute conn >>| assert_err ~expected:`Disconnected)

let test_hang_up_in_wait_for_notification =
  test
    ~name:"a hang-up in wait_for_notification closes the connection"
    ~hang_up:true
    ~replies:[]
    (fun conn ->
      let open Abb.Future.Infix_monad in
      Pgsql_io.wait_for_notification conn >>| assert_err ~expected:`Disconnected)

let test_hang_up_in_ping =
  test ~name:"a hang-up in ping closes the connection" ~hang_up:true ~replies:[ "" ] (fun conn ->
      let open Abb.Future.Infix_monad in
      Pgsql_io.ping conn >>| fun alive -> Oth_abb.Assert.Eq.bool ~expected:false ~actual:alive)

let () =
  Oth.run
    ~file:__FILE__
    ~setup:(fun () -> Ok ())
    ~teardown:(fun _ -> ())
    (fun _ ->
      Oth_abb.parallel
        [
          test_bad_frame;
          test_bad_frame_after_response;
          test_tx_after_parse_error;
          test_hang_up;
          test_hang_up_in_frame;
          test_hang_up_in_wait_for_notification;
          test_hang_up_in_ping;
        ])

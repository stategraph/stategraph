module Make (Abb : Abb_intf.S) = struct
  module Oth_abb = Abb_test_oth.Make (Abb)

  (* A closed socket must reject further operations, and [close] must be
     idempotent (a second close cannot fail or double-close a recycled fd). *)
  let socket_closed_ops_fail =
    Oth_abb.test
      ~desc:"Closed socket rejects ops and close is idempotent"
      ~name:"socket_closed_ops_fail"
      (fun () ->
        let open Abb.Future.Infix_monad in
        match Abb.Socket.Tcp.create ~domain:Abb_intf.Socket.Domain.Inet4 with
        | Error _ -> Oth.Assert.false_ "socket create failed"
        | Ok sock ->
            Oth.Assert.not_true (Abb.Socket.is_closed sock);
            Abb.Socket.close sock
            >>= fun _ ->
            Oth.Assert.true_ (Abb.Socket.is_closed sock);
            Abb.Socket.close sock
            >>= fun second_close ->
            ignore (Oth.Assert.ok second_close);
            let buf = Bytes.create 8 in
            Abb.Socket.Tcp.recv sock ~buf ~pos:0 ~len:8
            >>= fun recv_res ->
            ignore (Oth.Assert.error recv_res);
            let wb = Abb_intf.Write_buf.{ buf = Bytes.of_string "x"; pos = 0; len = 1 } in
            Abb.Socket.Tcp.send sock ~bufs:[ wb ]
            >>= fun send_res ->
            ignore (Oth.Assert.error send_res);
            Abb.Future.return ())

  (* Writability after [EINPROGRESS] means the connect FINISHED, not that it
     succeeded: a refused connect reports exactly the same readiness.  A
     scheduler that answers readiness alone reports every failed connect as a
     success, and hands the caller a socket that is not connected to anything. *)
  let refused_connect_fails =
    Oth_abb.test
      ~desc:"Connecting to a closed port reports the refusal rather than success"
      ~name:"refused_connect_fails"
      (fun () ->
        let open Abb.Future.Infix_monad in
        match Abb.Socket.Tcp.create ~domain:Abb_intf.Socket.Domain.Inet4 with
        | Error _ -> Oth.Assert.false_ "socket create failed"
        | Ok sock ->
            Abb.Socket.Tcp.connect
              sock
              Abb_intf.Socket.Sockaddr.(Inet { addr = Unix.inet_addr_loopback; port = 1 })
            >>= fun res ->
            ignore (Oth.Assert.error res);
            Abb.Socket.close sock >>= fun _ -> Abb.Future.return ())

  (* A close must settle the operations that wait on the socket.  A waiter left behind makes the event
     loop watch a closed descriptor, or a stranger that took its number. *)
  let close_settles_waiters =
    Oth_abb.test
      ~desc:"Closing a socket fails the operations that wait on it"
      ~name:"close_settles_waiters"
      (fun () ->
        let open Abb.Future.Infix_monad in
        let tcp () = Oth.Assert.ok (Abb.Socket.Tcp.create ~domain:Abb_intf.Socket.Domain.Inet4) in
        let listener = tcp () in
        let loopback =
          Abb_intf.Socket.Sockaddr.(Inet { addr = Unix.inet_addr_loopback; port = 0 })
        in
        ignore (Oth.Assert.ok (Abb.Socket.Tcp.bind listener loopback));
        ignore (Oth.Assert.ok (Abb.Socket.listen listener ~backlog:1));
        let client = tcp () in
        Abb.Socket.Tcp.connect client (Abb.Socket.getsockname listener)
        >>= fun connected ->
        ignore (Oth.Assert.ok connected);
        Abb.Socket.accept listener
        >>= fun accepted ->
        let peer = Oth.Assert.ok accepted in
        (* The peer does not read, so the send fills the socket buffers and waits. *)
        let data = Bytes.make (64 * 1024 * 1024) 'x' in
        Abb.Future.fork
          (Abb.Socket.Tcp.send
             client
             ~bufs:Abb_intf.Write_buf.[ { buf = data; pos = 0; len = Bytes.length data } ])
        >>= fun send ->
        Abb.Future.fork (Abb.Socket.Tcp.recv client ~buf:(Bytes.create 8) ~pos:0 ~len:8)
        >>= fun recv ->
        Abb.Future.fork (Abb.Socket.accept listener)
        >>= fun accept ->
        Abb.Sys.sleep 0.1
        >>= fun () ->
        Abb.Socket.close client
        >>= fun _ ->
        Abb.Socket.close listener
        >>= fun _ ->
        send
        >>= fun send_res ->
        recv
        >>= fun recv_res ->
        accept
        >>= fun accept_res ->
        Abb.Socket.close peer
        >>| fun _ ->
        ignore (Oth.Assert.error send_res);
        ignore (Oth.Assert.error recv_res);
        ignore (Oth.Assert.error accept_res))

  let test = Oth_abb.serial [ socket_closed_ops_fail; refused_connect_fails; close_settles_waiters ]
end

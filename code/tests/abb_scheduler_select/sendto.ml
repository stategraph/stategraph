module Abb = Abb_scheduler_select
module Oth_abb = Abb_test_oth.Make (Abb)

(* Read until the peer closes the connection, and return all the bytes. *)
let rec recv_all ?(chunks = []) sock =
  let open Abb.Future.Infix_monad in
  let buf = Bytes.create 65536 in
  Abb.Socket.Tcp.recv sock ~buf ~pos:0 ~len:(Bytes.length buf)
  >>= fun ret ->
  match Oth_abb.Assert.ok_pp ~pp:Abb_intf.Errors.pp_recv ret with
  | 0 -> Abb.Future.return (CCString.concat "" (CCList.rev chunks))
  | n -> recv_all ~chunks:(Bytes.sub_string buf 0 n :: chunks) sock

(* One [sendto] call of the OCaml runtime writes 64 KiB at most, so each buffer below needs more
   than one call. *)
let test_partial_writes =
  Oth_abb.test ~name:"sendto sends the bytes that a partial write left" (fun () ->
      let open Abb.Future.Infix_monad in
      let tcp () = CCResult.get_exn (Abb.Socket.Tcp.create ~domain:Abb_intf.Socket.Domain.Inet4) in
      let listener = tcp () in
      let loopback = Abb_intf.Socket.Sockaddr.(Inet { addr = Unix.inet_addr_loopback; port = 0 }) in
      ignore (CCResult.get_exn (Abb.Socket.Tcp.bind listener loopback));
      ignore (CCResult.get_exn (Abb.Socket.listen listener ~backlog:1));
      let addr = Abb.Socket.getsockname listener in
      let client = tcp () in
      let data = Bytes.init 1_000_003 (fun i -> Char.chr (Char.code ' ' + (i mod 95))) in
      let pos = 7 in
      let len = Bytes.length data - pos in
      let bufs = Abb_intf.Write_buf.[ { buf = data; pos; len }; { buf = data; pos; len } ] in
      let receive =
        Abb.Socket.accept listener
        >>= fun ret ->
        let sock = CCResult.get_exn ret in
        recv_all sock >>= fun received -> Abb.Socket.close sock >>| fun _ -> received
      in
      Abb.Future.fork receive
      >>= fun receive ->
      Abb.Socket.Tcp.connect client addr
      >>= fun ret ->
      ignore (CCResult.get_exn ret);
      Abb.Socket.sendto client ~bufs addr
      >>= fun sent ->
      Abb.Socket.close client
      >>= fun _ ->
      receive
      >>= fun received ->
      Abb.Socket.close listener
      >>| fun _ ->
      let sent = Oth_abb.Assert.ok_pp ~pp:Abb_intf.Errors.pp_sendto sent in
      Oth_abb.Assert.Eq.int ~expected:(2 * len) ~actual:sent;
      let expected = Bytes.sub_string data pos len in
      Oth_abb.Assert.Eq.string ~expected:(expected ^ expected) ~actual:received)

let () =
  Oth.run
    ~file:__FILE__
    ~setup:(fun () -> Ok ())
    ~teardown:(fun _ -> ())
    (fun _ -> test_partial_writes)

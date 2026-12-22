module Abb = Abb_scheduler_luv
module Fc = Abb_fc.Make (Abb.Future)

module Request = struct
  type t = {
    meth_ : string;
    path : string;
    headers : (string * string) list;
    body : string;
  }
end

type gate = unit Abb.Future.Promise.t

let gate () = Abb.Future.Promise.create ()
let release g = Abb.Future.Promise.set g ()

type step =
  | Data of string
  | Wait of gate

type body =
  | Empty
  | Fixed of string
  | Truncated of int * string
  | Chunked of {
      steps : step list;
      trailers : (string * string) list;
    }
  | Trailer_cut of {
      steps : step list;
      trailers : (string * string) list;
    }
  | Hold_open of unit Abb.Future.Promise.t
  | Abort

module Response = struct
  type t = {
    status : string list;
    headers : (string * string) list;
    body : body;
  }
end

type t = {
  listener : Abb.Socket.tcp Abb.Socket.t;
  port : int;
  mutable connections : Abb.Socket.tcp Abb.Socket.t list;
}

let loopback port = Abb_intf.Socket.Sockaddr.(Inet { addr = Unix.inet_addr_loopback; port })

let port_of_sock sock =
  match Abb.Socket.getsockname sock with
  | Abb_intf.Socket.Sockaddr.Inet { Abb_intf.Socket.Sockaddr.port; _ } -> port
  | Abb_intf.Socket.Sockaddr.Unix _ -> Oth.Assert.false_ "expected an inet address"

(* Server-side read deadline. Double the test-side [with_timeout] (5 s) so the test fails first
   with its own message rather than the server silently absorbing a hang. *)
let read_timeout_s = 10.0

(* Flush each report so the explicit suite run shows it. *)
let report_error operation message =
  Printf.eprintf "abb_curl_test_server: %s: %s\n%!" operation message

(* Send all of [s]. A peer that closes makes the send fail; the tests expect the client to close
   early in some cases, so a failed send ends the write after the error is reported. *)
let send_all conn s =
  let open Abb.Future.Infix_monad in
  let buf = Bytes.of_string s in
  let len = Bytes.length buf in
  let rec loop off =
    if off >= len then Abb.Future.return ()
    else
      Abb.Socket.Tcp.send conn ~bufs:Abb_intf.Write_buf.[ { buf; pos = off; len = len - off } ]
      >>= function
      | Error err ->
          report_error "send" (Abb_intf.Errors.show_send err);
          Abb.Future.return ()
      | Ok n -> loop (off + n)
  in
  loop 0

(* Read one chunk from [conn] into [buf]. Returns [false] for EOF, an absorbed read deadline, or a
   reported transport error. *)
let recv_into conn buf =
  let open Abb.Future.Infix_monad in
  let tmp = Bytes.create 4096 in
  Fc.timeout
    ~timeout:(Abb.Sys.sleep read_timeout_s)
    (Abb.Socket.Tcp.recv conn ~buf:tmp ~pos:0 ~len:(Bytes.length tmp))
  >>= function
  | `Ok (Ok 0) | `Timeout -> Abb.Future.return false
  | `Ok (Error err) ->
      report_error "recv" (Abb_intf.Errors.show_recv err);
      Abb.Future.return false
  | `Ok (Ok n) ->
      Buffer.add_subbytes buf tmp 0 n;
      Abb.Future.return true

let find_headers_end s =
  let rec loop i =
    if i + 3 >= CCString.length s then None
    else if s.[i] = '\r' && s.[i + 1] = '\n' && s.[i + 2] = '\r' && s.[i + 3] = '\n' then Some i
    else loop (i + 1)
  in
  loop 0

let parse_header_line line =
  CCOption.map
    (fun (k, v) -> (CCString.lowercase_ascii (CCString.trim k), CCString.trim v))
    (CCString.Split.left ~by:":" line)

let parse_head head =
  match CCString.split ~by:"\r\n" head with
  | request_line :: header_lines -> (
      match CCString.split_on_char ' ' request_line with
      | [ meth_; path; _version ] ->
          Some (meth_, path, CCList.filter_map parse_header_line header_lines)
      | _ -> None)
  | [] -> None

let content_length headers =
  CCOption.get_or
    ~default:0
    (CCOption.flat_map CCInt.of_string (Sln_list.String.assoc_opt "content-length" headers))

(* Unread request bytes. [buf] holds what a recv already delivered past the header block. *)
module Reader = struct
  type t = {
    conn : Abb.Socket.tcp Abb.Socket.t;
    mutable buf : string;
    mutable eof : bool;
  }

  let ensure reader n =
    let open Abb.Future.Infix_monad in
    let rec loop () =
      if CCString.length reader.buf >= n || reader.eof then Abb.Future.return ()
      else
        let tmp = Bytes.create 4096 in
        Fc.timeout
          ~timeout:(Abb.Sys.sleep read_timeout_s)
          (Abb.Socket.Tcp.recv reader.conn ~buf:tmp ~pos:0 ~len:(Bytes.length tmp))
        >>= fun r ->
        (match r with
        | `Ok (Ok 0) | `Timeout -> reader.eof <- true
        | `Ok (Error err) ->
            report_error "recv" (Abb_intf.Errors.show_recv err);
            reader.eof <- true
        | `Ok (Ok k) -> reader.buf <- reader.buf ^ Bytes.sub_string tmp 0 k);
        loop ()
    in
    loop ()

  let drop reader n = reader.buf <- CCString.sub reader.buf n (CCString.length reader.buf - n)

  let find_crlf s =
    let rec loop i =
      if i + 1 >= CCString.length s then None
      else if s.[i] = '\r' && s.[i + 1] = '\n' then Some i
      else loop (i + 1)
    in
    loop 0

  (* Read one CRLF-terminated line and return it without the terminator. *)
  let read_line reader =
    let open Abb.Future.Infix_monad in
    let rec loop () =
      match find_crlf reader.buf with
      | Some idx ->
          let line = CCString.sub reader.buf 0 idx in
          drop reader (idx + 2);
          Abb.Future.return (Some line)
      | None -> (
          ensure reader (CCString.length reader.buf + 1)
          >>= function
          | () -> if reader.eof then Abb.Future.return None else loop ())
    in
    loop ()

  let read_fixed_body reader length =
    let open Abb.Future.Infix_monad in
    ensure reader length
    >>| fun () ->
    if CCString.length reader.buf < length then None
    else
      let body = CCString.sub reader.buf 0 length in
      drop reader length;
      Some body

  let parse_chunk_size line =
    let line = CCString.trim line in
    let size_str = CCOption.map_or ~default:line fst (CCString.Split.left ~by:";" line) in
    try Some (int_of_string ("0x" ^ size_str)) with Failure _ -> None

  let read_chunked_body reader =
    let open Abb.Future.Infix_monad in
    let rec loop acc =
      read_line reader
      >>= fun line_opt ->
      match line_opt with
      | None -> Abb.Future.return None
      | Some line -> (
          match parse_chunk_size line with
          | None -> Abb.Future.return None
          | Some 0 ->
              (* The trailers end with an empty line. *)
              let rec skip_trailers () =
                read_line reader
                >>= function
                | None | Some "" -> Abb.Future.return ()
                | Some _ -> skip_trailers ()
              in
              skip_trailers () >>| fun () -> Some (CCString.concat "" (CCList.rev acc))
          | Some size ->
              ensure reader (size + 2)
              >>= fun () ->
              if CCString.length reader.buf < size + 2 then Abb.Future.return None
              else
                let chunk = CCString.sub reader.buf 0 size in
                drop reader (size + 2);
                loop (chunk :: acc))
    in
    loop []
end

let has_header name value headers =
  CCOption.map_or
    ~default:false
    (fun v -> CCString.equal (CCString.lowercase_ascii (CCString.trim v)) value)
    (Sln_list.String.assoc_opt name headers)

let read_request conn =
  let open Abb.Future.Infix_monad in
  let buf = Buffer.create 1024 in
  let rec wait_head () =
    let contents = Buffer.contents buf in
    match find_headers_end contents with
    | Some idx -> Abb.Future.return (Some (contents, idx))
    | None -> (
        recv_into conn buf
        >>= function
        | true -> wait_head ()
        | false -> Abb.Future.return None)
  in
  wait_head ()
  >>= fun head_opt ->
  match head_opt with
  | None -> Abb.Future.return None
  | Some (contents, idx) -> (
      let head = CCString.sub contents 0 idx in
      let body_start = idx + 4 in
      let already = CCString.sub contents body_start (CCString.length contents - body_start) in
      match parse_head head with
      | None -> Abb.Future.return None
      | Some (meth_, path, headers) ->
          let reader = { Reader.conn; buf = already; eof = false } in
          (* Answer an [Expect: 100-continue] before reading the body, so the client sends it at
             once instead of waiting for a timeout. *)
          (if has_header "expect" "100-continue" headers then
             send_all conn "HTTP/1.1 100 Continue\r\n\r\n"
           else Abb.Future.return ())
          >>= fun () ->
          (if has_header "transfer-encoding" "chunked" headers then Reader.read_chunked_body reader
           else Reader.read_fixed_body reader (content_length headers))
          >>| CCOption.map (fun body -> { Request.meth_; path; headers; body }))

let write_response conn response =
  let open Abb.Future.Infix_monad in
  let framing_headers =
    match response.Response.body with
    | Empty | Abort -> []
    | Fixed s -> [ ("content-length", CCInt.to_string (CCString.length s)) ]
    | Truncated (length, _prefix) -> [ ("content-length", CCInt.to_string length) ]
    | Chunked _ | Trailer_cut _ | Hold_open _ -> [ ("transfer-encoding", "chunked") ]
  in
  let render_headers headers =
    CCString.concat "" (CCList.map (fun (k, v) -> Printf.sprintf "%s: %s\r\n" k v) headers)
  in
  let informationals, final_status =
    match CCList.rev response.Response.status with
    | final_status :: rest_reversed -> (CCList.rev rest_reversed, final_status)
    | [] -> Oth.Assert.false_ "a response must have a final status"
  in
  let interim =
    CCString.concat
      ""
      (CCList.map (fun status -> Printf.sprintf "HTTP/1.1 %s\r\n\r\n" status) informationals)
  in
  let head =
    interim
    ^ Printf.sprintf "HTTP/1.1 %s\r\n" final_status
    ^ render_headers response.Response.headers
    ^ render_headers framing_headers
    ^ "\r\n"
  in
  let rec write_steps terminal = function
    | [] -> send_all conn terminal
    | Data s :: rest ->
        send_all conn (Printf.sprintf "%x\r\n%s\r\n" (CCString.length s) s)
        >>= fun () -> write_steps terminal rest
    | Wait g :: rest -> Abb.Future.Promise.future g >>= fun () -> write_steps terminal rest
  in
  match response.Response.body with
  | Abort -> Abb.Future.return ()
  | Empty -> send_all conn head
  | Fixed s -> send_all conn head >>= fun () -> send_all conn s
  | Truncated (_length, prefix) -> send_all conn head >>= fun () -> send_all conn prefix
  | Hold_open promise ->
      send_all conn head
      >>= fun () ->
      (* Hold the connection open with no body data and no read deadline until the client closes
         it; this connection's own promise carries the close observation, on a clean close or on a
         reported transport failure. *)
      let tmp = Bytes.create 64 in
      let rec wait () =
        Abb.Socket.Tcp.recv conn ~buf:tmp ~pos:0 ~len:(Bytes.length tmp)
        >>= function
        | Ok 0 -> Abb.Future.Promise.set promise () >>= fun () -> Abb.Future.return ()
        | Error err ->
            report_error "recv" (Abb_intf.Errors.show_recv err);
            Abb.Future.Promise.set promise () >>= fun () -> Abb.Future.return ()
        | Ok _ -> wait ()
      in
      wait ()
  | Chunked { steps; trailers } ->
      (* A complete chunked transfer ends with the zero chunk, its trailers, and the final blank
         line. *)
      send_all conn head
      >>= fun () -> write_steps ("0\r\n" ^ render_headers trailers ^ "\r\n") steps
  | Trailer_cut { steps; trailers } ->
      (* The zero chunk and the trailer lines arrive, but the final blank line does not: the
         connection close is the only end-of-transfer signal. *)
      send_all conn head >>= fun () -> write_steps ("0\r\n" ^ render_headers trailers) steps

(* Serve one request then close the connection: the tests expect one request per connection, so a
   redirect opens a new connection that the accept loop serves next. *)
let forget_connection t conn =
  t.connections <- CCList.filter (fun c -> not (c == conn)) t.connections

let serve_connection t handler conn =
  let open Abb.Future.Infix_monad in
  read_request conn
  >>= function
  | None ->
      forget_connection t conn;
      Fc.ignore (Abb.Socket.close conn)
  | Some req ->
      let response = handler req in
      write_response conn response
      >>= fun () ->
      forget_connection t conn;
      Fc.ignore (Abb.Socket.close conn)

let rec accept_loop t handler =
  let open Abb.Future.Infix_monad in
  Abb.Socket.accept t.listener
  >>= function
  | Ok conn ->
      t.connections <- conn :: t.connections;
      Abb.Future.fork (serve_connection t handler conn) >>= fun _ -> accept_loop t handler
  | Error `E_file_closed ->
      (* The listener close from [shutdown] is the normal loop end. *)
      Abb.Future.return ()
  | Error err ->
      report_error "accept" (Abb_intf.Errors.show_accept err);
      Abb.Future.return ()

let create handler =
  let open Abb.Future.Infix_monad in
  let sock =
    Oth.Assert.ok_show
      ~show:Abb_intf.Errors.show_sock_create
      (Abb.Socket.Tcp.create ~domain:Abb_intf.Socket.Domain.Inet4)
  in
  Oth.Assert.ok_show ~show:Abb_intf.Errors.show_bind (Abb.Socket.Tcp.bind sock (loopback 0));
  Oth.Assert.ok_show ~show:Abb_intf.Errors.show_listen (Abb.Socket.listen sock ~backlog:16);
  let listener = sock in
  let port = port_of_sock listener in
  let t = { listener; port; connections = [] } in
  Abb.Future.fork (accept_loop t handler) >>| fun _ -> t

let uri t path = Uri.make ~scheme:"http" ~host:"127.0.0.1" ~port:t.port ~path ()

(* Stop accepting new connections and close every connection still being served. A connection that
   finishes concurrently with shutdown may already be closed; that close error is ignored, the
   same as the per-connection close path. *)
let shutdown t =
  let open Abb.Future.Infix_monad in
  Fc.ignore (Abb.Socket.close t.listener)
  >>= fun () ->
  CCList.fold_left
    (fun acc conn -> acc >>= fun () -> Fc.ignore (Abb.Socket.close conn))
    (Abb.Future.return ())
    t.connections
  >>= fun () ->
  t.connections <- [];
  Abb.Future.return ()

let response ?(status_line = "200 OK") ?(body = "{}") headers =
  let headers =
    headers
    @ [
        ("content-type", "application/json");
        ("content-length", CCInt.to_string (CCString.length body));
        ("connection", "close");
      ]
  in
  let header_block =
    headers |> CCList.map (fun (k, v) -> Printf.sprintf "%s: %s\r\n" k v) |> CCString.concat ""
  in
  Printf.sprintf "HTTP/1.1 %s\r\n%s\r\n%s" status_line header_block body

(* The target and the body of a request. The client sends a [content-length] with every body. *)
let recv_request fd =
  let buf = Buffer.create 1024 in
  let chunk = Bytes.create 4096 in
  let content_length head =
    CCString.lines head
    |> CCList.find_map (fun line ->
        CCString.chop_prefix ~pre:"content-length:" (CCString.lowercase_ascii line))
    |> CCOption.flat_map (fun length -> CCInt.of_string (CCString.trim length))
    |> CCOption.get_or ~default:0
  in
  let target head =
    match CCString.split_on_char ' ' head with
    | _ :: target :: _ -> target
    | [ _ ] | [] -> ""
  in
  let request () =
    match CCString.Split.left ~by:"\r\n\r\n" (Buffer.contents buf) with
    | Some (head, body) when CCString.length body >= content_length head ->
        Some (target head, body, head)
    | Some _ | None -> None
  in
  let rec loop () =
    match request () with
    | Some request -> request
    | None -> (
        match Unix.recv fd chunk 0 (Bytes.length chunk) [] with
        | n when n > 0 ->
            Buffer.add_subbytes buf chunk 0 n;
            loop ()
        | _ -> ("", "", ""))
  in
  loop ()

let send_all fd s =
  let b = Bytes.of_string s in
  let rec loop off =
    if off >= Bytes.length b then ()
    else
      match Unix.send fd b off (Bytes.length b - off) [] with
      | n when n > 0 -> loop (off + n)
      | _ -> ()
  in
  loop 0

let with_server
    ?(on_request = fun ~target:(_ : string) ~body:(_ : string) -> ())
    ?(on_request_head = fun (_ : string) -> ())
    responses
    f =
  let sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt sock Unix.SO_REUSEADDR true;
  Unix.bind sock (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen sock 16;
  Unix.set_nonblock sock;
  let port =
    match Unix.getsockname sock with
    | Unix.ADDR_INET (_, port) -> port
    | Unix.ADDR_UNIX _ -> invalid_arg "expected an inet socket"
  in
  let count = ref 0 in
  let stopped = Atomic.make false in
  let thread =
    Thread.create
      (fun () ->
        while not (Atomic.get stopped) do
          match Unix.accept sock with
          | fd, _ -> (
              try
                Unix.clear_nonblock fd;
                let target, body, head = recv_request fd in
                on_request ~target ~body;
                on_request_head head;
                let served = !count in
                incr count;
                send_all fd (CCList.nth_opt responses served |> CCOption.get_or ~default:"");
                (try Unix.shutdown fd Unix.SHUTDOWN_ALL with _ -> ());
                Unix.close fd
              with _ -> Unix.close fd)
          | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> Thread.delay 0.005
          | exception _ -> ()
        done)
      ()
  in
  let open Abb.Future.Infix_monad in
  (* The server outlives the whole future chain: the calls dispatch only once the
     scheduler runs it. *)
  f (Uri.of_string (Printf.sprintf "http://127.0.0.1:%d/" port))
  >>= fun result ->
  Atomic.set stopped true;
  (try Unix.shutdown sock Unix.SHUTDOWN_ALL with _ -> ());
  Unix.close sock;
  Thread.join thread;
  Abb.Future.return result

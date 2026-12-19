(* The server serves the canned responses in order, one per connection, so a test
   drives real [Openapic_abb.call]s through a real curl transport without touching
   the network. *)
module Abb = Abb_scheduler_luv
module Oth_abb = Oth_abb.Make (Abb)

let tag = [ "openapic_rate_limit" ]

(* A minimal HTTP/1.1 responder on the loopback interface. It hands out the canned
   responses in order, one per connection, and keeps serving until the test is
   done so that a test bug cannot hang the suite. *)
let response ?(status_line = "200 OK") headers =
  let body = "{}" in
  let headers =
    headers
    @ [ ("content-type", "application/json"); ("content-length", "2"); ("connection", "close") ]
  in
  let header_block =
    headers |> CCList.map (fun (k, v) -> Printf.sprintf "%s: %s\r\n" k v) |> CCString.concat ""
  in
  Printf.sprintf "HTTP/1.1 %s\r\n%s\r\n%s" status_line header_block body

let recv_request fd =
  let buf = Buffer.create 1024 in
  let chunk = Bytes.create 4096 in
  let complete () = CCString.mem ~sub:"\r\n\r\n" (Buffer.contents buf) in
  let rec loop () =
    match Unix.recv fd chunk 0 (Bytes.length chunk) [] with
    | n when n > 0 ->
        Buffer.add_subbytes buf chunk 0 n;
        if not (complete ()) then loop ()
    | _ -> ()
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

let with_server responses f =
  let sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt sock Unix.SO_REUSEADDR true;
  Unix.bind sock (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen sock 16;
  Unix.set_nonblock sock;
  let port =
    match Unix.getsockname sock with
    | Unix.ADDR_INET (_, port) -> port
    | Unix.ADDR_UNIX _ -> Oth_abb.Assert.false_ "expected an inet socket"
  in
  let count = ref 0 in
  let stopped = ref false in
  let thread =
    Thread.create
      (fun () ->
        while not !stopped do
          match Unix.accept sock with
          | fd, _ -> (
              try
                Unix.clear_nonblock fd;
                recv_request fd;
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
  stopped := true;
  (try Unix.shutdown sock Unix.SHUTDOWN_ALL with _ -> ());
  Unix.close sock;
  Thread.join thread;
  Abb.Future.return result

(* The request every integration test sends: a GET whose only declared response is
   the 200 the server serves. *)
let request =
  Openapi.Request.make
    ~headers:[]
    ~url_params:[]
    ~query_params:[]
    ~url:"/"
    ~responses:[ ("200", fun _body -> Ok `OK) ]
    `Get

(* A request whose only declared 200 decoder fails, so the served response arrives as a
   [`Conversion_err]. *)
let failing_request =
  Openapi.Request.make
    ~headers:[]
    ~url_params:[]
    ~query_params:[]
    ~url:"/"
    ~responses:[ ("200", fun _body -> Error "not json") ]
    `Get

(* The transport suite owns no policy: this instance records what the client tells it and
   answers from a decision list the test sets. Once the list runs dry, [decide] answers
   [`Cont]. *)
module Scripted : sig
  include Openapic_abb.RATE_LIMIT

  val make : decisions:Openapic_abb.decision list -> t
  val updates : t -> (int * (string * string) list) list
end = struct
  type t = {
    mutable decisions : Openapic_abb.decision list;
    mutable updates : (int * (string * string) list) list;
  }

  let make ~decisions = { decisions; updates = [] }
  let updates t = t.updates
  let create () = make ~decisions:[]
  let update t ~status ~headers = t.updates <- (status, headers) :: t.updates

  let decide t =
    match t.decisions with
    | [] -> Abb.Future.return `Cont
    | d :: rest ->
        t.decisions <- rest;
        Abb.Future.return d
end

let scripted_client ~scripted ~base_url () =
  Openapic_abb.create
    ~rate_limit:(Openapic_abb.Rate_limit ((module Scripted), scripted))
    ~base_url
    `None

(* A second local instance whose [decide] blocks on a promise, so a test can hold the
   pause open and observe that nothing dispatches under it. *)
module Pending : sig
  include Openapic_abb.RATE_LIMIT

  val make : unit -> t

  (** The [set] future must be run for the answer to take effect, so the caller chains it. *)
  val release : t -> Openapic_abb.decision -> unit Abb.Future.t

  val decides : t -> int
end = struct
  type t = {
    decides : int ref;
    answer : Openapic_abb.decision Abb.Future.Promise.t;
  }

  let make () = { decides = ref 0; answer = Abb.Future.Promise.create () }
  let release t d = Abb.Future.Promise.set t.answer d
  let decides t = !(t.decides)
  let create () = make ()
  let update _ ~status:_ ~headers:_ = ()

  let decide t =
    incr t.decides;
    Abb.Future.Promise.future t.answer
end

let pending_client ~pending ~base_url () =
  Openapic_abb.create
    ~rate_limit:(Openapic_abb.Rate_limit ((module Pending), pending))
    ~base_url
    `None

(* A host that refuses every connection, so a call fails fast as an [Io_err]. *)
let unreachable_base_url = Uri.of_string "http://127.0.0.1:1/"

let test_update_receives_an_ok_response =
  Oth_abb.test ~tags:tag ~name:"update folds the status and headers of an Ok response" (fun () ->
      let open Abb.Future.Infix_monad in
      let scripted = Scripted.make ~decisions:[ `Cont ] in
      with_server
        [ response [ ("retry-after", "0") ] ]
        (fun base_url ->
          let client = scripted_client ~scripted ~base_url () in
          Openapic_abb.call client request
          >>= fun r ->
          ignore (Oth_abb.Assert.ok r);
          let status, headers = Scripted.updates scripted |> Oth_abb.Assert.List.length_one in
          Oth_abb.Assert.Eq.int ~expected:200 ~actual:status;
          Oth_abb.Assert.Eq.string_option
            ~expected:(Some "0")
            ~actual:(CCList.Assoc.get ~eq:CCString.equal_caseless "retry-after" headers);
          Abb.Future.return ()))

let test_update_receives_an_undeclared_status =
  Oth_abb.test
    ~tags:tag
    ~name:"update folds the status and headers of a Missing_response"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let scripted = Scripted.make ~decisions:[ `Cont ] in
      with_server
        [ response ~status_line:"511 Network Authentication Required" [ ("retry-after", "3") ] ]
        (fun base_url ->
          let client = scripted_client ~scripted ~base_url () in
          Openapic_abb.call client request
          >>= fun r ->
          Oth_abb.Assert.true_
            (match r with
            | Error (`Missing_response _) -> true
            | _ -> false);
          let status, headers = Scripted.updates scripted |> Oth_abb.Assert.List.length_one in
          Oth_abb.Assert.Eq.int ~expected:511 ~actual:status;
          Oth_abb.Assert.Eq.string_option
            ~expected:(Some "3")
            ~actual:(CCList.Assoc.get ~eq:CCString.equal_caseless "retry-after" headers);
          Abb.Future.return ()))

let test_rate_limit_exceeded_refuses_without_dispatching =
  Oth_abb.test
    ~tags:tag
    ~name:"a Rate_limit_exceeded decision refuses the call and no response reaches update"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let scripted = Scripted.make ~decisions:[ `Rate_limit_exceeded ] in
      with_server
        [ response ~status_line:"511 Network Authentication Required" [] ]
        (fun base_url ->
          let client = scripted_client ~scripted ~base_url () in
          Openapic_abb.call client request
          >>= fun r ->
          (* [`Rate_limit_err], not the undeclared status the server would have
             answered with: the request never dispatched. *)
          Oth_abb.Assert.true_
            (match r with
            | Error `Rate_limit_err -> true
            | _ -> false);
          Oth_abb.Assert.List.empty (Scripted.updates scripted);
          Abb.Future.return ()))

let tag_event = function
  | `Req _ -> "req"
  | `Resp _ -> "resp"
  | `Err `Rate_limit_err -> "err-rate-limit"
  | `Err (`Conversion_err _) -> "err-conversion"
  | `Err (`Missing_response _) -> "err-missing"
  | `Err (`Io_err _) -> "err-io"
  | `Err `Timeout -> "err-timeout"

let test_a_refusal_logs_req_then_err =
  Oth_abb.test
    ~tags:tag
    ~name:"a refused call logs Req then Err Rate_limit_err and returns Rate_limit_err"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let scripted = Scripted.make ~decisions:[ `Rate_limit_exceeded ] in
      let events = ref [] in
      with_server
        [ response [] ]
        (fun base_url ->
          let client = scripted_client ~scripted ~base_url () in
          Openapic_abb.call ~log:(fun evt -> events := tag_event evt :: !events) client request
          >>= fun r ->
          Oth_abb.Assert.true_
            (match r with
            | Error `Rate_limit_err -> true
            | _ -> false);
          (* The log records oldest first: the request went out before the instance was
             asked, and the refusal is the only error. The ref holds newest first, so the
             read reverses it. *)
          Oth_abb.Assert.String_list.eq
            ~expected:[ "req"; "err-rate-limit" ]
            ~actual:(CCList.rev !events);
          Abb.Future.return ()))

let test_update_receives_a_conversion_error_response =
  Oth_abb.test
    ~tags:tag
    ~name:"update folds the status and headers of a Conversion_err response"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let scripted = Scripted.make ~decisions:[ `Cont ] in
      with_server
        [ response [ ("retry-after", "7") ] ]
        (fun base_url ->
          let client = scripted_client ~scripted ~base_url () in
          Openapic_abb.call client failing_request
          >>= fun r ->
          Oth_abb.Assert.true_
            (match r with
            | Error (`Conversion_err _) -> true
            | _ -> false);
          let status, headers = Scripted.updates scripted |> Oth_abb.Assert.List.length_one in
          Oth_abb.Assert.Eq.int ~expected:200 ~actual:status;
          Oth_abb.Assert.Eq.string_option
            ~expected:(Some "7")
            ~actual:(CCList.Assoc.get ~eq:CCString.equal_caseless "retry-after" headers);
          Abb.Future.return ()))

let test_call_dispatches_only_after_decide =
  Oth_abb.test
    ~tags:tag
    ~name:"the call waits for the instance's decide before it dispatches"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let pending = Pending.make () in
      with_server
        [ response [] ]
        (fun base_url ->
          let client = pending_client ~pending ~base_url () in
          (* [fork] starts the call's chain, so the instance is asked while the pause
             stays held. *)
          Abb.Future.fork (Openapic_abb.call client request)
          >>= fun call_fut ->
          Abb.Sys.sleep 0.05
          >>= fun () ->
          Oth_abb.Assert.Eq.int ~expected:1 ~actual:(Pending.decides pending);
          Pending.release pending `Cont
          >>= fun () ->
          call_fut
          >>= fun r ->
          ignore (Oth_abb.Assert.ok r);
          Abb.Future.return ()))

let test_a_held_pause_blocks_the_dispatch =
  Oth_abb.test
    ~tags:tag
    ~name:"a held decide blocks the dispatch, and a Rate_limit_exceeded release refuses it"
    (fun () ->
      let open Abb.Future.Infix_monad in
      let pending = Pending.make () in
      with_server
        [ response [] ]
        (fun base_url ->
          let client = pending_client ~pending ~base_url () in
          Abb.Future.fork (Openapic_abb.call client request)
          >>= fun call_fut ->
          Abb.Sys.sleep 0.05
          >>= fun () ->
          (* The call is still undetermined: its dispatch sits behind the held pause,
             so the 200 the server would have answered has not arrived. *)
          Oth_abb.Assert.true_
            (match Abb.Future.state call_fut with
            | `Undet -> true
            | `Det _ -> false
            | `Aborted -> false
            | `Exn _ -> false);
          Pending.release pending `Rate_limit_exceeded
          >>= fun () ->
          call_fut
          >>= fun r ->
          Oth_abb.Assert.true_
            (match r with
            | Error `Rate_limit_err -> true
            | _ -> false);
          Abb.Future.return ()))

let test_unpaced_client =
  Oth_abb.test
    ~tags:tag
    ~name:"a client without an instance dispatches every request at once"
    (fun () ->
      let open Abb.Future.Infix_monad in
      with_server
        [ response []; response [] ]
        (fun base_url ->
          let client = Openapic_abb.create ~base_url `None in
          Openapic_abb.call client request
          >>= fun r1 ->
          Openapic_abb.call client request
          >>= fun r2 ->
          ignore (Oth_abb.Assert.ok r1);
          ignore (Oth_abb.Assert.ok r2);
          Abb.Future.return ()))

let test_io_err_never_reaches_update =
  Oth_abb.test ~tags:tag ~name:"an Io_err response reaches no instance" (fun () ->
      let open Abb.Future.Infix_monad in
      let scripted = Scripted.make ~decisions:[ `Cont ] in
      let client = scripted_client ~scripted ~base_url:unreachable_base_url () in
      Openapic_abb.call client request
      >>= fun r ->
      Oth_abb.Assert.true_
        (match r with
        | Error (`Io_err _) -> true
        | _ -> false);
      Oth_abb.Assert.List.empty (Scripted.updates scripted);
      Abb.Future.return ())

let test_page_header_matches_without_case =
  Oth_abb.test
    ~tags:tag
    ~name:"Page.header matches a header name without case and answers None when absent"
    (fun () ->
      let resp =
        Openapi.Response.make
          ~headers:[ ("X-Mql-Pagination-Error", "no order by") ]
          ~request_uri:(Uri.of_string "http://127.0.0.1/")
          ~status:200
          "{}"
      in
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "no order by")
        ~actual:(Openapic_abb.Page.header "x-mql-pagination-error" resp);
      Oth_abb.Assert.Eq.string_option
        ~expected:(Some "no order by")
        ~actual:(Openapic_abb.Page.header "X-MQL-PAGINATION-ERROR" resp);
      Oth_abb.Assert.Eq.string_option
        ~expected:None
        ~actual:(Openapic_abb.Page.header "mql-default-limit-applied" resp);
      Abb.Future.return ())

let () =
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Abb.Future.return (Ok ()))
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () ->
      Oth_abb.serial
        [
          test_update_receives_an_ok_response;
          test_update_receives_an_undeclared_status;
          test_rate_limit_exceeded_refuses_without_dispatching;
          test_a_refusal_logs_req_then_err;
          test_update_receives_a_conversion_error_response;
          test_page_header_matches_without_case;
          test_call_dispatches_only_after_decide;
          test_a_held_pause_blocks_the_dispatch;
          test_unpaced_client;
          test_io_err_never_reaches_update;
        ])

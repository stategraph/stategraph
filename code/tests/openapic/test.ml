module Abb = Abb_scheduler_luv
module Oth_abb = Oth_abb.Make (Abb)

let tag = [ "openapic_pagination" ]

module Stub = struct
  type page = {
    headers : (string * string) list;
    body : string;
  }

  type t = {
    mutable pages : page list;
    mutable recorded : (Uri.t * (string * string) list) list;
  }

  let make pages = { pages; recorded = [] }
  let record t uri headers = t.recorded <- (uri, headers) :: t.recorded

  let next t =
    match t.pages with
    | page :: rest ->
        t.pages <- rest;
        Some page
    | [] -> None

  let recorded t = CCList.rev t.recorded
end

let page headers = { Stub.headers; body = "{}" }
let page_with_body headers body = { Stub.headers; body }

(* The transport the tests drive: its value is a stub that records every request URI and header it
   is handed and serves the next scripted page. *)
let make_io () =
  let module Io : Openapic.IO with type t = Stub.t = struct
    type t = Stub.t
    type 'a fut = 'a Abb.Future.t
    type err = string

    let pp_err = Format.pp_print_string
    let ( >>= ) = Abb.Future.Infix_monad.( >>= )
    let return = Abb.Future.return
    let create () = Stub.make [ page [] ]

    let call ?body:_ ~headers ~meth:_ stub uri =
      Stub.record stub uri headers;
      let page = Oth_abb.Assert.some (Stub.next stub) in
      return
        (Ok
           (Openapi.Response.make
              ~headers:page.Stub.headers
              ~request_uri:uri
              ~status:200
              page.Stub.body))
  end
  in
  (module Io : Openapic.IO with type t = Stub.t)

let request ~url ~query_params =
  Openapi.Request.make
    ~headers:[]
    ~url_params:[]
    ~query_params
    ~url
    ~responses:[ ("200", fun _body -> Ok `OK) ]
    `Get

let github_request =
  request
    ~url:"/repositories/123/actions/workflows"
    ~query_params:[ ("per_page", Openapi.Request.Var.Var (100, Openapi.Request.Var.Int)) ]

let csv_request ~url =
  Openapi.Request.make
    ~headers:[]
    ~url_params:[]
    ~query_params:[]
    ~url
    ~responses:[ ("200", fun body -> Ok (`OK (CCString.split ~by:"," body))) ]
    `Get

let csv_github_request = csv_request ~url:"/repositories/123/actions/workflows"

let absolute_github_request =
  request
    ~url:"https://elsewhere.example.com/repositories/123/actions/workflows"
    ~query_params:[ ("per_page", Openapi.Request.Var.Var (100, Openapi.Request.Var.Int)) ]

let gitlab_request = request ~url:"/projects/1/issues" ~query_params:[]
let github_base_url = "https://api.github.com"
let github_initial = "https://api.github.com/repositories/123/actions/workflows?per_page=100"
let github_next = "https://api.github.com/repositories/123/actions/workflows?per_page=100&page=2"
let github_responses = [ page [ ("Link", "<" ^ github_next ^ ">; rel=\"next\"") ]; page [] ]

let foreign_next =
  "https://pagination.example.com/repositories/123/actions/workflows?per_page=100&page=2"

let foreign_next_responses = [ page [ ("Link", "<" ^ foreign_next ^ ">; rel=\"next\"") ]; page [] ]

let recorded_uris ~page ~call_timeout ~base_url ~responses req =
  let stub = Stub.make responses in
  let module Io = (val make_io ()) in
  let module Client = Openapic.Make (Io) in
  let client = Client.create ~io:stub ?call_timeout ~base_url:(Uri.of_string base_url) `None in
  let page_fn =
    match page with
    | `Github -> Client.Page.github
    | `Gitlab -> Client.Page.gitlab
  in
  let open Abb.Future.Infix_monad in
  Client.fold ~page:page_fn ~init:() ~f:(fun () _ -> Abbs_fc.return_ok ()) client req
  >>= fun result ->
  ignore (Oth_abb.Assert.ok result);
  Abb.Future.return (CCList.map fst (Stub.recorded stub))

let assert_recorded ~page ~call_timeout ~base_url ~responses ~expected req =
  let open Abb.Future.Infix_monad in
  recorded_uris ~page ~call_timeout ~base_url ~responses req
  >>= fun actual ->
  Oth_abb.Assert.String_list.eq ~expected ~actual:(CCList.map Uri.to_string actual);
  Abb.Future.return ()

let test_timed_github_absolute_next =
  Oth_abb.test ~tags:tag ~name:"a timed GitHub fold preserves an absolute next link" (fun () ->
      assert_recorded
        ~page:`Github
        ~call_timeout:(Some 1.0)
        ~base_url:github_base_url
        ~responses:github_responses
        ~expected:[ github_initial; github_next ]
        github_request)

let test_timed_github_relative_first_path =
  Oth_abb.test
    ~tags:tag
    ~name:"a timed GitHub call joins a relative first path to the base URL"
    (fun () ->
      assert_recorded
        ~page:`Github
        ~call_timeout:(Some 1.0)
        ~base_url:github_base_url
        ~responses:[ page [] ]
        ~expected:[ github_initial ]
        github_request)

let test_untimed_github_absolute_next =
  Oth_abb.test ~tags:tag ~name:"an untimed GitHub fold preserves an absolute next link" (fun () ->
      assert_recorded
        ~page:`Github
        ~call_timeout:None
        ~base_url:github_base_url
        ~responses:github_responses
        ~expected:[ github_initial; github_next ]
        github_request)

let test_untimed_gitlab_next_page =
  Oth_abb.test
    ~tags:tag
    ~name:"an untimed GitLab fold keeps the base path and adds the next page"
    (fun () ->
      assert_recorded
        ~page:`Gitlab
        ~call_timeout:None
        ~base_url:"https://gitlab.example.com/api/v4"
        ~responses:[ page [ ("X-Next-Page", "2") ]; page [] ]
        ~expected:
          [
            "https://gitlab.example.com/api/v4/projects/1/issues";
            "https://gitlab.example.com/api/v4/projects/1/issues?page=2";
          ]
        gitlab_request)

let test_timed_foreign_next_link_stays_on_the_client_host =
  Oth_abb.test
    ~tags:tag
    ~name:"a timed GitHub fold records a foreign next link on the client's host"
    (fun () ->
      assert_recorded
        ~page:`Github
        ~call_timeout:(Some 1.0)
        ~base_url:github_base_url
        ~responses:foreign_next_responses
        ~expected:
          [
            github_initial;
            "https://api.github.com/repositories/123/actions/workflows?per_page=100&page=2";
          ]
        github_request)

let test_untimed_foreign_next_link_stays_on_the_client_host =
  Oth_abb.test
    ~tags:tag
    ~name:"an untimed GitHub fold records a foreign next link on the client's host"
    (fun () ->
      assert_recorded
        ~page:`Github
        ~call_timeout:None
        ~base_url:github_base_url
        ~responses:foreign_next_responses
        ~expected:
          [
            github_initial;
            "https://api.github.com/repositories/123/actions/workflows?per_page=100&page=2";
          ]
        github_request)

let test_absolute_first_request_stays_on_the_client_host =
  Oth_abb.test
    ~tags:tag
    ~name:"a first request whose URL names an absolute host is recorded on the client's host"
    (fun () ->
      assert_recorded
        ~page:`Github
        ~call_timeout:None
        ~base_url:github_base_url
        ~responses:[ page [] ]
        ~expected:[ github_initial ]
        absolute_github_request)

let test_collect_all_returns_pages_in_received_order =
  Oth_abb.test
    ~tags:tag
    ~name:"collect_all combines the pages in the order they were received"
    (fun () ->
      let stub =
        Stub.make
          [
            page_with_body [ ("Link", "<" ^ github_next ^ ">; rel=\"next\"") ] "a1,a2";
            page_with_body [] "b1,b2";
          ]
      in
      let module Io = (val make_io ()) in
      let module Client = Openapic.Make (Io) in
      let client = Client.create ~io:stub ~base_url:(Uri.of_string github_base_url) `None in
      let open Abb.Future.Infix_monad in
      Client.collect_all ~page:Client.Page.github client csv_github_request
      >>= fun result ->
      Oth_abb.Assert.String_list.eq
        ~expected:[ "a1"; "a2"; "b1"; "b2" ]
        ~actual:(Oth_abb.Assert.ok result);
      Abb.Future.return ())

let test_fold_sends_the_client_headers_once_on_every_page =
  Oth_abb.test
    ~tags:tag
    ~name:"fold sends each client header once, in the client's order, on every page"
    (fun () ->
      let stub = Stub.make github_responses in
      let module Io = (val make_io ()) in
      let module Client = Openapic.Make (Io) in
      let client =
        Client.create
          ~io:stub
          ~user_agent:"openapic-test"
          ~base_url:(Uri.of_string github_base_url)
          (`Token "abc")
      in
      let open Abb.Future.Infix_monad in
      Client.fold
        ~page:Client.Page.github
        ~init:()
        ~f:(fun () _ -> Abbs_fc.return_ok ())
        client
        github_request
      >>= fun result ->
      ignore (Oth_abb.Assert.ok result);
      Oth_abb.Assert.List.length ~expected:2 (Stub.recorded stub);
      CCList.iter
        (fun (_, headers) ->
          Oth_abb.Assert.Eq.list
            ~eq:(fun (name_a, value_a) (name_b, value_b) ->
              CCString.equal name_a name_b && CCString.equal value_a value_b)
            ~pp:(fun fmt (name, value) -> Format.fprintf fmt "%s: %s" name value)
            ~expected:
              [
                ("user-agent", "openapic-test");
                ("content-type", "application/json");
                ("authorization", "token abc");
              ]
            ~actual:headers)
        (Stub.recorded stub);
      Abb.Future.return ())

let test_user_agent_defaults_to_openapic =
  Oth_abb.test
    ~tags:tag
    ~name:"a client created without a user_agent answers the Openapic default"
    (fun () ->
      let stub = Stub.make [ page [] ] in
      let module Io = (val make_io ()) in
      let module Client = Openapic.Make (Io) in
      let client = Client.create ~io:stub ~base_url:(Uri.of_string github_base_url) `None in
      Oth_abb.Assert.Eq.string ~expected:"Openapic" ~actual:(Client.Tests.user_agent client);
      Abb.Future.return ())

let test_default_io_is_used =
  Oth_abb.test
    ~tags:tag
    ~name:"a client created without a transport dispatches on the one Io.create makes"
    (fun () ->
      let module Io = (val make_io ()) in
      let module Client = Openapic.Make (Io) in
      let client = Client.create ~base_url:(Uri.of_string github_base_url) `None in
      let open Abb.Future.Infix_monad in
      Client.call client github_request
      >>= fun result ->
      ignore (Oth_abb.Assert.ok result);
      Abb.Future.return ())

let () =
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Abbs_fc.return_ok ())
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () ->
      Oth_abb.serial
        [
          test_timed_github_absolute_next;
          test_timed_github_relative_first_path;
          test_untimed_github_absolute_next;
          test_untimed_gitlab_next_page;
          test_timed_foreign_next_link_stays_on_the_client_host;
          test_untimed_foreign_next_link_stays_on_the_client_host;
          test_absolute_first_request_stays_on_the_client_host;
          test_collect_all_returns_pages_in_received_order;
          test_fold_sends_the_client_headers_once_on_every_page;
          test_user_agent_defaults_to_openapic;
          test_default_io_is_used;
        ])

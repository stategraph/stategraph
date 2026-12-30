module type IO = sig
  include Openapi.IO with type 'a fut = 'a Abb.Future.t

  val pp_err : Format.formatter -> err -> unit
end

module Make (Io : IO) = struct
  type err = Io.err

  let pp_err = Io.pp_err

  module Api = Openapi.Make (Io)

  module Authorization = struct
    type t =
      [ `None
      | `Token of string
      | `Bearer of string
      ]
  end

  type call_err =
    [ `Conversion_err of string * string Openapi.Response.t
    | `Missing_response of string Openapi.Response.t
    | `Io_err of err
    | `Timeout
    | `Rate_limit_err
    ]
  [@@deriving show]

  module Log = struct
    type 'a t =
      [ `Req of 'a Openapi.Request.t | `Resp of 'a Openapi.Response.t | `Err of call_err ] -> unit
  end

  module Page = struct
    type 'a t = 'a Openapi.Request.t -> 'a Openapi.Response.t -> 'a Openapi.Request.t option

    let header name resp =
      let name = CCString.lowercase_ascii name in
      CCList.find_map
        (fun (key, value) ->
          if CCString.equal (CCString.lowercase_ascii key) name then Some value else None)
        (Openapi.Response.headers resp)

    let github req resp =
      let parse_link s =
        let open CCOption.Infix in
        CCString.Split.left ~by:"; " s
        >>= fun (link, rel) ->
        let uri = Uri.of_string (CCString.sub link 1 (CCString.length link - 2)) in
        CCString.Split.left ~by:"=" rel
        >>= function
        | "rel", n ->
            let name = CCString.sub n 1 (CCString.length n - 2) in
            Some (name, uri)
        | _ -> None
      in
      let rec parse_links s =
        if CCString.length s > 0 then
          let open CCOption.Infix in
          match CCString.Split.left ~by:", " s with
          | Some (left, right) ->
              parse_link left >>= fun link -> parse_links right >>= fun rest -> Some (link :: rest)
          | None -> parse_link s >>= fun link -> Some [ link ]
        else Some []
      in
      let links resp =
        CCOption.get_or ~default:[] (parse_links (CCOption.get_or ~default:"" (header "link" resp)))
      in
      Sln_list.String.assoc_opt "next" (links resp)
      |> CCOption.map (fun next -> Openapi.Request.with_url next req)

    let gitlab req resp =
      CCOption.flat_map
        (fun next_page ->
          match next_page with
          | "" -> None
          | next_page ->
              req
              |> Openapi.Request.url
              |> CCFun.flip Uri.remove_query_param "page"
              |> CCFun.flip Uri.add_query_param' ("page", next_page)
              |> CCFun.flip Openapi.Request.with_url req
              |> CCOption.return)
        (header "x-next-page" resp)
  end

  (* [`Cont] lets the request go out: the instance has already taken any pause it wanted.
     [`Rate_limit_exceeded] is a computed pause above the instance's own ceiling: the
     instance slept nothing and [call] refuses the request with [`Rate_limit_err]. [decision]
     keeps its name under the convention's exemption for a helper type beside its only use. *)
  type decision =
    [ `Cont
    | `Rate_limit_exceeded
    ]

  module type RATE_LIMIT = sig
    type t

    val create : unit -> t
    val update : t -> status:int -> headers:(string * string) list -> unit
    val decide : t -> decision Abb.Future.t
  end

  (* A rate-limit instance of any implementation together with the state it holds. *)
  module Rate_limit_state = struct
    type t = Rate_limit : (module RATE_LIMIT with type t = 'a) * 'a -> t
  end

  (* The client holds the instance opaquely, so only the transport unpacks it: [decide] asks it
     for the pre-request answer and [update] feeds it the latest response. *)
  let decide =
    CCOption.map_or ~default:(Abb.Future.return `Cont) (function
        | Rate_limit_state.Rate_limit ((module R), t) -> R.decide t)

  let update rate_limit ~status ~headers =
    CCOption.iter
      (fun (Rate_limit_state.Rate_limit ((module R), t)) -> R.update t ~status ~headers)
      rate_limit

  type t = {
    base_url : Uri.t;
    headers : (string * string) list;
    call_timeout : float option;
    rate_limit : Rate_limit_state.t option;
    io : Io.t;
  }

  let create ?(user_agent = "Openapic") ?call_timeout ?rate_limit ?io ~base_url auth =
    let base_url =
      base_url
      |> Uri.to_string
      |> CCString.rev
      |> CCString.drop_while (( = ) '/')
      |> CCString.rev
      |> Uri.of_string
    in
    {
      base_url;
      headers =
        CCList.flatten
          [
            [ ("user-agent", user_agent); ("content-type", "application/json") ];
            (match auth with
            | `None -> []
            | `Token token -> [ ("authorization", "token " ^ token) ]
            | `Bearer bearer -> [ ("authorization", "Bearer " ^ bearer) ]);
          ];
      call_timeout;
      rate_limit;
      io = CCOption.get_lazy (fun () -> Io.create ()) io;
    }

  let call_timeout t = t.call_timeout

  (* The test-only surface of the module. *)
  module Tests = struct
    (* The value of the header [name] if present, otherwise [""]. *)
    let header t name = Sln_list.String.assoc_opt name t.headers |> CCOption.get_or ~default:""

    (* The [authorization] header if present, otherwise [""]. *)
    let authorization t = header t "authorization"

    (* The [user-agent] header: ["Openapic"] unless the caller named one. *)
    let user_agent t = header t "user-agent"
  end

  (* A link the server wrote names the origin the server presents, which need not be the address
     this client reaches nor one it should send its credentials to: a link only contributes its
     path and query, so the request goes out on the client's scheme, host and port. *)
  let pin_to_base_url base_url req =
    let url = Openapi.Request.url req in
    let url = Uri.with_scheme url (Uri.scheme base_url) in
    let url = Uri.with_host url (Uri.host base_url) in
    let url = Uri.with_port url (Uri.port base_url) in
    Openapi.Request.with_url url req

  let maybe_with_base_url base_url req =
    (* As a heuristic, we will use if the URL has a scheme to decide if we should
       prepend the base url or the URL is already complete.  This is required for
       pagination, because some pagination systems provide partial URLs and others
       provide complete URLs. *)
    match Uri.scheme @@ Openapi.Request.url req with
    | None -> Openapi.Request.with_base_url base_url req
    | Some _ -> pin_to_base_url base_url req

  let call ?log t req =
    let open Abb.Future.Infix_monad in
    (* A status the generated client has no binding for arrives as [`Missing_response], so a
       rate limit rejection from an endpoint whose spec declares no such status never
       arrives as [Ok] and reading only that case would miss it. *)
    (* [Ok] and [`Missing_response] carry response headers that both feed the pacing state, but
       an or-pattern over them does not typecheck: the payloads have different types ('a
       versus string [Openapi.Response.t]), so the union pins 'a = string. A polymorphic
       helper shares the update across the two arms instead. *)
    let update_headers resp =
      update
        t.rate_limit
        ~status:(Openapi.Response.status resp)
        ~headers:(Openapi.Response.headers resp)
    in
    let record = function
      | Ok resp -> update_headers resp
      | Error (`Missing_response resp) -> update_headers resp
      | Error (`Conversion_err (_, resp)) -> update_headers resp
      | Error _ -> ()
    in
    let finish = function
      | Ok resp ->
          CCOption.iter (fun f -> f (`Resp resp)) log;
          Abbs_fc.return_ok resp
      | Error (#call_err as call_err) ->
          CCOption.iter (fun f -> f (`Err call_err)) log;
          Abbs_fc.return_err call_err
    in
    (* The request is logged before the rate-limit instance is asked, so even a refusal
       leaves a [`Req] event behind it. *)
    CCOption.iter (fun f -> f (`Req req)) log;
    (* The decision runs before the dispatch and never after a response has been
       received. The [`Rate_limit_exceeded] map sits outside the timeout race below: a
       refusal must not start the call timeout. *)
    decide t.rate_limit
    >>= function
    | `Rate_limit_exceeded -> finish (Error `Rate_limit_err)
    | `Cont -> (
        (* Both arms dispatch through this one thunk, so every outcome is recorded
           exactly once, before the caller can observe the response. *)
        let dispatch () =
          Api.call
            t.io
            Openapi.Request.(req |> maybe_with_base_url t.base_url |> add_headers t.headers)
          >>= fun res ->
          record res;
          Abb.Future.return res
        in
        match t.call_timeout with
        | None -> dispatch () >>= finish
        | Some timeout ->
            Abbs_fc.first
              (Abb.Sys.sleep timeout >>= fun () -> Abbs_fc.return_err `Timeout)
              (dispatch ())
            >>= fun (r, fut) -> Abb.Future.abort fut >>= fun () -> finish r)

  let rec fold' page t ~init ~f req =
    let open Abbs_fc.Infix_result_monad in
    (* [call] owns the client headers: fold' hands it the bare page request. *)
    call t req
    >>= fun resp ->
    f init resp
    >>= fun init ->
    CCOption.map_or ~default:(Abbs_fc.return_ok init) (fold' page t ~init ~f) (page req resp)

  let fold ~page t ~init ~f req =
    let open Abbs_fc.Infix_result_monad in
    (* With the initial call we want a standard call, with all URL replacement
       operations.  However on the next call we want to use the exact URL that we
       were given in pagination. *)
    call t req
    >>= fun resp ->
    f init resp
    >>= fun init ->
    CCOption.map_or ~default:(Abbs_fc.return_ok init) (fold' page t ~init ~f) (page req resp)

  let collect_all ~page t req =
    let open Abbs_fc.Infix_result_monad in
    fold
      ~page
      ~init:[]
      ~f:(fun acc resp ->
        match Openapi.Response.value resp with
        | `OK vs -> Abbs_fc.return_ok (CCList.rev_append vs acc)
        | _ -> Abbs_fc.return_err `Error)
      t
      req
    >>| fun res -> CCList.rev res
end

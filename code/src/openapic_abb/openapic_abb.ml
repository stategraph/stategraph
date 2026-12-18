module Http = Abb_curl.Make (Abb)

module Io = struct
  type 'a t = 'a Abb.Future.t
  type err = Http.request_err

  let ( >>= ) = Abb.Future.Infix_monad.( >>= )
  let return = Abb.Future.return

  let call' ?body ~headers ~meth uri =
    let meth' =
      match meth with
      | `Get -> `GET
      | `Delete -> `DELETE body
      | `Patch -> `PATCH body
      | `Put -> `PUT body
      | `Post -> `POST body
    in
    let headers' = Http.Headers.of_list headers in
    Http.call ~headers:headers' meth' uri
    >>= function
    | Ok (resp, body) ->
        let headers = resp |> Http.Response.headers |> Http.Headers.to_list in
        let status = resp |> Http.Response.status |> Http.Status.to_int in
        return (Ok (Openapi.Response.make ~headers ~request_uri:uri ~status body))
    | Error err -> return (Error (`Io_err err))

  let call ?body ~headers ~meth uri = call' ?body ~headers ~meth uri
end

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
  | `Io_err of Http.request_err
  | `Timeout
  | `Rate_limit_err
  ]
[@@deriving show]

type 'a log =
  [ `Req of 'a Openapi.Request.t | `Resp of 'a Openapi.Response.t | `Err of call_err ] -> unit

module Page = struct
  type 'a t = 'a Openapi.Request.t -> 'a Openapi.Response.t -> 'a Openapi.Request.t option

  let github req resp =
    let parse_link s =
      let open CCOption.Infix in
      CCString.Split.left ~by:"; " s
      >>= fun (link, rel) ->
      let uri = Uri.of_string (String.sub link 1 (String.length link - 2)) in
      CCString.Split.left ~by:"=" rel
      >>= function
      | "rel", n ->
          let name = String.sub n 1 (String.length n - 2) in
          Some (name, uri)
      | _ -> None
    in
    let rec parse_links s =
      if String.length s > 0 then
        let open CCOption.Infix in
        match CCString.Split.left ~by:", " s with
        | Some (left, right) ->
            parse_link left >>= fun link -> parse_links right >>= fun rest -> Some (link :: rest)
        | None -> parse_link s >>= fun link -> Some [ link ]
      else Some []
    in
    let links resp =
      CCOption.get_or
        ~default:[]
        (parse_links
           (CCOption.get_or
              ~default:""
              (Http.Headers.get "link" (Http.Headers.of_list (Openapi.Response.headers resp)))))
    in
    match List.assoc_opt "next" (links resp) with
    | Some next -> Some (Openapi.Request.with_url next req)
    | None -> None

  let gitlab req resp =
    match
      Http.Headers.get "x-next-page" @@ Http.Headers.of_list @@ Openapi.Response.headers resp
    with
    | Some "" | None -> None
    | Some next_page ->
        req
        |> Openapi.Request.url
        |> CCFun.flip Uri.remove_query_param "page"
        |> CCFun.flip Uri.add_query_param' ("page", next_page)
        |> CCFun.flip Openapi.Request.with_url req
        |> CCOption.return
end

(* [`Cont] lets the request go out: the instance has already taken any pause it wanted.
   [`Rate_limit_exceeded] is a computed pause above the instance's own ceiling: the
   instance slept nothing and [call] refuses the request with [`Rate_limit_err]. *)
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

type rate_limit = Rate_limit : (module RATE_LIMIT with type t = 'a) * 'a -> rate_limit

(* The client holds the instance opaquely, so only the transport unpacks it: [decide] asks it
   for the pre-request answer and [update] feeds it the latest response. *)
let decide = function
  | None -> Abb.Future.return `Cont
  | Some (Rate_limit ((module R), t)) -> R.decide t

let update rate_limit ~status ~headers =
  CCOption.iter (fun (Rate_limit ((module R), t)) -> R.update t ~status ~headers) rate_limit

type t = {
  auth : Authorization.t;
  base_url : Uri.t;
  headers : (string * string) list;
  call_timeout : float option;
  rate_limit : rate_limit option;
}
[@@warning "-69"]

let create ?(user_agent = "Openapic_abb") ?call_timeout ?rate_limit ~base_url auth =
  let base_url =
    base_url
    |> Uri.to_string
    |> CCString.rev
    |> CCString.drop_while (( = ) '/')
    |> CCString.rev
    |> Uri.of_string
  in
  {
    auth;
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
  }

let call_timeout t = t.call_timeout

(* The test-only surface of the module. *)
module Tests = struct
  (* The [authorization] header if present, otherwise [""]. *)
  let authorization t =
    Sln_list.String.assoc_opt "authorization" t.headers |> CCOption.get_or ~default:""
end

let maybe_with_base_url base_url req =
  (* As a heuristic, we will use if the URL has a scheme to decide if we should
     prepend the base url or the URL is already complete.  This is required for
     pagination, because some pagination systems provide partial URLs and others
     provide complete URLs. *)
  match Uri.scheme @@ Openapi.Request.url req with
  | None -> Openapi.Request.with_base_url base_url req
  | Some _ -> req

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
  (* The decision runs before the dispatch and never after a response has been
     received. The [`Rate_limit_exceeded] map sits outside the timeout race below: a
     refusal must not start the call timeout. *)
  decide t.rate_limit
  >>= function
  | `Rate_limit_exceeded -> Abbs_fc.return_err `Rate_limit_err
  | `Cont -> (
      CCOption.iter (fun f -> f (`Req req)) log;
      match t.call_timeout with
      | None ->
          Api.call Openapi.Request.(req |> maybe_with_base_url t.base_url |> add_headers t.headers)
          >>= fun res ->
          record res;
          finish res
      | Some timeout ->
          Abbs_fc.first
            (Abb.Sys.sleep timeout >>= fun () -> Abbs_fc.return_err `Timeout)
            (Api.call Openapi.Request.(req |> with_base_url t.base_url |> add_headers t.headers))
          >>= fun (r, fut) ->
          Abb.Future.abort fut
          >>= fun () ->
          record r;
          finish r)

let rec fold' page t ~init ~f req =
  let open Abbs_fc.Infix_result_monad in
  call t Openapi.Request.(req |> add_headers t.headers)
  >>= fun resp ->
  f init resp
  >>= fun init ->
  match page req resp with
  | Some req -> fold' page t ~init ~f req
  | None -> Abbs_fc.return_ok init

let fold ~page t ~init ~f req =
  let open Abbs_fc.Infix_result_monad in
  (* With the initial call we want a standard call, with all URL replacement
     operations.  However on the next call we want to use the exact URL that we
     were given in pagination. *)
  call t req
  >>= fun resp ->
  f init resp
  >>= fun init ->
  match page req resp with
  | Some req -> fold' page t ~init ~f req
  | None -> Abbs_fc.return_ok init

let collect_all ~page t req =
  let open Abbs_fc.Infix_result_monad in
  fold
    ~page
    ~init:[]
    ~f:(fun acc resp ->
      match Openapi.Response.value resp with
      | `OK vs -> Abbs_fc.return_ok (vs @ acc)
      | _ -> Abbs_fc.return_err `Error)
    t
    req
  >>| fun res -> CCList.rev res

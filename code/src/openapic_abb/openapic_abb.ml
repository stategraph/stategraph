module Http = Abb_curl.Make (Abb)

module type IO = Openapic.IO

module Make (Io : Openapic.IO) = struct
  module P = Openapic.Make (Io)

  (* The wrapper surface, forwarded name by name from [P]: a row the signature names must exist
     here, and the show printers arrive as forwarded values, not re-derived ones. *)
  type err = P.err

  let pp_err = P.pp_err

  module Authorization = P.Authorization

  type call_err = P.call_err

  let pp_call_err = P.pp_call_err
  let show_call_err = P.show_call_err

  module Log = P.Log
  module Page = P.Page

  type decision = P.decision

  module type RATE_LIMIT = P.RATE_LIMIT

  module Rate_limit_state = struct
    type t = P.Rate_limit_state.t = Rate_limit : (module RATE_LIMIT with type t = 'a) * 'a -> t
  end

  type t = P.t

  let create ?(user_agent = "Openapic_abb") ?call_timeout ?rate_limit ?io ~base_url auth =
    P.create ~user_agent ?call_timeout ?rate_limit ?io ~base_url auth

  let call_timeout = P.call_timeout

  module Tests = P.Tests

  let call = P.call
  let collect_all = P.collect_all
  let fold = P.fold
end

module Curl_io = struct
  type t = unit
  type 'a fut = 'a Abb.Future.t
  type err = Http.request_err

  let pp_err = Http.pp_request_err
  let ( >>= ) = Abb.Future.Infix_monad.( >>= )
  let return = Abb.Future.return
  let create () = ()

  let call ?body ~headers ~meth () uri =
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
end

(* The default application of the functor: the names at this level are the ones an unconfigured
   caller uses. *)
module Curl = Make (Curl_io)

type err = Curl.err

let pp_err = Curl.pp_err

module Authorization = Curl.Authorization

type call_err = Curl.call_err

let pp_call_err = Curl.pp_call_err
let show_call_err = Curl.show_call_err

module Log = Curl.Log
module Page = Curl.Page

type decision = Curl.decision

module type RATE_LIMIT = Curl.RATE_LIMIT

module Rate_limit_state = struct
  type t = Curl.Rate_limit_state.t = Rate_limit : (module RATE_LIMIT with type t = 'a) * 'a -> t
end

type t = Curl.t

let create = Curl.create
let call_timeout = Curl.call_timeout

module Tests = Curl.Tests

let call = Curl.call
let collect_all = Curl.collect_all
let fold = Curl.fold

module Http = Abb_curl.Make (Abb)

module Curl_io = struct
  type 'a t = 'a Abb.Future.t
  type err = Http.request_err

  let pp_err = Http.pp_request_err
  let ( >>= ) = Abb.Future.Infix_monad.( >>= )
  let return = Abb.Future.return

  let call ?body ~headers ~meth uri =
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

module P = Openapic.Make (Curl_io)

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

type rate_limit = P.rate_limit =
  | Rate_limit : (module RATE_LIMIT with type t = 'a) * 'a -> rate_limit

type t = P.t

let create ?(user_agent = "Openapic_abb") ?call_timeout ?rate_limit ~base_url auth =
  P.create ~user_agent ?call_timeout ?rate_limit ~base_url auth

let call_timeout = P.call_timeout

module Tests = P.Tests

let call = P.call
let collect_all = P.collect_all
let fold = P.fold

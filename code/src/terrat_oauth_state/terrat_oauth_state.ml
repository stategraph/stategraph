let src = Logs.Src.create "oauth_state"

module Logs = (val Logs.src_log src : Logs.LOG)
module Enc = Oauth2_htp_encryption

(* [Retry] is the sign-in that [callback] starts. *)
module Attempt = struct
  type t =
    | First
    | Retry

  let to_string = function
    | First -> "first"
    | Retry -> "retry"

  let of_string = function
    | "first" -> Some First
    | "retry" -> Some Retry
    | _ -> None
end

let cookie_name = "__Host-terrat_oauth"
let expire = Duration.of_min 15

(* The [state] is [attempt.hash] or [attempt.hash.installation_id]. The URL-safe base64 of the hash
   has no dot. *)
let encode_state ?installation_id ~nonce attempt =
  CCString.concat
    "."
    (Attempt.to_string attempt
    :: Enc.hash_nonce nonce
    :: CCOption.to_list (CCOption.map Int64.to_string installation_id))

let decode_state state =
  let decode attempt hash installation_id =
    CCOption.map (fun attempt -> (attempt, hash, installation_id)) (Attempt.of_string attempt)
  in
  match CCString.split_on_char '.' state with
  | [ attempt; hash ] -> decode attempt hash None
  | [ attempt; hash; installation_id ] ->
      CCOption.flat_map
        (fun installation_id -> decode attempt hash (Some installation_id))
        (Int64.of_string_opt installation_id)
  | _ -> None

let cookie ~value ~max_age = { Oauth2_htp_cookie.name = cookie_name; value; max_age; secure = true }

let redirect ?installation_id ~authorize_uri attempt ctx =
  let nonce = Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet (Enc.nonce 32) in
  let location =
    Uri.to_string (authorize_uri ~state:(encode_state ?installation_id ~nonce attempt))
  in
  let headers = Cohttp.Header.of_list [ ("location", location) ] in
  Brtl_ctx.set_response
    (Oauth2_htp_cookie.add_to_response
       [ cookie ~value:nonce ~max_age:(Duration.to_sec expire) ]
       (Brtl_rspnc.create ~headers ~status:`See_other ""))
    ctx

let start ~authorize_uri ctx = redirect ~authorize_uri Attempt.First ctx

let clear ctx =
  Brtl_ctx.set_response
    (Oauth2_htp_cookie.add_to_response [ cookie ~value:"" ~max_age:(-1) ] (Brtl_ctx.response ctx))
    ctx

let give_up_page =
  {|<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><title>Sign-in did not complete</title></head>
<body>
<h1>Sign-in did not complete</h1>
<p>The sign-in took more than 15 minutes, or your browser did not keep its cookie. Open this site over HTTPS, allow cookies, then <a href="/">sign in again</a>.</p>
</body>
</html>
|}

let give_up ctx =
  let headers = Cohttp.Header.of_list [ ("content-type", "text/html; charset=utf-8") ] in
  Brtl_ctx.set_response (Brtl_rspnc.create ~headers ~status:`Bad_request give_up_page) ctx

let callback ?installation_id ~authorize_uri ~login state ctx =
  let token = Brtl_ctx.token ctx in
  let restart () = Abb.Future.return (redirect ?installation_id ~authorize_uri Attempt.Retry ctx) in
  let bad_state () =
    Logs.warn (fun m -> m "%s : OAUTH_BAD_STATE : RESTART" token);
    restart ()
  in
  match state with
  | None ->
      Logs.info (fun m -> m "%s : OAUTH_NO_STATE : RESTART" token);
      restart ()
  | Some state -> (
      match decode_state state with
      | None -> bad_state ()
      | Some (attempt, hash, state_installation_id) -> (
          match (Brtl_mw_session.get_session_key cookie_name ctx, attempt) with
          | Some nonce, _ when Enc.check_nonce nonce hash ->
              let open Abb.Future.Infix_monad in
              login (CCOption.or_ ~else_:state_installation_id installation_id) ctx >>| clear
          | (Some _ | None), Attempt.First -> bad_state ()
          | (Some _ | None), Attempt.Retry ->
              Logs.warn (fun m -> m "%s : OAUTH_BAD_STATE : GIVE_UP" token);
              Abb.Future.return (give_up ctx)))

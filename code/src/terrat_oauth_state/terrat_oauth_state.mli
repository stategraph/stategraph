(** The [state] of a GitHub or GitLab sign-in, bound to the browser that started the sign-in.

    A cookie holds a random nonce, and the [state] that the provider returns holds the hash of that
    nonce. The [__Host-] prefix of the cookie name makes a browser accept the cookie only over HTTPS
    and only from this host, so another subdomain cannot set it. *)

(** Redirect to the provider with a new [state], and set its cookie. [authorize_uri] is the
    authorization page of the provider for a [state]. *)
val start :
  authorize_uri:(state:string -> Uri.t) ->
  (string, 'a) Brtl_ctx.t ->
  (string, Brtl_rspnc.t) Brtl_ctx.t

(** [callback ?installation_id ~authorize_uri ~login state ctx] answers the return from the provider
    with [state]:

    - [state] is of a sign-in that this browser started: the answer of [login], with the cookie
      expired. [login] receives [installation_id], or else the one that the [state] carries.
    - Any other [state], or none: a redirect that starts the sign-in one more time. Its [state]
      carries [installation_id].
    - The [state] of that second sign-in does not match either: an error page.

    Only the first case calls [login]. *)
val callback :
  ?installation_id:Int64.t ->
  authorize_uri:(state:string -> Uri.t) ->
  login:
    (Int64.t option -> (string, 'a) Brtl_ctx.t -> (string, Brtl_rspnc.t) Brtl_ctx.t Abb.Future.t) ->
  string option ->
  (string, 'a) Brtl_ctx.t ->
  (string, Brtl_rspnc.t) Brtl_ctx.t Abb.Future.t

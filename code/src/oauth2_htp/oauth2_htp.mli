(** OAuth2 sign-in for Google, GitHub and generic OIDC providers.

    The caller serves two endpoints and writes their responses: the start, which sends the browser
    to the provider, and the callback, which the provider redirects back to. A completed callback
    hands back who signed in; keeping them signed in is the caller's business.

    A CSRF cookie binds a sign-in's [state] to the browser that started it. The cookie is signed and
    encrypted with the cookie secret, so every server answering the same sign-in needs the same
    secret. *)

(** [`Idp_error (error, error_description)] is a callback the provider sent with an [error]. *)
type err =
  [ Oauth2_htp_oidc.err
  | Oauth2_htp_google.err
  | Oauth2_htp_github.err
  | Oauth2_htp_csrf.err
  | `Idp_error of string * string
  | `Invalid_state
  | `Missing_code
  | `Missing_csrf_cookie
  | `Csrf_token_mismatch
  | `Unauthorized
  ]
[@@deriving show]

module Config : sig
  type provider =
    | Google of { group : Oauth2_htp_google.Group.t option }
    | Github of {
        authorized_orgs : string Sln_list.Non_empty.t;
            (** A user may sign in when they are an active member of at least one of these orgs:
                [[ "acme"; "acme-labs" ]] admits a member of [acme], of [acme-labs], or of both. *)
        endpoints : Oauth2_htp_github.Endpoints.t;
      }
    | Oidc of {
        issuer_url : string;
        extra_scopes : string list;
            (** Requested after the scope, and each scope once: with the default scope,
                [[ "openid"; "groups" ]] requests [[ "openid"; "email"; "profile"; "groups" ]]. *)
        groups_claim : string;
            (** The top-level claim that holds the user's groups, such as [groups] or
                [cognito:groups]. *)
      }

  type t

  (** [redirect_url] is the absolute URL of the callback, as registered with the provider.
      [whitelist_domains] are the hosts, with an optional [:port] or [:*], a sign-in may return to
      by absolute URL. [email_domains] are the domains that may sign in, [*] for any. [login_params]
      are added to the provider's sign-in URL. [cookie_secret] is 16, 24 or 32 bytes, or their URL
      safe base64 encoding. [scope] is defaulted according to [provider]. *)
  val make :
    ?scope:string list ->
    ?login_params:(string * string) list ->
    provider:provider ->
    client_id:string ->
    client_secret:string ->
    redirect_url:string ->
    whitelist_domains:string list ->
    email_domains:string list ->
    cookie_secret:string ->
    cookie_secure:bool ->
    unit ->
    t
end

module Start_result : sig
  type t = {
    login_url : string;  (** Where to send the browser. *)
    set_cookies : Oauth2_htp_cookie.t list;
  }
end

module Callback_result : sig
  type t = {
    session : Oauth2_htp_session.t;
    redirect : string;  (** The [rd] the sign-in started with, or ["/"] when it was not safe. *)
    set_cookies : Oauth2_htp_cookie.t list;  (** Expires the CSRF cookie. *)
  }
end

type t

(** Set up the provider. An OIDC provider is discovered here, and a Google group lookup's service
    account is checked against the Admin SDK. *)
val create : Config.t -> (t, [> err ]) result Abb.Future.t

(** [screen_hint v] is [Some v] when [v] is a screen hint the provider's sign-in URL carries:
    [signup], on which an IdP such as Auth0 opens its sign-up screen. Any other value is [None]. *)
val screen_hint : string -> string option

(** Start a sign-in. The [rd] parameter of the request is where the callback returns to. A
    [screen_hint] parameter that {!screen_hint} accepts goes on to the provider's sign-in URL. *)
val oauth_start :
  now:float -> t -> Oauth2_htp_request.t -> (Start_result.t, [> err ]) result Abb.Future.t

(** Complete a sign-in: check the [state] against the CSRF cookie, redeem the [code], and check the
    user's email domain and, for Google with a group or for GitHub, their membership. *)
val oauth_callback :
  now:float -> t -> Oauth2_htp_request.t -> (Callback_result.t, [> err ]) result Abb.Future.t

(** Cookies that expire the CSRF cookie, for a response that ends a sign-in. *)
val clear_cookies : t -> Oauth2_htp_cookie.t list

(** {2 Reading the groups again, without the user}

    A sign-in can leave a credential with which the groups of its user can be read again later,
    while the user is away, so that a change of groups at the provider reaches Stategraph before the
    user signs in again. *)

(** A secret, such as a {!renewal_credential}, plain or sealed: see {!Oauth2_htp_secret}. *)
module Secret = Oauth2_htp_secret

(** The provider's stable id for a user: see {!Oauth2_htp_subject}. *)
module Subject = Oauth2_htp_subject

(** The credential to read again the groups of [session]'s user, if the provider gave one:

    - GitHub: the access token. A token of a GitHub OAuth App does not expire.
    - OIDC: the refresh token, issued when the sign-in asked for [offline_access]; [None] without.
    - Google with a group lookup: the email, since the service account reads the groups; [None]
      without a group lookup, which has no group to read. *)
val renewal_credential : t -> Oauth2_htp_session.t -> Secret.plain Secret.t option

(** What a read of the groups answered: see {!Oauth2_htp_renewed}. {!renew_groups} answers a plain
    replacement credential, which a caller seals before it stores it. *)
module Renewed = Oauth2_htp_renewed

(** Read again the groups of the user [user] (the session's [user] of their sign-in) with the
    [credential] of {!renewal_credential}. An [Error] says nothing of the user's groups, for example
    the provider did not answer. *)
val renew_groups :
  now:Ptime.t ->
  user:Subject.t ->
  credential:Secret.plain Secret.t ->
  t ->
  (Secret.plain Renewed.t, [> err ]) result Abb.Future.t

(** [seal ~user_id t secret] encrypts and authenticates [secret], the secret of the user of
    [user_id], with a key derived from the cookie secret.

    The user id is the context of the seal: only {!unseal} with the same cookie secret and [user_id]
    opens it, so a secret sealed for one user does not open for another. *)
val seal : user_id:Uuidm.t -> t -> Secret.plain Secret.t -> Secret.sealed Secret.t

(** The plain secret of [sealed], or [None] when the cookie secret or [user_id] differ from the
    seal's, or the sealed text was changed. *)
val unseal : user_id:Uuidm.t -> t -> Secret.sealed Secret.t -> Secret.plain Secret.t option

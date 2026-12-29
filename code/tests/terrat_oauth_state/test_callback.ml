(* The handlers of the sign-in routes, with a provider that refuses the connection. A handler that
   accepts the [state] asks the provider for a token and answers 500, so the status tells whether it
   accepted it. *)

module Oth_abb = Oth_abb.Make (Abb)
module Answer = Browser.Answer
module Started = Browser.Started

let vcs = "http://127.0.0.1:9"
let () = Mirage_crypto_rng_unix.use_default ()
let pem = X509.Private_key.encode_pem (`RSA (Mirage_crypto_pk.Rsa.generate ~bits:2048 ()))

let env =
  [
    ("DB_HOST", "127.0.0.1");
    ("DB_NAME", "terrateam");
    ("DB_PASS", "terrateam");
    ("DB_PORT", "9");
    ("DB_USER", "terrateam");
    ("GITHUB_API_BASE_URL", vcs);
    ("GITHUB_APP_CLIENT_ID", "github-client");
    ("GITHUB_APP_CLIENT_SECRET", "secret");
    ("GITHUB_APP_ID", "1");
    ("GITHUB_APP_PEM", pem);
    ("GITHUB_WEB_BASE_URL", vcs);
    ("GITLAB_ACCESS_TOKEN", "token");
    ("GITLAB_API_BASE_URL", vcs);
    ("GITLAB_APP_ID", "gitlab-client");
    ("GITLAB_APP_SECRET", "secret");
    ("GITLAB_WEB_BASE_URL", vcs);
    ("TERRAT_API_BASE", "https://app.example.com/api");
    ("TERRAT_PYTHON_EXEC", "/usr/bin/python3");
    ("TERRAT_UI_BASE", "https://app.example.com");
  ]

(* The pool opens no connection until a handler asks for one. *)
let setup () =
  let open Abb.Future.Infix_monad in
  let config =
    Oth.Assert.ok_show
      ~show:Terrat_config.show_err
      (Terrat_config.of_env (fun key -> Sln_list.String.assoc_opt key env))
  in
  Terrat_storage.create_public ~application_name:"test" config >>| fun storage -> (config, storage)

module Provider = struct
  type t = {
    authorize_uri : state:string -> string;
    callback : state:string option -> Brtl_rtng.Handler.t;
    login : Brtl_rtng.Handler.t;
    name : string;
  }
end

let github config storage =
  let module Config = Terrat_vcs_service_github_provider.Api.Config in
  Config.make ~config ~vcs_config:(Oth.Assert.some (Terrat_config.github config)) ()
  |> fun config ->
  ( config,
    fun ?installation_id ?setup_action ?code state ->
      Terrat_vcs_service_github_ep_callback.get
        config
        storage
        code
        installation_id
        state
        setup_action )

let providers config storage =
  let github_config, github_callback = github config storage in
  let gitlab_config =
    Terrat_vcs_service_gitlab_provider.Api.Config.make
      ~config
      ~vcs_config:(Oth.Assert.some (Terrat_config.gitlab config))
      ()
  in
  [
    {
      Provider.authorize_uri =
        (fun ~state -> vcs ^ "/login/oauth/authorize?client_id=github-client&state=" ^ state);
      callback = (fun ~state -> github_callback ~code:"code" state);
      login = Terrat_vcs_service_github_ep_login.get github_config;
      name = "github";
    };
    {
      Provider.authorize_uri =
        (fun ~state ->
          vcs
          ^ "/oauth/authorize?client_id=gitlab-client&redirect_uri=https://app.example.com/api/v1/gitlab/callback&response_type=code&scope=api&state="
          ^ state);
      callback =
        (fun ~state -> Terrat_vcs_service_gitlab_ep_callback.get gitlab_config storage "code" state);
      login = Terrat_vcs_service_gitlab_ep_login.get gitlab_config;
      name = "gitlab";
    };
  ]

let request ?cookie handler =
  let open Abb.Future.Infix_monad in
  handler (Browser.ctx ?cookie ()) >>| Answer.of_ctx

let assert_status ~name ~expected answer =
  Oth.Assert.Eq.string
    ~expected:(Printf.sprintf "%s: %d" name expected)
    ~actual:(Printf.sprintf "%s: %d" name answer.Answer.status)

(* The answer sends the browser to the provider, with a cookie for the [state] and no other. *)
let assert_started provider answer =
  assert_status ~name:provider.Provider.name ~expected:303 answer;
  let started = Started.of_answer answer in
  Oth.Assert.Eq.string
    ~expected:(provider.Provider.authorize_uri ~state:started.Started.state)
    ~actual:(Uri.to_string started.Started.location);
  started

let test_sign_in =
  Oth_abb.test ~name:"only the browser that started the sign-in reaches the provider" (fun () ->
      let open Abb.Future.Infix_monad in
      setup ()
      >>= fun (config, storage) ->
      Abbs_fc.List.iter
        ~f:(fun provider ->
          let name = provider.Provider.name in
          request provider.Provider.login
          >>= fun answer ->
          let started = assert_started provider answer in
          let callback = provider.Provider.callback ~state:(Some started.Started.state) in
          request ~cookie:started.Started.cookie callback
          >>= fun answer ->
          assert_status ~name:(name ^ " same browser") ~expected:500 answer;
          request callback
          >>= fun answer ->
          let retry = assert_started provider answer in
          let callback = provider.Provider.callback ~state:(Some retry.Started.state) in
          request ~cookie:retry.Started.cookie callback
          >>= fun answer ->
          assert_status ~name:(name ^ " second sign-in") ~expected:500 answer;
          request callback
          >>= fun answer ->
          assert_status ~name:(name ^ " second mismatch") ~expected:400 answer;
          request ~cookie:started.Started.cookie (provider.Provider.callback ~state:None)
          >>| fun answer ->
          let (_ : Started.t) = assert_started provider answer in
          ())
        (providers config storage))

let test_github_install =
  Oth_abb.test ~name:"an installation returns to the console or signs in" (fun () ->
      let open Abb.Future.Infix_monad in
      setup ()
      >>= fun (config, storage) ->
      let _, callback = github config storage in
      request (callback ~installation_id:42L ~setup_action:"install" ~code:"code" None)
      >>= fun answer ->
      Oth.Assert.String.contains
        ~haystack:((Started.of_answer answer).Started.state ^ "$")
        ~needle:".42$";
      request
        (callback ~installation_id:42L ~setup_action:"install" ~code:"code" (Some "stategraph"))
      >>= fun answer ->
      Oth.Assert.String_list.eq ~expected:[] ~actual:answer.Answer.set_cookies;
      Oth.Assert.String.contains
        ~haystack:(Uri.to_string (Oth.Assert.some answer.Answer.location))
        ~needle:"github_claim=installed&installation_id=42";
      request (callback ~setup_action:"request" None)
      >>| fun answer ->
      assert_status ~name:"no code" ~expected:404 answer;
      ())

let () =
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Abb.Future.return (Ok ()))
    ~teardown:(fun _ -> Abb.Future.return ())
    (fun _ -> Oth_abb.serial [ test_sign_in; test_github_install ])

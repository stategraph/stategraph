(* A sign-in is verified only in the browser that started it, and it restarts at most one time. *)

module Oth_abb = Oth_abb.Make (Abb)
module State = Terrat_oauth_state
module Answer = Browser.Answer
module Started = Browser.Started

let authorize_uri ~state =
  Uri.add_query_params'
    (Uri.of_string "https://vcs.example.com/authorize")
    [ ("client_id", "client"); ("state", state) ]

let start () = Started.of_answer (Answer.of_ctx (State.start ~authorize_uri (Browser.ctx ())))

module Signed_in = struct
  (* The installation that [login] received. *)
  type t = Installation of Int64.t option [@@deriving show]
end

(* The answer of the callback, and what it called [login] with, if it did. *)
let callback ?cookie ?installation_id state =
  let open Abb.Future.Infix_monad in
  let signed_in = ref None in
  let login installation_id ctx =
    signed_in := Some (Signed_in.Installation installation_id);
    Abb.Future.return
      (Brtl_ctx.set_response
         (Brtl_rspnc.create
            ~headers:(Cohttp.Header.of_list [ ("set-cookie", "session=1") ])
            ~status:`See_other
            "")
         ctx)
  in
  State.callback ?installation_id ~authorize_uri ~login state (Browser.ctx ?cookie ())
  >>| fun ctx -> (Answer.of_ctx ctx, !signed_in)

let assert_signed_in ~expected actual =
  Oth.Assert.Eq.string
    ~expected:(Signed_in.show (Signed_in.Installation expected))
    ~actual:(CCOption.map_or ~default:"not signed in" Signed_in.show actual)

let assert_not_signed_in actual =
  Oth.Assert.Eq.string
    ~expected:"not signed in"
    ~actual:(CCOption.map_or ~default:"not signed in" Signed_in.show actual)

(* The second sign-in that a callback without a matching [state] starts. *)
let restart ?cookie ?installation_id state =
  let open Abb.Future.Infix_monad in
  callback ?cookie ?installation_id state
  >>| fun (answer, signed_in) ->
  assert_not_signed_in signed_in;
  Oth.Assert.Eq.int ~expected:303 ~actual:answer.Answer.status;
  Started.of_answer answer

let test_start =
  Oth_abb.test ~name:"the redirect goes to the provider and sets a host cookie" (fun () ->
      let answer = Answer.of_ctx (State.start ~authorize_uri (Browser.ctx ())) in
      let started = Started.of_answer answer in
      Oth.Assert.Eq.int ~expected:303 ~actual:answer.Answer.status;
      Oth.Assert.Eq.string
        ~expected:
          ("https://vcs.example.com/authorize?client_id=client&state=" ^ started.Started.state)
        ~actual:(Uri.to_string started.Started.location);
      Oth.Assert.String.doesnt_contain
        ~haystack:started.Started.state
        ~needle:started.Started.cookie;
      Oth.Assert.String_list.eq
        ~expected:
          [
            Printf.sprintf
              "%s=%s; Path=/; Max-Age=900; HttpOnly; Secure; SameSite=Lax"
              Browser.cookie_name
              started.Started.cookie;
          ]
        ~actual:answer.Answer.set_cookies;
      Oth.Assert.not_true (CCString.equal started.Started.cookie (start ()).Started.cookie);
      Abb.Future.return ())

let test_same_browser =
  Oth_abb.test ~name:"the browser that started the sign-in signs in" (fun () ->
      let open Abb.Future.Infix_monad in
      let started = start () in
      callback ~cookie:started.Started.cookie (Some started.Started.state)
      >>| fun (answer, signed_in) ->
      assert_signed_in ~expected:None signed_in;
      Oth.Assert.String_list.eq
        ~expected:
          [
            "session=1";
            Browser.cookie_name ^ "=; Path=/; Max-Age=-1; HttpOnly; Secure; SameSite=Lax";
          ]
        ~actual:answer.Answer.set_cookies;
      ())

let test_other_browser =
  Oth_abb.test ~name:"a state of another browser does not sign in" (fun () ->
      let open Abb.Future.Infix_monad in
      let state = Some (start ()).Started.state in
      restart state >>= fun _ -> restart ~cookie:(start ()).Started.cookie state >>| fun _ -> ())

let test_malformed =
  Oth_abb.test ~name:"a malformed state does not sign in" (fun () ->
      Abbs_fc.List.iter
        ~f:(fun state ->
          let open Abb.Future.Infix_monad in
          restart ~cookie:(start ()).Started.cookie state >>| fun _ -> ())
        [
          None;
          Some "";
          Some "gitlab_login";
          Some "first";
          Some "first.";
          Some "other.hash";
          Some "retry.hash.no-number";
          Some "a.b.c.d";
        ])

let test_restart_signs_in =
  Oth_abb.test ~name:"the second sign-in signs in and keeps the installation" (fun () ->
      let open Abb.Future.Infix_monad in
      let check ?installation_id ~expected started =
        callback ?installation_id ~cookie:started.Started.cookie (Some started.Started.state)
        >>| fun (_, signed_in) -> assert_signed_in ~expected signed_in
      in
      restart None
      >>= check ~expected:None
      >>= fun () ->
      restart ~installation_id:42L None
      >>= check ~expected:(Some 42L)
      >>= fun () ->
      restart ~installation_id:42L None >>= check ~installation_id:7L ~expected:(Some 7L))

let test_gives_up =
  Oth_abb.test ~name:"a second mismatch is an error page" (fun () ->
      let open Abb.Future.Infix_monad in
      let check ?cookie started =
        callback ?cookie (Some started.Started.state)
        >>| fun (answer, signed_in) ->
        assert_not_signed_in signed_in;
        Oth.Assert.Eq.int ~expected:400 ~actual:answer.Answer.status;
        Oth.Assert.String_list.eq ~expected:[] ~actual:answer.Answer.set_cookies
      in
      restart None
      >>= check
      >>= fun () ->
      restart ~installation_id:42L None >>= check ~cookie:(start ()).Started.cookie >>| fun () -> ())

let () =
  Mirage_crypto_rng_unix.use_default ();
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Abb.Future.return (Ok ()))
    ~teardown:(fun _ -> Abb.Future.return ())
    (fun _ ->
      Oth_abb.serial
        [
          test_start;
          test_same_browser;
          test_other_browser;
          test_malformed;
          test_restart_signs_in;
          test_gives_up;
        ])

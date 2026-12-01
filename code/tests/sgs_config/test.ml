(* The whole config is printed to stdout at startup (see Sgs_cli.server), so any secret reachable
   from it lands in the logs of every deployment. *)

let private_key = "-----BEGIN PRIVATE KEY-----MIIEvQIBADANBgkqh-----END PRIVATE KEY-----"

let service_account_json =
  Printf.sprintf
    {|{"type":"service_account","project_id":"p","private_key":"%s","client_email":"sa@p.iam.gserviceaccount.com"}|}
    private_key

let set_env () =
  CCList.iter
    (fun (k, v) -> Unix.putenv k v)
    [
      ("STATEGRAPH_UI_BASE", "https://example.com");
      ("DB_HOST", "localhost");
      ("DB_PORT", "5432");
      ("DB_USER", "sg");
      ("DB_PASS", "hunter2-should-not-print");
      ("DB_NAME", "sg");
      ("STATEGRAPH_OAUTH_TYPE", "google");
      ("STATEGRAPH_OAUTH_CLIENT_ID", "client-id");
      ("STATEGRAPH_OAUTH_CLIENT_SECRET", "client-secret-should-not-print");
      ("STATEGRAPH_OAUTH_COOKIE_SECRET", "0123456789abcdef");
      ("STATEGRAPH_OAUTH_GOOGLE_GROUP", "eng@example.com");
      ("STATEGRAPH_OAUTH_GOOGLE_SERVICE_ACCOUNT_JSON", service_account_json);
      ("STATEGRAPH_ORCHESTRATION_ENABLED", "");
      ("STATEGRAPH_FDW_PASSWORD", "");
    ]

(* [Unix.putenv] cannot unset a variable; [Sgs_config] reads an empty value as unset. *)
let orchestration_case ~name ~flag ~password expected =
  Oth.test ~name (fun _ ->
      set_env ();
      Unix.putenv "STATEGRAPH_ORCHESTRATION_ENABLED" flag;
      Unix.putenv "STATEGRAPH_FDW_PASSWORD" password;
      let config = Oth.Assert.ok_pp ~pp:Sgs_config.pp_err (Sgs_config.create ()) in
      Oth.Assert.Eq.bool ~expected ~actual:(Sgs_config.orchestration_enabled config))

(* An OIDC sign-in with STATEGRAPH_OAUTH_OIDC_EXTRA_SCOPE set to [extra_scope] and
   STATEGRAPH_OAUTH_OIDC_GROUPS_CLAIM to [groups_claim]. *)
let set_oidc_env ?(extra_scope = "") ?(groups_claim = "") () =
  set_env ();
  CCList.iter
    (fun (k, v) -> Unix.putenv k v)
    [
      ("STATEGRAPH_OAUTH_TYPE", "oidc");
      ("STATEGRAPH_OAUTH_OIDC_ISSUER_URL", "https://idp.example.com");
      ("STATEGRAPH_OAUTH_OIDC_EXTRA_SCOPE", extra_scope);
      ("STATEGRAPH_OAUTH_OIDC_GROUPS_CLAIM", groups_claim);
    ]

(* The extra scopes and the groups claim of the OIDC sign-in that [config] configures. *)
let oidc_settings config =
  let provider =
    CCOption.map (fun c -> c.Sgs_config.oauth2_provider) (Sgs_config.oauth2 config)
    |> Oth.Assert.some
  in
  match provider with
  | Sgs_config.Oidc
      { oidc_issuer_url = _; oidc_extra_scopes; oidc_groups_claim; auth0_rp_logout = _ } ->
      (oidc_extra_scopes, oidc_groups_claim)
  | Sgs_config.Google _ | Sgs_config.Github _ -> Oth.Assert.false_ "not an OIDC sign-in"

let test =
  Oth.serial
    [
      orchestration_case
        ~name:"orchestration is off with no flag and no FDW password"
        ~flag:""
        ~password:""
        false;
      orchestration_case
        ~name:"orchestration is on with no flag and an FDW password"
        ~flag:""
        ~password:"stategraph_mql"
        true;
      orchestration_case
        ~name:"orchestration is off when the flag is false"
        ~flag:"false"
        ~password:"stategraph_mql"
        false;
      orchestration_case
        ~name:"orchestration is on when the flag is true"
        ~flag:"true"
        ~password:"stategraph_mql"
        true;
      Oth.test ~name:"an explicit true with no FDW password is a config error" (fun _ ->
          set_env ();
          Unix.putenv "STATEGRAPH_ORCHESTRATION_ENABLED" "true";
          Unix.putenv "STATEGRAPH_FDW_PASSWORD" "";
          match Sgs_config.create () with
          | Ok _ -> Oth.Assert.false_ "config loaded without the FDW password"
          | Error (`Key_error "STATEGRAPH_FDW_PASSWORD") -> ()
          | Error err -> Oth.Assert.false_ (Sgs_config.show_err err));
      Oth.test ~name:"a DB_PORT that is not an integer is a config error" (fun _ ->
          set_env ();
          Unix.putenv "DB_PORT" "not-a-port";
          match Sgs_config.create () with
          | Ok _ -> Oth.Assert.false_ "config loaded with an invalid DB_PORT"
          | Error (`Key_error "DB_PORT") -> ()
          | Error err -> Oth.Assert.false_ (Sgs_config.show_err err));
      Oth.test ~name:"GitHub sign-in reads its comma-separated organizations" (fun _ ->
          set_env ();
          Unix.putenv "STATEGRAPH_OAUTH_TYPE" "github";
          Unix.putenv "STATEGRAPH_OAUTH_GITHUB_ORG" " acme, ,acme-labs ";
          let config = Oth.Assert.ok_pp ~pp:Sgs_config.pp_err (Sgs_config.create ()) in
          let provider =
            CCOption.map (fun c -> c.Sgs_config.oauth2_provider) (Sgs_config.oauth2 config)
            |> Oth.Assert.some
          in
          match provider with
          | Sgs_config.Github { github_orgs } ->
              Oth.Assert.String_list.eq
                ~expected:[ "acme"; "acme-labs" ]
                ~actual:(Sln_list.Non_empty.to_list github_orgs)
          | Sgs_config.Google _ | Sgs_config.Oidc _ -> Oth.Assert.false_ "not a GitHub sign-in");
      Oth.test ~name:"GitHub sign-in without an organization is a config error" (fun _ ->
          CCList.iter
            (fun orgs ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_TYPE" "github";
              Unix.putenv "STATEGRAPH_OAUTH_GITHUB_ORG" orgs;
              let (`Key_error key) = Sgs_config.create () |> Oth.Assert.error in
              Oth.Assert.String.contains ~haystack:key ~needle:"STATEGRAPH_OAUTH_GITHUB_ORG")
            [ ""; " , " ]);
      Oth.test ~name:"OIDC sign-in reads its whitespace-separated extra scopes" (fun _ ->
          set_oidc_env ~extra_scope:" groups\troles\n" ();
          let config = Oth.Assert.ok (Sgs_config.create ()) in
          Oth.Assert.String_list.eq
            ~expected:[ "groups"; "roles" ]
            ~actual:(fst (oidc_settings config));
          ());
      Oth.test ~name:"OIDC sign-in with a blank extra scope adds no scope" (fun _ ->
          CCList.iter
            (fun scope ->
              set_oidc_env ~extra_scope:scope ();
              let config = Oth.Assert.ok (Sgs_config.create ()) in
              Oth.Assert.List.empty (fst (oidc_settings config)))
            [ ""; "  " ];
          ());
      Oth.test ~name:"OIDC sign-in reads its groups claim" (fun _ ->
          set_oidc_env ~groups_claim:"cognito:groups" ();
          let config = Oth.Assert.ok (Sgs_config.create ()) in
          Oth.Assert.Eq.string ~expected:"cognito:groups" ~actual:(snd (oidc_settings config));
          ());
      Oth.test ~name:"OIDC sign-in without a groups claim reads groups" (fun _ ->
          set_oidc_env ();
          let config = Oth.Assert.ok (Sgs_config.create ()) in
          Oth.Assert.Eq.string ~expected:"groups" ~actual:(snd (oidc_settings config));
          ());
      Oth.test ~name:"startup config print masks the Google service account key" (fun _ ->
          set_env ();
          let config = Oth.Assert.ok_pp ~pp:Sgs_config.pp_err (Sgs_config.create ()) in
          let shown = Sgs_config.show config in
          Oth.Assert.String.doesnt_contain ~haystack:shown ~needle:private_key;
          Oth.Assert.String.doesnt_contain ~haystack:shown ~needle:"client_email";
          (* Still shows whether one is configured, just not its contents. *)
          Oth.Assert.String.contains
            ~haystack:shown
            ~needle:"google_service_account_json = (Some <opaque>)");
      Oth.test ~name:"startup config print masks the other secrets too" (fun _ ->
          set_env ();
          let config = Oth.Assert.ok_pp ~pp:Sgs_config.pp_err (Sgs_config.create ()) in
          let shown = Sgs_config.show config in
          Oth.Assert.String.doesnt_contain ~haystack:shown ~needle:"hunter2-should-not-print";
          Oth.Assert.String.doesnt_contain ~haystack:shown ~needle:"client-secret-should-not-print");
    ]

let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> test)

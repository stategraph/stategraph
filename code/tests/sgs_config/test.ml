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
      ("STATEGRAPH_OAUTH_GROUPS_TTL_MINUTES", "");
      ("STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES", "");
      ("STATEGRAPH_OAUTH_GROUPS_GRACE_HOURS", "");
      ("STATEGRAPH_OAUTH_GROUPS_TENANTS_GRACE_HOURS", "");
    ]

(* [Unix.putenv] cannot unset a variable; [Sgs_config] reads an empty value as unset. *)
let orchestration_case ~name ~flag expected =
  Oth.test ~name (fun _ ->
      set_env ();
      Unix.putenv "STATEGRAPH_ORCHESTRATION_ENABLED" flag;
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

(* The groups lifetime, in minutes, of the OAuth configuration of [config]. *)
let groups_ttl config =
  let config = Oth.Assert.ok_pp ~pp:Sgs_config.pp_err config in
  Duration.to_min (Sgs_config.Tenant_durations.default (Sgs_config.groups_ttl config))

(* The groups grace, in hours, of [config]. *)
let groups_grace config =
  let config = Oth.Assert.ok_pp ~pp:Sgs_config.pp_err config in
  Duration.to_hour (Sgs_config.Tenant_durations.default (Sgs_config.groups_grace config))

(* The tenant durations of [config] that [durations] selects, as [id:<uuid>=<count>] or
   [name:<name>=<count>], counted by [to_count]. *)
let tenant_durations ~durations ~to_count config =
  let config = Oth.Assert.ok_pp ~pp:Sgs_config.pp_err config in
  CCList.map
    (fun (tenant, duration) ->
      let tenant =
        match tenant with
        | Sgs_config.Tenant_durations.Tenant.Id id -> "id:" ^ Uuidm.to_string id
        | Sgs_config.Tenant_durations.Tenant.Name name -> "name:" ^ name
      in
      Printf.sprintf "%s=%d" tenant (to_count duration))
    (Sgs_config.Tenant_durations.tenants (durations config))

(* The tenant lifetimes of [config], in minutes. *)
let tenant_ttls = tenant_durations ~durations:Sgs_config.groups_ttl ~to_count:Duration.to_min

(* The tenant graces of [config], in hours. *)
let tenant_graces = tenant_durations ~durations:Sgs_config.groups_grace ~to_count:Duration.to_hour
let tenant_id = "3f2a6c9e-4b1d-4e8a-9c7f-1d2e3f4a5b6c"

let test =
  Oth.serial
    [
      (* RFD 3223, "The orchestration switch": on unless false. *)
      orchestration_case ~name:"orchestration is on with no flag" ~flag:"" true;
      orchestration_case ~name:"orchestration is off when the flag is false" ~flag:"false" false;
      orchestration_case ~name:"orchestration is off when the flag is 0" ~flag:"0" false;
      orchestration_case ~name:"orchestration is on when the flag is true" ~flag:"true" true;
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
      Oth.test ~name:"the groups lifetime is 60 minutes when unset or empty" (fun _ ->
          CCList.iter
            (fun ttl ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_GROUPS_TTL_MINUTES" ttl;
              Oth.Assert.Eq.int ~expected:60 ~actual:(groups_ttl (Sgs_config.create ())))
            [ ""; " " ];
          ());
      Oth.test ~name:"the groups lifetime is read in minutes, from 5 to 10080" (fun _ ->
          CCList.iter
            (fun (ttl, expected) ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_GROUPS_TTL_MINUTES" ttl;
              Oth.Assert.Eq.int ~expected ~actual:(groups_ttl (Sgs_config.create ())))
            [ (" 30 ", 30); ("5", 5); ("10080", 10080) ];
          ());
      Oth.test ~name:"the groups lifetime is read without OAuth" (fun _ ->
          set_env ();
          Unix.putenv "STATEGRAPH_OAUTH_TYPE" "";
          Unix.putenv "STATEGRAPH_OAUTH_GROUPS_TTL_MINUTES" "45";
          let config = Oth.Assert.ok_pp ~pp:Sgs_config.pp_err (Sgs_config.create ()) in
          Oth.Assert.true_ (CCOption.is_none (Sgs_config.oauth2 config));
          Oth.Assert.Eq.int
            ~expected:45
            ~actual:
              (Duration.to_min (Sgs_config.Tenant_durations.default (Sgs_config.groups_ttl config)));
          ());
      Oth.test
        ~name:"a groups lifetime outside 5 to 10080 minutes or not an integer is a config error"
        (fun _ ->
          CCList.iter
            (fun ttl ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_GROUPS_TTL_MINUTES" ttl;
              let (`Key_error key) = Sgs_config.create () |> Oth.Assert.error in
              Oth.Assert.String.contains ~haystack:key ~needle:"STATEGRAPH_OAUTH_GROUPS_TTL_MINUTES")
            [ "4"; "10081"; "0"; "-60"; "1h"; "60.5" ];
          ());
      Oth.test ~name:"the tenants' groups lifetimes are read by id or by name" (fun _ ->
          CCList.iter
            (fun (value, expected) ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES" value;
              Oth.Assert.String_list.eq ~expected ~actual:(tenant_ttls (Sgs_config.create ())))
            [
              ("", []);
              (" ", []);
              ( Printf.sprintf " Default=30\t%s=120 \n" tenant_id,
                [ "name:Default=30"; Printf.sprintf "id:%s=120" tenant_id ] );
              (* The last [=] separates the minutes. *)
              ("a=b=15", [ "name:a=b=15" ]);
            ];
          ());
      Oth.test ~name:"a tenant's groups lifetime set by id wins over the one set by name" (fun _ ->
          let id = Oth.Assert.some (Uuidm.of_string tenant_id) in
          let ttls =
            Sgs_config.Tenant_durations.make
              ~tenants:
                [
                  (Sgs_config.Tenant_durations.Tenant.Name "Default", Duration.of_min 30);
                  (Sgs_config.Tenant_durations.Tenant.Id id, Duration.of_min 120);
                ]
              (Duration.of_min 60)
          in
          let minutes ~id ~name =
            CCOption.map Duration.to_min (Sgs_config.Tenant_durations.of_tenant ttls ~id ~name)
          in
          let other = Oth.Assert.some (Uuidm.of_string "00000000-0000-4000-8000-000000000000") in
          Oth.Assert.Eq.option
            ~eq:CCInt.equal
            ~pp:Format.pp_print_int
            ~expected:(Some 120)
            ~actual:(minutes ~id ~name:"Default");
          Oth.Assert.Eq.option
            ~eq:CCInt.equal
            ~pp:Format.pp_print_int
            ~expected:(Some 30)
            ~actual:(minutes ~id:other ~name:"Default");
          Oth.Assert.Eq.option
            ~eq:CCInt.equal
            ~pp:Format.pp_print_int
            ~expected:None
            ~actual:(minutes ~id:other ~name:"Other");
          ());
      Oth.test
        ~name:
          "a tenants' groups lifetime that is malformed, out of bounds or repeated is a config \
           error"
        (fun _ ->
          CCList.iter
            (fun value ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES" value;
              let (`Key_error key) = Sgs_config.create () |> Oth.Assert.error in
              Oth.Assert.String.contains
                ~haystack:key
                ~needle:"STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES")
            [
              "Default";
              "=30";
              "Default=";
              "Default=4";
              "Default=10081";
              "Default=1h";
              "Default=30 Default=45";
              Printf.sprintf "%s=30 %s=45" tenant_id tenant_id;
            ];
          ());
      Oth.test ~name:"a tenant specified twice is named as the configuration writes it" (fun _ ->
          CCList.iter
            (fun (value, tenant) ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES" value;
              let (`Key_error msg) = Sgs_config.create () |> Oth.Assert.error in
              Oth.Assert.Eq.string
                ~expected:
                  (Printf.sprintf
                     "STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES: Tenant \"%s\" is specified more \
                      than once"
                     tenant)
                ~actual:msg)
            [
              ("Default=30 Default=45", "Default");
              (Printf.sprintf "%s=30 %s=45" tenant_id tenant_id, tenant_id);
            ];
          ());
      Oth.test ~name:"the groups grace is 24 hours when unset or empty" (fun _ ->
          CCList.iter
            (fun grace ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_GROUPS_GRACE_HOURS" grace;
              Oth.Assert.Eq.int ~expected:24 ~actual:(groups_grace (Sgs_config.create ())))
            [ ""; " " ];
          ());
      Oth.test ~name:"the groups grace is read in hours, from 0 to 168" (fun _ ->
          CCList.iter
            (fun (grace, expected) ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_GROUPS_GRACE_HOURS" grace;
              Oth.Assert.Eq.int ~expected ~actual:(groups_grace (Sgs_config.create ())))
            [ (" 12 ", 12); ("0", 0); ("168", 168) ];
          ());
      Oth.test
        ~name:"a groups grace outside 0 to 168 hours or not an integer is a config error"
        (fun _ ->
          CCList.iter
            (fun grace ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_GROUPS_GRACE_HOURS" grace;
              let (`Key_error key) = Sgs_config.create () |> Oth.Assert.error in
              Oth.Assert.String.contains ~haystack:key ~needle:"STATEGRAPH_OAUTH_GROUPS_GRACE_HOURS")
            [ "-1"; "169"; "1d"; "1.5" ];
          ());
      Oth.test ~name:"the tenants' groups graces are read in hours, by id or by name" (fun _ ->
          CCList.iter
            (fun (value, expected) ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_GROUPS_TENANTS_GRACE_HOURS" value;
              Oth.Assert.String_list.eq ~expected ~actual:(tenant_graces (Sgs_config.create ())))
            [
              ("", []);
              ( Printf.sprintf "Default=0 %s=48" tenant_id,
                [ "name:Default=0"; Printf.sprintf "id:%s=48" tenant_id ] );
            ];
          ());
      Oth.test
        ~name:
          "a tenants' groups grace that is malformed, out of bounds or repeated is a config error"
        (fun _ ->
          CCList.iter
            (fun value ->
              set_env ();
              Unix.putenv "STATEGRAPH_OAUTH_GROUPS_TENANTS_GRACE_HOURS" value;
              let (`Key_error key) = Sgs_config.create () |> Oth.Assert.error in
              Oth.Assert.String.contains
                ~haystack:key
                ~needle:"STATEGRAPH_OAUTH_GROUPS_TENANTS_GRACE_HOURS")
            [ "Default"; "Default=-1"; "Default=169"; "Default=1d"; "Default=0 Default=1" ];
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
      Oth.test ~name:"the authority of a URL is its host, with its port when it names one" (fun _ ->
          Oth.Assert.Eq.string
            ~expected:"app.example.com:8443"
            ~actual:(Sgs_config.authority_of_url "https://app.example.com:8443/ui");
          Oth.Assert.Eq.string
            ~expected:"app.example.com"
            ~actual:(Sgs_config.authority_of_url "https://app.example.com/ui");
          Oth.Assert.Eq.string ~expected:"" ~actual:(Sgs_config.authority_of_url "/ui");
          Oth.Assert.Eq.string
            ~expected:"localhost"
            ~actual:(Sgs_config.authority_of_url ~default_host:"localhost" "/ui"));
    ]

let () = Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> test)

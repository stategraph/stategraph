(* [Unix.putenv] cannot remove a variable, and the config reads an empty value as unset, so "" is
   how a case says a variable is not set. *)
let unset = ""

let base_env =
  [
    ("DB_HOST", "localhost");
    ("DB_NAME", "terrateam");
    ("DB_PASS", "terrateam");
    ("DB_USER", "terrateam");
    ("TERRAT_API_BASE", "https://app.example.com/api");
    ("TERRAT_PYTHON_EXEC", "/usr/bin/python3");
  ]

let config ~stategraph_ui_base ~terrat_ui_base ~terrat_web_base_url =
  CCList.iter
    (fun (k, v) -> Unix.putenv k v)
    (base_env
    @ [
        ("STATEGRAPH_UI_BASE", stategraph_ui_base);
        ("TERRAT_UI_BASE", terrat_ui_base);
        ("TERRAT_WEB_BASE_URL", terrat_web_base_url);
      ]);
  Oth.Assert.ok_show ~show:Terrat_config.show_err (Terrat_config.create ())

let assert_base ~expected config brand =
  Oth.Assert.Eq.string ~expected ~actual:(Uri.to_string (Terrat_config.web_base_url config brand))

let test_brand_picks_its_own_base =
  Oth.test ~tags:[ "brand" ] ~name:"each brand links to its own console" (fun _ ->
      let config =
        config
          ~stategraph_ui_base:"https://app.stategraph.cloud"
          ~terrat_ui_base:"https://app.terrateam.io"
          ~terrat_web_base_url:"https://legacy.example.com"
      in
      assert_base ~expected:"https://app.stategraph.cloud" config Terrat_brand.Stategraph;
      assert_base ~expected:"https://app.terrateam.io" config Terrat_brand.Terrateam;
      ())

let test_falls_back_to_web_base_url =
  Oth.test ~tags:[ "brand" ] ~name:"a brand with no console of its own keeps the web base" (fun _ ->
      let config =
        config
          ~stategraph_ui_base:unset
          ~terrat_ui_base:"https://app.terrateam.io"
          ~terrat_web_base_url:"https://legacy.example.com"
      in
      assert_base ~expected:"https://legacy.example.com" config Terrat_brand.Stategraph;
      assert_base ~expected:"https://app.terrateam.io" config Terrat_brand.Terrateam;
      ())

let test_default_web_base_url =
  Oth.test ~tags:[ "brand" ] ~name:"the web base defaults to the Terrateam console" (fun _ ->
      let config =
        config
          ~stategraph_ui_base:unset
          ~terrat_ui_base:"https://app.terrateam.io"
          ~terrat_web_base_url:unset
      in
      assert_base ~expected:"https://app.terrateam.io" config Terrat_brand.Stategraph;
      ())

(* TERRAT_UI_BASE ends in a slash in Terrateam production, and a base is joined
   with a path. *)
let test_trailing_slash =
  Oth.test ~tags:[ "brand" ] ~name:"a base carries no trailing slash" (fun _ ->
      let config =
        config
          ~stategraph_ui_base:"https://app.stategraph.cloud//"
          ~terrat_ui_base:"https://app.terrateam.io/"
          ~terrat_web_base_url:"https://legacy.example.com/"
      in
      assert_base ~expected:"https://app.stategraph.cloud" config Terrat_brand.Stategraph;
      assert_base ~expected:"https://app.terrateam.io" config Terrat_brand.Terrateam;
      Oth.Assert.Eq.string
        ~expected:"https://app.terrateam.io/i/7/runs/ab-cd"
        ~actual:
          (Terrat_config.rebrand_url
             config
             Terrat_brand.Terrateam
             "https://legacy.example.com/i/7/runs/ab-cd");
      ())

let test_rebrand_url =
  Oth.test ~tags:[ "brand" ] ~name:"rebrand_url moves a link to the brand's console" (fun _ ->
      let config =
        config
          ~stategraph_ui_base:"https://app.stategraph.cloud"
          ~terrat_ui_base:"https://app.terrateam.io"
          ~terrat_web_base_url:"https://legacy.example.com"
      in
      Oth.Assert.Eq.string
        ~expected:"https://app.stategraph.cloud/i/7/runs/ab-cd"
        ~actual:
          (Terrat_config.rebrand_url
             config
             Terrat_brand.Stategraph
             "https://legacy.example.com/i/7/runs/ab-cd");
      (* A link read back from the forge already opens on a brand's console. It
         is published again unchanged, so it keeps one base. *)
      Oth.Assert.Eq.string
        ~expected:"https://app.terrateam.io/i/7/runs/ab-cd"
        ~actual:
          (Terrat_config.rebrand_url
             config
             Terrat_brand.Terrateam
             "https://app.terrateam.io/i/7/runs/ab-cd");
      (* GitLab publishes no link at all. *)
      Oth.Assert.Eq.string
        ~expected:""
        ~actual:(Terrat_config.rebrand_url config Terrat_brand.Terrateam "");
      ())

let () = Mirage_crypto_rng_unix.use_default ()
let pem = X509.Private_key.encode_pem (`RSA (Mirage_crypto_pk.Rsa.generate ~bits:2048 ()))

let stored ?(pem = pem) () =
  Terrat_config.github_of_stored
    ~app_id:"42"
    ~pem
    ~client_id:"Iv1.stored"
    ~client_secret:"stored-secret"
    ~webhook_secret:"stored-webhook"
    ~app_url:"https://github.com/apps/stored"

let test_github_of_stored =
  Oth.test ~tags:[ "github_app" ] ~name:"a stored App row decodes into the GitHub config" (fun _ ->
      let github = Oth.Assert.ok_show ~show:Terrat_config.show_err (stored ()) in
      Oth.Assert.Eq.string ~expected:"42" ~actual:(Terrat_config.Github.app_id github);
      Oth.Assert.Eq.string
        ~expected:"Iv1.stored"
        ~actual:(Terrat_config.Github.app_client_id github);
      Oth.Assert.Eq.string_option
        ~expected:(Some "stored-webhook")
        ~actual:(Terrat_config.Github.webhook_secret github);
      Oth.Assert.Eq.string
        ~expected:"https://github.com/apps/stored"
        ~actual:(Uri.to_string (Terrat_config.Github.app_url github));
      ())

let test_github_of_stored_bad_pem =
  Oth.test
    ~tags:[ "github_app" ]
    ~name:"a stored App row with a bad PEM is a config error"
    (fun _ ->
      match stored ~pem:"not a pem" () with
      | Error (`Bad_pem _) -> ()
      | Ok _ -> Oth.Assert.false_ "a bad PEM decoded"
      | Error err -> Oth.Assert.false_ (Terrat_config.show_err err))

let retention_key_error = "TERRAT_REPO_TREE_RETENTION_DAYS: must be an integer of at least 1"

(* [config] reads the process environment, so the variable stays set for the tests that
   follow: each one sets it explicitly, and no test runs after this block. *)
let retention_config () =
  config
    ~stategraph_ui_base:"https://app.stategraph.cloud"
    ~terrat_ui_base:"https://app.terrateam.io"
    ~terrat_web_base_url:"https://legacy.example.com"

let assert_retention_key_error () =
  match Terrat_config.create () with
  | Error (`Key_error msg) -> Oth.Assert.Eq.string ~expected:retention_key_error ~actual:msg
  | Ok _ -> Oth.Assert.false_ "an invalid retention day count was accepted"
  | Error err -> Oth.Assert.false_ (Terrat_config.show_err err)

let test_retention_days_empty =
  Oth.test
    ~tags:[ "retention" ]
    ~name:"an empty TERRAT_REPO_TREE_RETENTION_DAYS reads as unset"
    (fun _ ->
      Unix.putenv "TERRAT_REPO_TREE_RETENTION_DAYS" unset;
      Oth.Assert.Eq.int
        ~expected:7
        ~actual:(Terrat_config.repo_tree_retention_days (retention_config ())))

let test_retention_days_passthrough =
  Oth.test
    ~tags:[ "retention" ]
    ~name:"a valid TERRAT_REPO_TREE_RETENTION_DAYS passes through"
    (fun _ ->
      Unix.putenv "TERRAT_REPO_TREE_RETENTION_DAYS" "8";
      Oth.Assert.Eq.int
        ~expected:8
        ~actual:(Terrat_config.repo_tree_retention_days (retention_config ())))

let test_retention_days_zero =
  Oth.test
    ~tags:[ "retention" ]
    ~name:"a TERRAT_REPO_TREE_RETENTION_DAYS of 0 is a config error"
    (fun _ ->
      Unix.putenv "TERRAT_REPO_TREE_RETENTION_DAYS" "0";
      assert_retention_key_error ())

let test_retention_days_negative =
  Oth.test
    ~tags:[ "retention" ]
    ~name:"a TERRAT_REPO_TREE_RETENTION_DAYS of -4 is a config error"
    (fun _ ->
      Unix.putenv "TERRAT_REPO_TREE_RETENTION_DAYS" "-4";
      assert_retention_key_error ())

let test_retention_days_not_an_integer =
  Oth.test
    ~tags:[ "retention" ]
    ~name:"a TERRAT_REPO_TREE_RETENTION_DAYS that is not an integer is a config error"
    (fun _ ->
      Unix.putenv "TERRAT_REPO_TREE_RETENTION_DAYS" "abc";
      assert_retention_key_error ())

(* Each case sets every variable it reads, because [config] reads the process environment and the
   earlier cases leave theirs set. *)
let installation_retention ~mode ~days ~notice_days =
  Unix.putenv "TERRAT_REPO_TREE_RETENTION_DAYS" unset;
  Unix.putenv "TERRAT_INSTALLATION_RETENTION" mode;
  Unix.putenv "TERRAT_INSTALLATION_RETENTION_DAYS" days;
  Unix.putenv "TERRAT_INSTALLATION_RETENTION_NOTICE_DAYS" notice_days;
  Terrat_config.create ()

let assert_installation_retention_key_error ~expected r =
  match r with
  | Error (`Key_error msg) -> Oth.Assert.Eq.string ~expected ~actual:msg
  | Ok _ -> Oth.Assert.false_ "an invalid installation retention was accepted"
  | Error err -> Oth.Assert.false_ (Terrat_config.show_err err)

let test_installation_retention_default =
  Oth.test
    ~tags:[ "retention" ]
    ~name:"an unset TERRAT_INSTALLATION_RETENTION is off, with 30 days and 7 notice days"
    (fun _ ->
      let module R = Terrat_config.Installation_retention in
      let config =
        Oth.Assert.ok_show
          ~show:Terrat_config.show_err
          (installation_retention ~mode:unset ~days:unset ~notice_days:unset)
      in
      let retention = Terrat_config.installation_retention config in
      Oth.Assert.true_
        (match R.mode retention with
        | R.Off -> true
        | R.Schedule | R.Delete -> false);
      Oth.Assert.Eq.int ~expected:30 ~actual:(R.days retention);
      Oth.Assert.Eq.int ~expected:7 ~actual:(R.notice_days retention))

let test_installation_retention_delete =
  Oth.test
    ~tags:[ "retention" ]
    ~name:"TERRAT_INSTALLATION_RETENTION=delete passes its days through"
    (fun _ ->
      let module R = Terrat_config.Installation_retention in
      let config =
        Oth.Assert.ok_show
          ~show:Terrat_config.show_err
          (installation_retention ~mode:"delete" ~days:"45" ~notice_days:"0")
      in
      let retention = Terrat_config.installation_retention config in
      Oth.Assert.true_
        (match R.mode retention with
        | R.Delete -> true
        | R.Off | R.Schedule -> false);
      Oth.Assert.Eq.int ~expected:45 ~actual:(R.days retention);
      Oth.Assert.Eq.int ~expected:0 ~actual:(R.notice_days retention))

let test_installation_retention_bad_mode =
  Oth.test
    ~tags:[ "retention" ]
    ~name:"an unknown TERRAT_INSTALLATION_RETENTION is a config error"
    (fun _ ->
      assert_installation_retention_key_error
        ~expected:"TERRAT_INSTALLATION_RETENTION: must be off, schedule or delete"
        (installation_retention ~mode:"purge" ~days:unset ~notice_days:unset))

let test_installation_retention_zero_days =
  Oth.test
    ~tags:[ "retention" ]
    ~name:"a TERRAT_INSTALLATION_RETENTION_DAYS of 0 is a config error"
    (fun _ ->
      assert_installation_retention_key_error
        ~expected:"TERRAT_INSTALLATION_RETENTION_DAYS: must be an integer of at least 1"
        (installation_retention ~mode:"schedule" ~days:"0" ~notice_days:unset))

let test_with_github =
  Oth.test ~tags:[ "github_app" ] ~name:"with_github puts the stored App in the config" (fun _ ->
      let config =
        config
          ~stategraph_ui_base:"https://console.example.com"
          ~terrat_ui_base:unset
          ~terrat_web_base_url:unset
      in
      Oth.Assert.none (Terrat_config.github config);
      let github = Oth.Assert.ok_show ~show:Terrat_config.show_err (stored ()) in
      let config = Terrat_config.with_github config github in
      let github = Oth.Assert.some (Terrat_config.github config) in
      Oth.Assert.Eq.string ~expected:"42" ~actual:(Terrat_config.Github.app_id github);
      ())

(* [of_env] gives the configuration its own view of the environment, so these cases do not
   depend on what the process environment holds. *)
let github_of_env extra =
  let env =
    base_env
    @ [
        ("STATEGRAPH_UI_BASE", "https://console.example.com");
        ("TERRAT_UI_BASE", unset);
        ("TERRAT_WEB_BASE_URL", unset);
        ("GITHUB_APP_ID", "42");
        ("GITHUB_APP_PEM", pem);
        ("GITHUB_APP_CLIENT_ID", "Iv1.test");
        ("GITHUB_APP_CLIENT_SECRET", "secret");
      ]
    @ extra
  in
  let getenv key = CCList.Assoc.get ~eq:CCString.equal key env in
  Terrat_config.of_env getenv

let github_of_env_ok extra =
  let config = Oth.Assert.ok_show ~show:Terrat_config.show_err (github_of_env extra) in
  Oth.Assert.some (Terrat_config.github config)

let test_rate_limit_defaults =
  Oth.test
    ~tags:[ "github_app" ]
    ~name:"an unset rate-limit knob is 10 seconds of ceiling and a 5 second log threshold"
    (fun _ ->
      let github = github_of_env_ok [] in
      Oth.Assert.true_ (CCFloat.equal (Terrat_config.Github.rate_limit_max_wait github) 10.0);
      Oth.Assert.true_
        (CCFloat.equal (Terrat_config.Github.rate_limit_log_wait_threshold github) 5.0))

let test_rate_limit_passthrough =
  Oth.test
    ~tags:[ "github_app" ]
    ~name:"a rate-limit knob set in the environment passes through"
    (fun _ ->
      let github =
        github_of_env_ok
          [
            ("GITHUB_RATE_LIMIT_MAX_WAIT", "3.5"); ("GITHUB_RATE_LIMIT_LOG_WAIT_THRESHOLD", "1.25");
          ]
      in
      Oth.Assert.true_ (CCFloat.equal (Terrat_config.Github.rate_limit_max_wait github) 3.5);
      Oth.Assert.true_
        (CCFloat.equal (Terrat_config.Github.rate_limit_log_wait_threshold github) 1.25))

(* A rejected knob fails with the full sentence naming its key, never the bare key
   that an unset required key carries. *)
let assert_knob_rejected ~expected_key r =
  match r with
  | Error (`Key_error msg) ->
      Oth.Assert.Eq.string
        ~expected:(Printf.sprintf "%s: must be a positive number" expected_key)
        ~actual:msg
  | Ok _ -> Oth.Assert.false_ "an invalid rate-limit knob was accepted"
  | Error err -> Oth.Assert.false_ (Terrat_config.show_err err)

let test_rate_limit_max_wait_not_a_positive_number =
  Oth.test
    ~tags:[ "github_app" ]
    ~name:"a GITHUB_RATE_LIMIT_MAX_WAIT that is not a positive number is a config error"
    (fun _ ->
      assert_knob_rejected
        ~expected_key:"GITHUB_RATE_LIMIT_MAX_WAIT"
        (github_of_env [ ("GITHUB_RATE_LIMIT_MAX_WAIT", "soon") ]))

(* One rejection per knob per defeating value: -1 and 0 fail the range, nan and
   1e999 parse but fail the finiteness check. *)
let knob_rejections =
  CCList.map
    (fun (key, value) ->
      (Printf.sprintf "a %s of %s is a config error" key value, key, [ (key, value) ]))
    [
      ("GITHUB_RATE_LIMIT_MAX_WAIT", "-1");
      ("GITHUB_RATE_LIMIT_MAX_WAIT", "0");
      ("GITHUB_RATE_LIMIT_MAX_WAIT", "nan");
      ("GITHUB_RATE_LIMIT_MAX_WAIT", "1e999");
      ("GITHUB_RATE_LIMIT_LOG_WAIT_THRESHOLD", "-1");
      ("GITHUB_RATE_LIMIT_LOG_WAIT_THRESHOLD", "0");
      ("GITHUB_RATE_LIMIT_LOG_WAIT_THRESHOLD", "nan");
      ("GITHUB_RATE_LIMIT_LOG_WAIT_THRESHOLD", "1e999");
      ("TERRAT_VCS_CALL_TIMEOUT", "-1");
      ("TERRAT_VCS_CALL_TIMEOUT", "0");
      ("TERRAT_VCS_CALL_TIMEOUT", "nan");
      ("TERRAT_VCS_CALL_TIMEOUT", "1e999");
    ]

let knob_rejection_tests =
  CCList.map
    (fun (name, key, extra) ->
      Oth.test ~tags:[ "github_app" ] ~name (fun _ ->
          assert_knob_rejected ~expected_key:key (github_of_env extra)))
    knob_rejections

(* An unset required key fails with its bare key as the message, so a rejected
   knob must produce a different string: the sentence names the guard. *)
let test_rate_limit_rejected_differs_from_unset =
  Oth.test
    ~tags:[ "github_app" ]
    ~name:"a rejected knob errors where an unset one reads as its default"
    (fun _ ->
      let unset_outcome = github_of_env [ ("GITHUB_RATE_LIMIT_MAX_WAIT", unset) ] in
      let rejected_outcome = github_of_env [ ("GITHUB_RATE_LIMIT_MAX_WAIT", "-1") ] in
      Oth.Assert.true_ (CCResult.is_ok unset_outcome);
      match rejected_outcome with
      | Error (`Key_error msg) ->
          Oth.Assert.Eq.string
            ~expected:"GITHUB_RATE_LIMIT_MAX_WAIT: must be a positive number"
            ~actual:msg;
          Oth.Assert.true_ CCString.(msg <> "GITHUB_RATE_LIMIT_MAX_WAIT")
      | Ok _ -> Oth.Assert.false_ "a rejected knob was accepted"
      | Error err -> Oth.Assert.false_ (Terrat_config.show_err err))

let test_api_cache_capacity_default =
  Oth.test ~tags:[ "github_app" ] ~name:"an unset api cache capacity is 100 megabytes" (fun _ ->
      let github = github_of_env_ok [] in
      Oth.Assert.Eq.int ~expected:100 ~actual:(Terrat_config.Github.api_cache_capacity_mb github))

let test_api_cache_capacity_passthrough =
  Oth.test
    ~tags:[ "github_app" ]
    ~name:"an api cache capacity set in the environment passes through"
    (fun _ ->
      let github = github_of_env_ok [ ("GITHUB_API_CACHE_CAPACITY_MB", "250") ] in
      Oth.Assert.Eq.int ~expected:250 ~actual:(Terrat_config.Github.api_cache_capacity_mb github))

(* An empty value is an error, not the default: a mis-set knob must surface. *)
let assert_api_cache_capacity_rejected r =
  match Oth.Assert.error r with
  | `Key_error msg ->
      Oth.Assert.Eq.string
        ~expected:"GITHUB_API_CACHE_CAPACITY_MB: must be a positive integer"
        ~actual:msg
  | err -> Oth.Assert.false_ (Terrat_config.show_err err)

let api_cache_capacity_rejection_tests =
  CCList.map
    (fun (value, label) ->
      Oth.test
        ~tags:[ "github_app" ]
        ~name:(Printf.sprintf "a GITHUB_API_CACHE_CAPACITY_MB of %s is a config error" label)
        (fun _ ->
          assert_api_cache_capacity_rejected
            (github_of_env [ ("GITHUB_API_CACHE_CAPACITY_MB", value) ])))
    [ ("", "empty value"); ("0", "0"); ("-1", "-1"); ("soon", "soon") ]

let test_api_cache_404_defaults =
  Oth.test
    ~tags:[ "github_app" ]
    ~name:"unset 404 cache knobs are 60 seconds of TTL and 1024 kilobytes of capacity"
    (fun _ ->
      let github = github_of_env_ok [] in
      Oth.Assert.Eq.int ~expected:60 ~actual:(Terrat_config.Github.api_cache_404_ttl_seconds github);
      Oth.Assert.Eq.int
        ~expected:1024
        ~actual:(Terrat_config.Github.api_cache_404_capacity_kb github))

let test_api_cache_404_passthrough =
  Oth.test
    ~tags:[ "github_app" ]
    ~name:"404 cache knobs set in the environment pass through"
    (fun _ ->
      let github =
        github_of_env_ok
          [
            ("GITHUB_API_CACHE_404_TTL_SECONDS", "120"); ("GITHUB_API_CACHE_404_CAPACITY_KB", "4096");
          ]
      in
      Oth.Assert.Eq.int
        ~expected:120
        ~actual:(Terrat_config.Github.api_cache_404_ttl_seconds github);
      Oth.Assert.Eq.int
        ~expected:4096
        ~actual:(Terrat_config.Github.api_cache_404_capacity_kb github))

(* The 404 cache knobs accept the same values as GITHUB_API_CACHE_CAPACITY_MB: an unset value is
   the default and an empty value is an error. *)
let assert_api_cache_404_rejected key r =
  match Oth.Assert.error r with
  | `Key_error msg ->
      Oth.Assert.Eq.string
        ~expected:(Printf.sprintf "%s: must be a positive integer" key)
        ~actual:msg
  | err -> Oth.Assert.false_ (Terrat_config.show_err err)

let api_cache_404_rejection_tests =
  CCList.map
    (fun (key, value, label) ->
      let name = Printf.sprintf "a %s of %s is a config error" key label in
      Oth.test ~tags:[ "github_app" ] ~name (fun _ ->
          assert_api_cache_404_rejected key (github_of_env [ (key, value) ])))
    [
      ("GITHUB_API_CACHE_404_TTL_SECONDS", "", "empty value");
      ("GITHUB_API_CACHE_404_TTL_SECONDS", "0", "0");
      ("GITHUB_API_CACHE_404_TTL_SECONDS", "-1", "-1");
      ("GITHUB_API_CACHE_404_TTL_SECONDS", "soon", "soon");
      ("GITHUB_API_CACHE_404_CAPACITY_KB", "", "empty value");
      ("GITHUB_API_CACHE_404_CAPACITY_KB", "0", "0");
      ("GITHUB_API_CACHE_404_CAPACITY_KB", "-1", "-1");
      ("GITHUB_API_CACHE_404_CAPACITY_KB", "soon", "soon");
    ]

let test =
  Oth.serial
    ([
       test_brand_picks_its_own_base;
       test_falls_back_to_web_base_url;
       test_default_web_base_url;
       test_trailing_slash;
       test_rebrand_url;
       test_github_of_stored;
       test_github_of_stored_bad_pem;
       test_with_github;
       test_rate_limit_defaults;
       test_rate_limit_passthrough;
       test_rate_limit_max_wait_not_a_positive_number;
       test_rate_limit_rejected_differs_from_unset;
       test_api_cache_capacity_default;
       test_api_cache_capacity_passthrough;
       test_api_cache_404_defaults;
       test_api_cache_404_passthrough;
     ]
    @ knob_rejection_tests
    @ api_cache_capacity_rejection_tests
    @ api_cache_404_rejection_tests
    @ [
        test_retention_days_empty;
        test_retention_days_passthrough;
        test_retention_days_zero;
        test_retention_days_negative;
        test_retention_days_not_an_integer;
        test_installation_retention_default;
        test_installation_retention_delete;
        test_installation_retention_bad_mode;
        test_installation_retention_zero_days;
      ])

let () =
  Random.self_init ();
  Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> test)

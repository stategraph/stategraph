(* A console base is joined with a path, so it carries no trailing slash. *)
let base_url_of_string s = Uri.of_string (CCString.rdrop_while (Char.equal '/') s)

(* An empty value reads as unset, so the next base in the order is consulted. *)
let base_url_of_env ~getenv key =
  match getenv key with
  | None | Some "" -> None
  | Some s -> Some (base_url_of_string s)

let default_telemetry_uri = Uri.of_string "https://telemetry.terrateam.io"
let default_terrateam_web_base_url = base_url_of_string "https://app.terrateam.io"
let default_vcs_call_timeout = 20.0
let default_repo_tree_retention_days = 7

module Installation_retention = struct
  type mode =
    | Off
    | Schedule
    | Delete
  [@@deriving show]

  type t = {
    mode : mode;
    days : int;
    notice_days : int;
  }
  [@@deriving show]

  let default = { mode = Off; days = 30; notice_days = 7 }
  let mode t = t.mode
  let days t = t.days
  let notice_days t = t.notice_days
end

module Github = struct
  let default_github_api_base_url = Uri.of_string "https://api.github.com"
  let default_github_app_url = Uri.of_string "https://github.com/apps/stategraph"
  let default_github_web_base_url = Uri.of_string "https://github.com"

  (* The capacity of the process-wide GitHub response cache, in megabytes. *)
  let default_api_cache_capacity_mb = 100

  (* The lifetime of a cached GitHub 404 response, in seconds. *)
  let default_api_cache_404_ttl_seconds = 60

  (* The capacity of the GitHub 404 response cache, in kilobytes. *)
  let default_api_cache_404_capacity_kb = 1024

  (* The longest pause the client takes before a request, in seconds. A computed pause
     beyond it fails the request instead of stalling it. The value mirrors
     [Githubc2_abb.default_max_wait]. *)
  let default_rate_limit_max_wait = 10.0

  (* The pause length, in seconds, at or above which the client logs and reports the wait. *)
  let default_rate_limit_log_wait_threshold = 5.0

  type t = {
    api_base_url : Uri.t;
    api_cache_404_capacity_kb : int;
    api_cache_404_ttl_seconds : int;
    api_cache_capacity_mb : int;
    app_client_id : string;
    app_client_secret : (string[@opaque]);
    app_id : string;
    app_pem : (Mirage_crypto_pk.Rsa.priv[@opaque]);
    app_url : Uri.t;
    call_timeout : float;
    rate_limit_log_wait_threshold : float;
    rate_limit_max_wait : float;
    web_base_url : Uri.t;
    webhook_secret : (string[@opaque]) option;
    workflow_path_override : string option;
  }
  [@@deriving show]

  let api_base_url t = t.api_base_url
  let api_cache_404_capacity_kb t = t.api_cache_404_capacity_kb
  let api_cache_404_ttl_seconds t = t.api_cache_404_ttl_seconds
  let api_cache_capacity_mb t = t.api_cache_capacity_mb
  let app_client_id t = t.app_client_id
  let app_client_secret t = t.app_client_secret
  let app_id t = t.app_id
  let app_pem t = t.app_pem
  let app_url t = t.app_url
  let call_timeout t = t.call_timeout
  let rate_limit_log_wait_threshold t = t.rate_limit_log_wait_threshold
  let rate_limit_max_wait t = t.rate_limit_max_wait
  let web_base_url t = t.web_base_url
  let webhook_secret t = t.webhook_secret
  let workflow_path_override t = t.workflow_path_override
end

module Gitlab = struct
  let default_gitlab_api_base_url = Uri.of_string "https://gitlab.com"
  let default_gitlab_web_base_url = Uri.of_string "https://gitlab.com"

  type t = {
    (* #899 TODO Access Token will be removed once the migration is done *)
    access_token : (string[@opaque]);
    api_base_url : Uri.t;
    app_id : string;
    app_secret : (string[@opaque]);
    call_timeout : float;
    web_base_url : Uri.t;
  }
  [@@deriving show]

  (* #899 TODO Access Token will be removed once the migration is done *)
  let access_token t = t.access_token
  let api_base_url t = t.api_base_url
  let app_id t = t.app_id
  let app_secret t = t.app_secret
  let call_timeout t = t.call_timeout
  let web_base_url t = t.web_base_url
end

module Telemetry = struct
  type t =
    | Disabled
    | Anonymous of Uri.t
  [@@deriving show]
end

module Infracost = struct
  type sslmode =
    | Disable
    | Prefer
    | Require
  [@@deriving show]

  type price_book = {
    db : string;
    host : string;
    password : (string[@opaque]);
    port : int;
    sslmode : sslmode;
    user : string;
  }
  [@@deriving show]

  type proxy = {
    api_key : (string[@opaque]);
    endpoint : Uri.t;
  }
  [@@deriving show]

  type t =
    | Proxy of proxy
    | Price_book of price_book
  [@@deriving show]
end

module Gc = struct
  type dynamic_gc = DynamicGc.config = {
    min_space_overhead : int;
    max_space_overhead : int;
    heap_start_worrying_mb : int;
    heap_really_worry_mb : int;
  }
  [@@deriving show]

  type t = { dynamic_gc : dynamic_gc option } [@@deriving show]
end

type t = {
  admin_token : string option;
  api_base : string;
  db : string;
  db_connect_timeout : float;
  db_host : string;
  db_port : int;
  db_idle_tx_timeout : string;
  db_lock_timeout : string;
  db_max_pool_size : int;
  db_password : (string[@opaque]);
  db_user : string;
  default_tier : string;
  event_evaluator_slots : int;
  gc : Gc.t;
  github : Github.t option;
  gitlab : Gitlab.t option;
  infracost : Infracost.t option;
  installation_retention : Installation_retention.t; [@default Installation_retention.default]
  nginx_status_uri : Uri.t option;
  port : int;
  python_exec : string;
  repo_tree_retention_days : int;
  session_cookie_name : string;
  stategraph_ui_base : Uri.t option;
  statement_timeout : string;
  telemetry : Telemetry.t;
  terrateam_ui_base : Uri.t option;
  terrateam_web_base_url : Uri.t;
}
[@@deriving show, make]

type err =
  [ `Key_error of string
  | `Bad_pem of string
  ]
[@@deriving show]

let of_opt fail = function
  | Some v -> Ok v
  | None -> Error fail

let env_str ~getenv key = of_opt (`Key_error key) (getenv key)

(* Unset or empty reads as the default. A value must parse, be finite and be
   greater than zero, so "nan" and "1e999", which both parse, fail too. *)
let load_positive_float ~getenv ~key ~default =
  match getenv key with
  | None | Some "" -> Ok default
  | Some v ->
      let fail = `Key_error (Printf.sprintf "%s: must be a positive number" key) in
      let open CCResult.Infix in
      of_opt fail (CCFloat.of_string_opt v)
      >>= fun v -> of_opt fail (if v > 0.0 && Float.is_finite v then Some v else None)

(* Unset or empty reads as the default. A present value must parse, and [pred] must accept the
   parsed value. [fail] runs only for a present value, and its error serves parse and range
   failures alike. *)
let load_int ~getenv ~key ~default ~fail ~pred =
  match getenv key with
  | None | Some "" -> Ok default
  | Some v ->
      let error = fail () in
      let open CCResult.Infix in
      of_opt error (CCInt.of_string v) >>= fun v -> of_opt error (if pred v then Some v else None)

(* Unset reads as the default. A present value must parse and be greater than zero, so an empty
   value is an error: a mis-set cache knob must surface instead of silently using the default. *)
let load_positive_int ~getenv ~key ~default =
  match getenv key with
  | None -> Ok default
  | Some v ->
      let error = `Key_error (Printf.sprintf "%s: must be a positive integer" key) in
      let open CCResult.Infix in
      of_opt error (CCInt.of_string v) >>= fun v -> of_opt error (if v > 0 then Some v else None)

let vcs_call_timeout ~getenv =
  load_positive_float ~getenv ~key:"TERRAT_VCS_CALL_TIMEOUT" ~default:default_vcs_call_timeout

let infracost_sslmode ~getenv =
  match getenv "PRICING_DB_SSLMODE" with
  | None | Some "" | Some "disable" -> Ok Infracost.Disable
  | Some "allow" | Some "prefer" -> Ok Infracost.Prefer
  | Some "require" -> Ok Infracost.Require
  | Some _ -> Error (`Key_error "PRICING_DB_SSLMODE")

let infracost_env ~getenv ~default key =
  match getenv key with
  | None | Some "" -> default
  | Some value -> value

let infracost_proxy ~getenv =
  let infracost_pricing_api_endpoint = getenv "INFRACOST_PRICING_API_ENDPOINT" in
  let infracost_api_key = getenv "SELF_HOSTED_INFRACOST_API_KEY" in
  match (infracost_pricing_api_endpoint, infracost_api_key) with
  | Some "", _ | _, Some "" -> None
  | Some endpoint, Some api_key ->
      Some (Infracost.Proxy { Infracost.endpoint = Uri.of_string endpoint; api_key })
  | _, _ -> None

let infracost_price_book ~getenv =
  let open CCResult.Infix in
  match getenv "PRICING_DB_HOST" with
  | None | Some "" -> Ok None
  | Some host ->
      of_opt
        (`Key_error "PRICING_DB_PORT")
        (CCInt.of_string (infracost_env ~getenv ~default:"5432" "PRICING_DB_PORT"))
      >>= fun port ->
      infracost_sslmode ~getenv
      >>= fun sslmode ->
      Ok
        (Some
           (Infracost.Price_book
              {
                Infracost.db = infracost_env ~getenv ~default:"cloud_pricing" "PRICING_DB_NAME";
                host;
                password = infracost_env ~getenv ~default:"stategraph" "PRICING_DB_PASSWORD";
                port;
                sslmode;
                user = infracost_env ~getenv ~default:"stategraph" "PRICING_DB_USER";
              }))

let infracost ~getenv =
  match infracost_proxy ~getenv with
  | Some _ as proxy -> Ok proxy
  | None -> infracost_price_book ~getenv

let github_of_parts
    ~getenv
    ~app_id
    ~app_pem_content
    ~app_client_id
    ~app_client_secret
    ~webhook_secret
    ~app_url =
  let open CCResult.Infix in
  (match X509.Private_key.decode_pem app_pem_content with
    | Ok (`RSA v) -> Ok v
    | Ok _ -> Error (`Bad_pem "Expected RSA")
    | Error (`Msg s) -> Error (`Bad_pem s))
  >>= fun app_pem ->
  let api_base_url =
    CCOption.map_or
      ~default:Github.default_github_api_base_url
      Uri.of_string
      (getenv "GITHUB_API_BASE_URL")
  in
  let web_base_url =
    CCOption.map_or
      ~default:Github.default_github_web_base_url
      Uri.of_string
      (getenv "GITHUB_WEB_BASE_URL")
  in
  load_positive_int
    ~getenv
    ~key:"GITHUB_API_CACHE_CAPACITY_MB"
    ~default:Github.default_api_cache_capacity_mb
  >>= fun api_cache_capacity_mb ->
  load_positive_int
    ~getenv
    ~key:"GITHUB_API_CACHE_404_TTL_SECONDS"
    ~default:Github.default_api_cache_404_ttl_seconds
  >>= fun api_cache_404_ttl_seconds ->
  load_positive_int
    ~getenv
    ~key:"GITHUB_API_CACHE_404_CAPACITY_KB"
    ~default:Github.default_api_cache_404_capacity_kb
  >>= fun api_cache_404_capacity_kb ->
  vcs_call_timeout ~getenv
  >>= fun call_timeout ->
  load_positive_float
    ~getenv
    ~key:"GITHUB_RATE_LIMIT_MAX_WAIT"
    ~default:Github.default_rate_limit_max_wait
  >>= fun rate_limit_max_wait ->
  load_positive_float
    ~getenv
    ~key:"GITHUB_RATE_LIMIT_LOG_WAIT_THRESHOLD"
    ~default:Github.default_rate_limit_log_wait_threshold
  >>= fun rate_limit_log_wait_threshold ->
  let workflow_path_override = getenv "GITHUB_WORKFLOW_PATH_OVERRIDE" in
  Ok
    {
      Github.api_base_url;
      api_cache_404_capacity_kb;
      api_cache_404_ttl_seconds;
      api_cache_capacity_mb;
      app_client_id;
      app_client_secret;
      app_id;
      app_pem;
      app_url;
      call_timeout;
      rate_limit_log_wait_threshold;
      rate_limit_max_wait;
      web_base_url;
      webhook_secret;
      workflow_path_override;
    }

let load_github ~getenv =
  let open CCResult.Infix in
  match getenv "GITHUB_APP_ID" with
  | Some "" | None -> Ok None
  | Some app_id ->
      let webhook_secret = getenv "GITHUB_WEBHOOK_SECRET" in
      env_str ~getenv "GITHUB_APP_PEM"
      >>= fun app_pem_content ->
      env_str ~getenv "GITHUB_APP_CLIENT_SECRET"
      >>= fun app_client_secret ->
      env_str ~getenv "GITHUB_APP_CLIENT_ID"
      >>= fun app_client_id ->
      let app_url =
        CCOption.map_or
          ~default:Github.default_github_app_url
          Uri.of_string
          (getenv "GITHUB_APP_URL")
      in
      github_of_parts
        ~getenv
        ~app_id
        ~app_pem_content
        ~app_client_id
        ~app_client_secret
        ~webhook_secret
        ~app_url
      >|= CCOption.return

let github_of_stored ~app_id ~pem ~client_id ~client_secret ~webhook_secret ~app_url =
  github_of_parts
    ~getenv:Sys.getenv_opt
    ~app_id
    ~app_pem_content:pem
    ~app_client_id:client_id
    ~app_client_secret:client_secret
    ~webhook_secret:(Some webhook_secret)
    ~app_url:(Uri.of_string app_url)

let with_github t github = { t with github = Some github }
let with_installation_retention t installation_retention = { t with installation_retention }

let load_gitlab ~getenv =
  let open CCResult.Infix in
  match getenv "GITLAB_APP_ID" with
  | Some "" | None -> Ok None
  | Some app_id ->
      env_str ~getenv "GITLAB_APP_SECRET"
      >>= fun app_secret ->
      let api_base_url =
        CCOption.map_or ~default:Gitlab.default_gitlab_api_base_url Uri.of_string
        @@ getenv "GITLAB_API_BASE_URL"
      in
      let web_base_url =
        CCOption.map_or ~default:Gitlab.default_gitlab_web_base_url Uri.of_string
        @@ getenv "GITLAB_WEB_BASE_URL"
      in
      env_str ~getenv "GITLAB_ACCESS_TOKEN"
      >>= fun access_token ->
      vcs_call_timeout ~getenv
      >>= fun call_timeout ->
      (* #899 TODO Access Token will be removed once migration is over *)
      Ok
        (Some { Gitlab.access_token; api_base_url; app_id; app_secret; call_timeout; web_base_url })

(* A cookie name is an RFC 7230 token (RFC 6265, section 4.1.1). *)
let is_cookie_name_char = function
  | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' -> true
  | '!' | '#' | '$' | '%' | '&' | '\'' | '*' | '+' | '-' | '.' | '^' | '_' | '`' | '|' | '~' -> true
  | _ -> false

let load_session_cookie_name ~getenv =
  match getenv "TERRAT_SESSION_COOKIE_NAME" with
  | None | Some "" -> Ok "session"
  | Some name when CCString.for_all is_cookie_name_char name -> Ok name
  | Some _ -> Error (`Key_error "TERRAT_SESSION_COOKIE_NAME: must be a valid cookie name")

let load_days ~getenv ~key ~min ~default =
  load_int
    ~getenv
    ~key
    ~default
    ~fail:(fun () -> `Key_error (Printf.sprintf "%s: must be an integer of at least %d" key min))
    ~pred:(fun v -> v >= min)

(* The floor is one day, so zero would keep nothing. *)
let load_repo_tree_retention_days ~getenv =
  load_days
    ~getenv
    ~key:"TERRAT_REPO_TREE_RETENTION_DAYS"
    ~min:1
    ~default:default_repo_tree_retention_days

let load_installation_retention ~getenv =
  let module R = Installation_retention in
  let open CCResult.Infix in
  (match getenv "TERRAT_INSTALLATION_RETENTION" with
    | None | Some "" | Some "off" -> Ok R.Off
    | Some "schedule" -> Ok R.Schedule
    | Some "delete" -> Ok R.Delete
    | Some _ -> Error (`Key_error "TERRAT_INSTALLATION_RETENTION: must be off, schedule or delete"))
  >>= fun mode ->
  load_days ~getenv ~key:"TERRAT_INSTALLATION_RETENTION_DAYS" ~min:1 ~default:R.default.R.days
  >>= fun days ->
  load_days
    ~getenv
    ~key:"TERRAT_INSTALLATION_RETENTION_NOTICE_DAYS"
    ~min:0
    ~default:R.default.R.notice_days
  >|= fun notice_days -> { R.mode; days; notice_days }

let load_gc ~getenv =
  let dynamic_gc' () =
    let open CCOption.Infix in
    getenv "TERRAT_GC_MIN_SPACE_OVERHEAD"
    >>= fun min_space_overhead ->
    getenv "TERRAT_GC_MAX_SPACE_OVERHEAD"
    >>= fun max_space_overhead ->
    getenv "TERRAT_GC_HEAP_SPACE_OVERHEAD_START_MB"
    >>= fun heap_start ->
    getenv "TERRAT_GC_HEAP_SPACE_OVERHEAD_REALLY_MB"
    >>= fun heap_really -> Some (min_space_overhead, max_space_overhead, heap_start, heap_really)
  in
  let dynamic_gc () =
    match dynamic_gc' () with
    | None -> Ok None
    | Some (min_space_overhead, max_space_overhead, heap_start, heap_really) ->
        let open CCResult.Infix in
        of_opt (`Key_error "TERRAT_GC_MIN_SPACE_OVERHEAD") @@ CCInt.of_string min_space_overhead
        >>= fun min_space_overhead ->
        of_opt (`Key_error "TERRAT_GC_MAX_SPACE_OVERHEAD") @@ CCInt.of_string max_space_overhead
        >>= fun max_space_overhead ->
        of_opt (`Key_error "TERRAT_GC_HEAP_SPACE_OVERHEAD_START_MB") @@ CCInt.of_string heap_start
        >>= fun heap_start ->
        of_opt (`Key_error "TERRAT_GC_HEAP_SPACE_OVERHEAD_REALLY_MB") @@ CCInt.of_string heap_really
        >>= fun heap_really ->
        Ok
          (Some
             {
               DynamicGc.min_space_overhead;
               max_space_overhead;
               heap_start_worrying_mb = heap_start;
               heap_really_worry_mb = heap_really;
             })
  in
  let open CCResult.Infix in
  dynamic_gc () >>= fun dynamic_gc -> Ok { Gc.dynamic_gc }

let of_env getenv =
  let open CCResult.Infix in
  (* Required: the UI needs it, and it is the console base of a repository
     whose brand is [Terrateam]. *)
  env_str ~getenv "TERRAT_UI_BASE"
  >>= fun _ ->
  (* Validated here so a typo fails boot; the value itself is read by
     [Terrat_brand.fallback] for a repository that has no brand of its own. *)
  CCResult.map_err (fun msg -> `Key_error msg) (Terrat_brand.of_env ())
  >>= fun _ ->
  of_opt
    (`Key_error "TERRAT_PORT")
    (CCInt.of_string (CCOption.get_or ~default:"8080" (getenv "TERRAT_PORT")))
  >>= fun port ->
  env_str ~getenv "DB_HOST"
  >>= fun db_host ->
  of_opt
    (`Key_error "DB_PORT")
    (CCInt.of_string (CCOption.get_or ~default:"5432" (getenv "DB_PORT")))
  >>= fun db_port ->
  let db_idle_tx_timeout = CCOption.get_or ~default:"180s" (getenv "DB_IDLE_TX_TIMEOUT") in
  let db_lock_timeout = CCOption.get_or ~default:"120s" (getenv "DB_LOCK_TIMEOUT") in
  env_str ~getenv "DB_USER"
  >>= fun db_user ->
  env_str ~getenv "DB_PASS"
  >>= fun db_password ->
  env_str ~getenv "DB_NAME"
  >>= fun db ->
  of_opt
    (`Key_error "DB_CONNECT_TIMEOUT")
    (CCFloat.of_string_opt (CCOption.get_or ~default:"120" (getenv "DB_CONNECT_TIMEOUT")))
  >>= fun db_connect_timeout ->
  of_opt
    (`Key_error "DB_MAX_POOL_SIZE")
    (CCInt.of_string (CCOption.get_or ~default:"100" (getenv "DB_MAX_POOL_SIZE")))
  >>= fun db_max_pool_size ->
  env_str ~getenv "TERRAT_API_BASE"
  >>= fun api_base ->
  env_str ~getenv "TERRAT_PYTHON_EXEC"
  >>= fun python_exec ->
  of_opt
    (`Key_error "TERRAT_EVENT_EVALUATOR_SLOTS")
    (CCInt.of_string (CCOption.get_or ~default:"20" (getenv "TERRAT_EVENT_EVALUATOR_SLOTS")))
  >>= fun event_evaluator_slots ->
  load_repo_tree_retention_days ~getenv
  >>= fun repo_tree_retention_days ->
  load_installation_retention ~getenv
  >>= fun installation_retention ->
  infracost ~getenv
  >>= fun infracost ->
  let nginx_status_uri = CCOption.map Uri.of_string (getenv "NGINX_STATUS_URI") in
  let admin_token = getenv "TERRAT_ADMIN_TOKEN" in
  let telemetry_uri =
    CCOption.map_or ~default:default_telemetry_uri Uri.of_string (getenv "TERRAT_TELEMETRY_URI")
  in
  of_opt
    (`Key_error "TERRAT_TELEMETRY_LEVEL")
    (match CCOption.get_or ~default:"anonymous" (getenv "TERRAT_TELEMETRY_LEVEL") with
    | "anonymous" -> Some (Telemetry.Anonymous telemetry_uri)
    | "disabled" -> Some Telemetry.Disabled
    | _ -> None)
  >>= fun telemetry ->
  let terrateam_web_base_url =
    CCOption.get_or
      ~default:default_terrateam_web_base_url
      (base_url_of_env ~getenv "TERRAT_WEB_BASE_URL")
  in
  let stategraph_ui_base = base_url_of_env ~getenv "STATEGRAPH_UI_BASE" in
  let terrateam_ui_base = base_url_of_env ~getenv "TERRAT_UI_BASE" in
  let statement_timeout = CCOption.get_or ~default:"5s" (getenv "TERRAT_STATEMENT_TIMEOUT") in
  load_session_cookie_name ~getenv
  >>= fun session_cookie_name ->
  load_github ~getenv
  >>= fun github ->
  load_gitlab ~getenv
  >>= fun gitlab ->
  let default_tier = CCOption.get_or ~default:"unlimited" @@ getenv "TERRAT_DEFAULT_TIER" in
  load_gc ~getenv
  >>= fun gc ->
  Ok
    {
      admin_token;
      api_base;
      db;
      db_connect_timeout;
      db_host;
      db_port;
      db_idle_tx_timeout;
      db_lock_timeout;
      db_max_pool_size;
      db_password;
      db_user;
      default_tier;
      event_evaluator_slots;
      gc;
      github;
      gitlab;
      infracost;
      installation_retention;
      nginx_status_uri;
      port;
      python_exec;
      repo_tree_retention_days;
      session_cookie_name;
      stategraph_ui_base;
      statement_timeout;
      telemetry;
      terrateam_ui_base;
      terrateam_web_base_url;
    }

let create () = of_env Sys.getenv_opt
let admin_token t = t.admin_token
let api_base t = t.api_base
let db t = t.db
let db_connect_timeout t = t.db_connect_timeout
let db_host t = t.db_host
let db_port t = t.db_port
let db_idle_tx_timeout t = t.db_idle_tx_timeout
let db_lock_timeout t = t.db_lock_timeout
let db_max_pool_size t = t.db_max_pool_size
let db_password t = t.db_password
let db_user t = t.db_user
let default_tier t = t.default_tier
let event_evaluator_slots t = t.event_evaluator_slots
let gc t = t.gc
let github t = t.github
let gitlab t = t.gitlab
let infracost t = t.infracost
let installation_retention t = t.installation_retention
let nginx_status_uri t = t.nginx_status_uri
let port t = t.port
let python_exec t = t.python_exec
let repo_tree_retention_days t = t.repo_tree_retention_days
let session_cookie_name t = t.session_cookie_name
let statement_timeout t = t.statement_timeout
let telemetry t = t.telemetry
let terrateam_web_base_url t = t.terrateam_web_base_url

let web_base_url t = function
  | Terrat_brand.Stategraph ->
      CCOption.get_or ~default:t.terrateam_web_base_url t.stategraph_ui_base
  | Terrat_brand.Terrateam -> CCOption.get_or ~default:t.terrateam_web_base_url t.terrateam_ui_base

let rebrand_url t brand url =
  let canonical = Uri.to_string t.terrateam_web_base_url in
  match CCString.chop_prefix ~pre:canonical url with
  | Some path -> Uri.to_string (web_base_url t brand) ^ path
  | None -> url

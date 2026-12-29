(** OAuth2 Provider Types *)
type oauth2_provider =
  | Google of {
      google_group : string option;
      google_admin_email : string option;
      google_service_account_json : string option;
    }
  | Github of {
      github_orgs : string Sln_list.Non_empty.t;
          (** STATEGRAPH_OAUTH_GITHUB_ORG, required: the organizations whose members can sign in,
              comma-separated. Only the teams of these organizations, with their parent teams, are
              groups that capability group rules can match. The GitHub hosts are {!github_web_base}
              and {!github_api_base}. *)
    }
  | Oidc of {
      oidc_issuer_url : string;
      oidc_extra_scopes : string list;  (** The content of STATEGRAPH_OAUTH_OIDC_EXTRA_SCOPE. *)
      oidc_groups_claim : string;
          (** The content of STATEGRAPH_OAUTH_OIDC_GROUPS_CLAIM, [groups] when it is unset or empty.
          *)
      auth0_rp_logout : bool;
          (** STATEGRAPH_OAUTH_OIDC_USE_AUTH0_LOGOUT=true: force Auth0 RP-initiated logout
              regardless of issuer URL hostname. Needed when an Auth0 tenant uses a custom domain so
              the `.auth0.com` URL detection in [Sgs_service_auth_ep_login] would miss. *)
    }

(** OAuth2 Configuration - present if OAuth is configured *)
type oauth2_config = {
  oauth2_display_name : string;
  oauth2_client_id : string;
  oauth2_client_secret : string;
  oauth2_email_domain : string;
  oauth2_provider : oauth2_provider;
  oauth2_provider_name : string;
      (** Machine-readable provider identifier, e.g., "google", "oidc" *)
  oauth2_config_hash : string;
  oauth2_cookie_secret : string;
}

type t [@@deriving show]
type err = [ `Key_error of string ] [@@deriving show]

val cors_default_origin : t -> string

(** [create ?github_app_managed ()] reads the configuration from the environment.
    [github_app_managed] says that this deployment supplies the orchestration GitHub App itself for
    every tenant; the console then does not offer to create one. It is an argument rather than an
    environment variable because the deployments that set it are the ones that also choose it, and
    only they know. *)
val create : ?github_app_managed:bool -> unit -> (t, [> err ]) result

val db : t -> string
val default_tenant_name : t -> string option
val db_connect_timeout : t -> float
val db_host : t -> string
val db_idle_tx_timeout : t -> string

(** DWF_IDLE_TX_TIMEOUT: [idle_in_transaction_session_timeout] applied to durable-workflow
    transactions specifically (see {!Sgs_dwf.tx}), independent of the connection-wide
    {!db_idle_tx_timeout}. Defaults to ["600s"] (10 minutes). *)
val dwf_idle_tx_timeout : t -> string

val db_max_pool_size : t -> int
val db_password : t -> string
val db_port : t -> int option
val db_user : t -> string
val enable_cors : t -> bool
val oauth2 : t -> oauth2_config option
val port : t -> int

(** STATEGRAPH_COST_ENABLED: master on/off switch for cost estimation. *)
val cost_enabled : t -> bool

(** STATEGRAPH_SECURITY: master on/off switch for security scanning. *)
val security_enabled : t -> bool

(** STATEGRAPH_DEDICATED_ENABLED: master on/off switch for dedicated-Stategraph provisioning (the
    "Create Dedicated Stategraph" flow and the personal/dev-eval tenant labeling). Defaults to off.
*)
val dedicated_enabled : t -> bool

(** STATEGRAPH_REGISTRY_ENABLED: on/off switch for the module registry: /.well-known/terraform.json
    and the module registry protocol under /api/v1/registry/modules/. Defaults to off. *)
val registry_enabled : t -> bool

(** STATEGRAPH_ORCHESTRATION_ENABLED: master on/off switch for the services of the orchestration
    engine (RFD 3223, "The orchestration switch"). [false] or [0] turns them off; unset or any other
    value leaves them on. The orchestration tables exist either way. nginx applies the same rule to
    gate terrat's routes. *)
val orchestration_enabled : t -> bool

(** STATEGRAPH_MERGE_SIZE_LIMIT_MB: the largest orchestration database, in MB, that a start copies
    into the database of DB_NAME (RFD 3223, "ST to G on a self-hosted server"). Default 10240. *)
val merge_size_limit_mb : t -> int

(** STATEGRAPH_FDW_HOST (default "localhost") and STATEGRAPH_FDW_PORT (default 5432): where the
    PostgreSQL server reaches the orchestration database, for the copy of the merge of an older
    server with two databases. The PostgreSQL server connects, thus the host is the one it resolves:
    the value that the bridge of the older release used. *)
val merge_fdw_host : t -> string

val merge_fdw_port : t -> int

(** STATEGRAPH_MERGE_ABOVE_SIZE_LIMIT: [true] or [1] makes the start copy an orchestration database
    above {!merge_size_limit_mb} too. Default off: the start stops with a message. *)
val merge_above_size_limit : t -> bool

(** [with_database t ~host ~port ~user ~password db] is [t] for the Stategraph database [db] on
    [host]. *)
val with_database :
  t -> host:string -> port:int option -> user:string -> password:string -> string -> t

(** TERRAT_SESSION_COOKIE_NAME (default "session", as in the orchestration engine): the name of the
    engine's browser session cookie. The engine shares the console's origin, so logout must expire
    this cookie too. *)
val terrat_session_cookie_name : t -> string

(** STATEGRAPH_MERGE_INTO_DB: the orchestration database, on the server of DB_HOST, into which the
    server copies the Stategraph tables before the merge of Stategraph Cloud (RFD 3223). [None] when
    the variable is unset or empty: the server copies nothing. *)
val merge_into_db : t -> string option

(** STATEGRAPH_MERGE_FROM_DB: the database of the Stategraph tables, on the server of DB_HOST, whose
    rows the first start of R catches up into the database of DB_NAME, then switches (RFD 3223, "ST
    to G on Stategraph Cloud"). [None] when the variable is unset or empty. *)
val merge_from_db : t -> string option

(** GITHUB_APP_URL: the GitHub App install URL, surfaced to the console so the getting-started
    GitHub card can link to the app install. Optional, and deliberately without the default
    [Terrat_config] gives the same variable: that default is Terrateam's own public app, so a
    self-hosted operator running their own App would be sent to install the wrong one, producing an
    installation their orchestration side never sees. Unset (or empty) means the console shows
    manual install steps instead of a link. *)
val github_app_url : t -> string option

(** TERRAT_API_BASE: the public base of the orchestration engine's API, STATEGRAPH_UI_BASE plus
    [/api] unless set. The same derivation the unified image's terrat service applies. *)
val terrat_api_base : t -> string

(** STATEGRAPH_PRICING_SERVICE_URL: endpoint of the pricing service, used when cost estimation is
    enabled. Defaults to the in-image service. *)
val pricing_service_url : t -> string

(** STATEGRAPH_MCP_DOCS_URL: the [llms-full.txt] that the MCP docs tools search, from a [file],
    [http] or [https] URL. Unset or empty turns the docs tools off. The server image sets it to the
    docs of its own commit. *)
val mcp_docs_url : t -> string option

(** STATEGRAPH_MCP_ENABLED: whether the server answers the MCP endpoint [/api/v1/mcp]. On when unset
    or empty. Otherwise on iff it is [true] or [1]. *)
val mcp_enabled : t -> bool

(** STATEGRAPH_PRICING_DEFAULT_REGION: region passed to the pricing service for resources whose
    [region] attribute is not set. Defaults to "us-east-1". *)
val pricing_default_region : t -> string

(** STATEGRAPH_COST_SCHEDULE_HOURS: minimum age (in hours) of the latest snapshot before the
    scheduler recomputes it. The schedule itself fires hourly (per state); this knob is the inline
    gate that the dispatcher applies before doing any pricing work. Defaults to 24. *)
val cost_schedule_hours : t -> int

(** STATEGRAPH_COST_EVENT_DEBOUNCE_HOURS: skip a scheduled recompute when an event-triggered
    snapshot for the same state landed within this window. Defaults to 6. *)
val cost_event_debounce_hours : t -> int

(** STATEGRAPH_COST_PRICING_CALL_TIMEOUT_SECONDS: cap on each HTTP call to the pricing service.
    Defaults to 30 (seconds). *)
val cost_pricing_call_timeout_seconds : t -> int

(** STATEGRAPH_SECURITY_SCHEDULE_HOURS: minimum age (in hours) of the latest current security scan
    before the scheduler re-scans the state. The schedule itself fires hourly (per state); this knob
    is the inline gate the dispatcher applies before doing any scanning work. Defaults to 24. *)
val security_schedule_hours : t -> int

(** STATEGRAPH_SECURITY_EVENT_DEBOUNCE_HOURS: skip a scheduled re-scan when an event-triggered
    current scan for the same state landed within this window. Defaults to 1. *)
val security_event_debounce_hours : t -> int

(** STATEGRAPH_DWF_CONCURRENCY: total number of durable workflows (preview, commit, ...) run
    concurrently across all types, sharing one bounded executor. Defaults to 40. *)
val dwf_concurrency : t -> int

(** STATEGRAPH_PREVIEW_EXEC_TIMEOUT_MINUTES: total wall-clock cap on a single preview run, from
    creation. Defaults to 60 (minutes). *)
val preview_exec_timeout_minutes : t -> int

(** STATEGRAPH_PREVIEW_IDLE_TIMEOUT_MINUTES: how long a preview workflow may sit waiting for the
    actuator's result before it is abandoned. Defaults to 60 (minutes). *)
val preview_idle_timeout_minutes : t -> int

(** STATEGRAPH_COMMIT_EXEC_TIMEOUT_MINUTES: total wall-clock cap on a single commit run, from
    creation. Defaults to 60 (minutes). *)
val commit_exec_timeout_minutes : t -> int

(** STATEGRAPH_COMMIT_IDLE_TIMEOUT_MINUTES: how long a commit workflow may sit waiting for the
    actuator's result before it is abandoned. Defaults to 60 (minutes). *)
val commit_idle_timeout_minutes : t -> int

(** STATEGRAPH_TASK_RESULT_FRAGMENT_SIZE: the byte size a stored run result (a plan or apply output)
    is cut into, one fragment per [task_results] row. It caps the size of a single row and,
    multiplied by the output endpoint's page limit, the memory one response can hold, so it is
    deliberately in the kilobytes range. Defaults to 256 KiB. *)
val task_result_fragment_size : t -> int

(** STATEGRAPH_AEGIS_API_BASE: base URL of the Aegis control plane (e.g.
    https://api.stategraph.cloud). None = dedicated provisioning is disabled (Sgs_aegis returns
    [`Not_configured_err]). *)
val aegis_api_base : t -> string option

(** STATEGRAPH_AEGIS_SERVICE_TOKEN: shared bearer token for service-to-service calls to Aegis. None
    = dedicated provisioning is disabled. *)
val aegis_service_token : t -> string option

(** STATEGRAPH_MAGIC_LINK_SECRET: HMAC key for setup/magic-claim. None = self-hosted. *)
val magic_link_secret : t -> string option

(** STATEGRAPH_INVITATION_TTL_HOURS: how long a tenant invitation link stays valid. Defaults to 168
    (7 days). Bounds the window in which a leaked or mistyped invitation is usable, which is the
    main mitigation for an invitation sent to the wrong address. *)
val invitation_ttl_hours : t -> int

(** A duration that the configuration sets for every tenant, with entries for some tenants: the
    groups lifetime, and the groups grace. *)
module Tenant_durations : sig
  module Tenant : sig
    (** A tenant, by its id or by its name. *)
    type t =
      | Id of Uuidm.t
      | Name of string
    [@@deriving show, eq]
  end

  type t [@@deriving show]

  val make : ?tenants:(Tenant.t * Duration.t) list -> Duration.t -> t

  (** The duration of a tenant that sets none. *)
  val default : t -> Duration.t

  (** The durations of some tenants, which neither the API nor the CLI can change. *)
  val tenants : t -> (Tenant.t * Duration.t) list

  (** The duration the configuration sets for the tenant of [id] and [name], if any: an entry by id
      wins over an entry by name. *)
  val of_tenant : t -> id:Uuidm.t -> name:string -> Duration.t option
end

(** The groups lifetimes. The group grants of a user hold for a groups lifetime after the identity
    provider last confirmed the user's groups; the first request after it reads them again. It
    bounds how long a group grant survives the revocation of its membership.

    STATEGRAPH_OAUTH_GROUPS_TTL_MINUTES, 60 when unset or empty, is the default.
    STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES sets the lifetimes of some tenants: for example
    [Default=30 3f2a6c9e-4b1d-4e8a-9c7f-1d2e3f4a5b6c=120] gives 30 minutes to the tenant named
    [Default], and 120 to the tenant of that id. Each lifetime is from 5 to 10080 minutes (a week);
    an entry that is not [<tenant id or name>=<minutes>], or names a tenant twice, is a
    configuration error. A tenant name with whitespace is named by its id. *)
val groups_ttl : t -> Tenant_durations.t

(** The groups graces. While the identity provider does not answer, the group grants of a user hold
    for a groups grace past their lifetime, so that an outage of the provider does not take them
    away; an answer of the provider ends it.

    STATEGRAPH_OAUTH_GROUPS_GRACE_HOURS, 24 when unset or empty, is the default.
    STATEGRAPH_OAUTH_GROUPS_TENANTS_GRACE_HOURS sets the graces of some tenants, as
    STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES does the lifetimes, in hours. Each grace is from 0
    to 168 hours (a week). *)
val groups_grace : t -> Tenant_durations.t

(** Inclusive bounds. *)
type bounds = {
  min : int;
  max : int;
}

(** The bounds of a groups lifetime, in minutes: [{ min = 5; max = 10080 }]. [min] is the time a
    failed read of the groups waits before the next one. *)
val groups_ttl_minutes_bounds : bounds

(** The bounds of a groups grace, in hours: [{ min = 0; max = 168 }]. *)
val groups_grace_hours_bounds : bounds

(** STATEGRAPH_TENANT_RETENTION (default [off]): [off] runs no tenant retention task, [schedule]
    puts each closed tenant on the deletion schedule and deletes nothing, [delete] also deletes the
    tenants whose deletion is due. Another value is a config error. *)
val tenant_retention_mode : t -> [ `Off | `Schedule | `Delete ]

(** STATEGRAPH_TENANT_RETENTION_DAYS (default 30, at least 1): the days a closed tenant is kept. *)
val tenant_retention_days : t -> int

(** STATEGRAPH_TENANT_RETENTION_NOTICE_DAYS (default 7, at least 0): the days a deletion is on the
    schedule before it is due, at the least. *)
val tenant_retention_notice_days : t -> int

(** The orchestration GitHub App's OAuth client, used to establish which GitHub user is driving an
    installation claim (#1795). The App's private key is deliberately not here: this client can
    identify a user, never act as the App. *)
type github_oauth

(** GITHUB_APP_CLIENT_ID and GITHUB_APP_CLIENT_SECRET, both or neither. None = the GitHub identity
    claim flow is unavailable and its endpoints answer 503. *)
val github_oauth : t -> github_oauth option

val github_oauth_client_id : github_oauth -> string
val github_oauth_client_secret : github_oauth -> string

(** GITHUB_API_BASE_URL, defaulting to https://api.github.com. Same variable the engine reads, so
    GitHub Enterprise deployments configure it once. *)
val github_oauth_api_base : github_oauth -> string

(** GITHUB_WEB_BASE_URL, defaulting to https://github.com. The host the user is redirected to for
    authorization. *)
val github_oauth_web_base : github_oauth -> string

(** [make_github_oauth t ~client_id ~client_secret] is the OAuth client of a GitHub App stored in
    the orchestration database, on the GitHub hosts of {!github_api_base} and {!github_web_base}. *)
val make_github_oauth : t -> client_id:string -> client_secret:string -> github_oauth

(** GITHUB_APP_ID: set when the engine's GitHub App comes from the environment, in which case the
    stored App row is ignored on both sides. *)
val github_app_id : t -> string option

(** Whether this deployment supplies the orchestration GitHub App itself for every tenant. *)
val github_app_managed : t -> bool

(** GITHUB_API_BASE_URL, defaulting to https://api.github.com. *)
val github_api_base : t -> string

(** GITHUB_WEB_BASE_URL, defaulting to https://github.com. *)
val github_web_base : t -> string

(** GITLAB_API_BASE_URL, defaulting to https://gitlab.com: the root URL of the GitLab instance,
    without [/api/v4]. Same variable the engine reads. *)
val gitlab_api_base : t -> string

(** STATEGRAPH_LICENSE_KEY: opaque self-hosted license key. [None] when unset; validity is checked
    at use-site. *)
val license_key : t -> string option

val statement_timeout : t -> string
val ui_base : t -> string
val oauth_redirect_base : t -> string

(** [authority_of_url ?default_host url] is the host of [url], with [:port] when [url] names a port:
    [authority_of_url "https://app.example.com:8443/ui" = "app.example.com:8443"] and
    [authority_of_url "https://app.example.com/ui" = "app.example.com"]. A [url] without a host
    gives [default_host], [""] by default. *)
val authority_of_url : ?default_host:string -> string -> string

val oauth_redirect_base_explicit : t -> bool

(** The base of a callback URL registered with a forge: {!oauth_redirect_base} when it was set, else
    {!ui_base}. The former defaults to localhost, which no forge can reach, and a GitHub App carries
    its callback URLs permanently. *)
val public_callback_base : t -> string

val secure_cookies : t -> bool

---
title: Environment variables
description: Look up every environment variable that self-hosted Stategraph reads, with its default value and what it does.
order: 9
---


You configure self-hosted Stategraph only with environment variables on the [Stategraph container](/docs/admin/self-hosting):

- The database connection and `STATEGRAPH_UI_BASE` are always required.
- Some variables are required only with a feature, such as OAuth or Orchestration.
- All others have a default.

Leave optional variables unset, not empty: several Orchestration variables treat an empty string differently from an unset one.

## Core

| Variable | Default | Description |
|----------|---------|-------------|
| `STATEGRAPH_UI_BASE` | required | Public URL that users open, for example `https://stategraph.example.com`, for links, cookie security, and sign-in callbacks. `migrate` needs it too: it loads the configuration first |
| `STATEGRAPH_LICENSE_KEY` | unset | License key of the licensed build. You can also enter it on the setup screen, or later under **Settings > License**. Needed to complete the first-time setup. Afterwards, the server checks it at each start and exits with `LICENSE_REQUIRED` when neither this variable nor an entered key is valid |
| `STATEGRAPH_DEFAULT_TENANT_NAME` | `Default` | Tenant that new users join at sign-in. With an empty string, new users have no tenant until someone adds them to one |
| `STATEGRAPH_INVITATION_TTL_HOURS` | `168` | Tenant invitation link validity, in hours (7 days) |
| `STATEGRAPH_TENANT_RETENTION` | `off` | Deletion of the data of closed tenants by a daily task, in Stategraph Cloud. `off` runs no task. `schedule` records when the data of each closed tenant is due for deletion and deletes nothing. `delete` also deletes the data of each tenant whose deletion is due and has no hold. Another value stops the server at start |
| `STATEGRAPH_TENANT_RETENTION_DAYS` | `30` | Days the data of a closed tenant is kept |
| `STATEGRAPH_TENANT_RETENTION_NOTICE_DAYS` | `7` | Days a deletion is recorded before it is due, at the least |
| `STATEGRAPH_AEGIS_API_BASE` / `STATEGRAPH_AEGIS_SERVICE_TOKEN` | unset | Aegis control plane, used only for invitation emails. Both unset: invitations are links only |
| `STATEGRAPH_ENABLE_CORS` | `false` | Send CORS headers. Development only, with the console on another origin |
| `STATEGRAPH_CORS_DEFAULT_ORIGIN` | `http://localhost:3000` | Origin that CORS allows |
| `STATEGRAPH_LOG_FORMAT` | `text` | Server log format: `text` or `json`. With `json`, each line is one JSON object with the fields `time`, `level`, `src`, and `msg` |
| `STATEGRAPH_LOGGERS` | unset | Logging subsystems, comma-separated. `+<name>` logs a subsystem that is quiet by default, and `-<name>` keeps only its errors. An entry without `+` or `-` stops the server at start |

### Shutdown

The defaults fit a stop grace period of 60 seconds. On a platform with a shorter one, lower them together, and keep `NGINX_WORKER_SHUTDOWN_TIMEOUT` below `NGINX_SHUTDOWN_WAIT`.

| Variable | Default | Description |
|----------|---------|-------------|
| `NGINX_SHUTDOWN_WAIT` | `40` | Longest wait, in seconds, for the web server to stop |
| `NGINX_WORKER_SHUTDOWN_TIMEOUT` | `35` | Seconds that the web server gives requests in progress |
| `BACKEND_SHUTDOWN_WAIT` | `10` | Longest wait, in seconds, for the Stategraph server to stop |
| `RUNSVDIR_SHUTDOWN_WAIT` | `5` | Longest wait, in seconds, for the process supervisor to stop |

## HTTP

| Variable | Default | Description |
|----------|---------|-------------|
| `STATEGRAPH_ACCESS_LOG` | `off` | Access log, used as it is: a path or `off`, no `on`. `/dev/stdout` writes each request to the container log |
| `STATEGRAPH_CLIENT_MAX_BODY_SIZE` | `512m` | Maximum request body, which limits the state file size |
| `DISABLE_IPV6` | `0` | `1` turns off IPv6 on port 8080 |
| `STATEGRAPH_RATE_LIMIT` | `200` | Requests per second that one client address can send. See [Rate limits](#rate-limits) |
| `STATEGRAPH_RATE_LIMIT_BURST` | `1000` | Requests above that rate that one client address can send before the server refuses one |
| `STATEGRAPH_UNAUTHENTICATED_RATE_LIMIT` | `10` | The same as `STATEGRAPH_RATE_LIMIT`, for the routes that answer without a login |
| `STATEGRAPH_UNAUTHENTICATED_RATE_LIMIT_BURST` | `50` | The same as `STATEGRAPH_RATE_LIMIT_BURST`, for the routes that answer without a login |

### Rate limits

Each server container counts the requests of each client address on `/api` and `/oauth2`. A request over a limit gets `429 Too Many Requests`, and the container log gets a `RATE_LIMITED` line with the client address and the path. The CLI and the runner send a refused request again.

The lower limit covers the routes that answer without a login: sign-in, setup, license, and the first call of each runner.

Each value is a whole number. Set higher values when many users or runners share one address, for example behind one NAT gateway.

The client address is the last entry of the `X-Forwarded-For` header. When a proxy in front of Stategraph does not set that header, all clients count as one address. Set the header in the proxy, or set higher limits. A client that reaches port 8080 without a proxy can send any address in the header, so let clients connect only through the proxy.

## Database

| Variable | Default | Description |
|----------|---------|-------------|
| `DB_HOST` | required | PostgreSQL host |
| `DB_PORT` | `5432` | PostgreSQL port |
| `DB_USER` | required | Database user |
| `DB_PASS` | required | Database password |
| `DB_NAME` | required | Database name. It holds the Stategraph tables in the schema `public` and the Orchestration tables in the schema `orchestration`. `stategraph` in the deployment guides. After a [migration from Terrateam](/docs/admin/self-hosting/migrate-from-terrateam), the name of that database, `terrateam` by default. An [upgrade from two databases](/docs/admin/self-hosting/orchestration#upgrade-from-two-databases) keeps the name |
| `DB_CONNECT_TIMEOUT` | `120` | Connection timeout in seconds. Orchestration reads it too, same default |
| `DB_MAX_POOL_SIZE` | `100` | Maximum connections in the pool. Orchestration reads it too |
| `DB_IDLE_TX_TIMEOUT` | `180s` | Idle-in-transaction timeout. Orchestration reads it too |
| `DB_LOCK_TIMEOUT` | `120s` | Lock timeout. Only Orchestration reads it |
| `STATEGRAPH_DB_STATEMENT_TIMEOUT` | `30s` | Statement timeout for the Stategraph server |
| `DWF_IDLE_TX_TIMEOUT` | `600s` | Idle-in-transaction timeout for workflow connections. No `STATEGRAPH_` prefix |

Orchestration uses the same connection settings and the same database.

## Authentication

Local email and password sign-in needs no variable. For the sign-in modes, see [Access control](/docs/admin/access-control).

| Variable | Default | Description |
|----------|---------|-------------|
| `STATEGRAPH_OAUTH_TYPE` | unset | `google`, `github`, or `oidc`. Unset: single sign-on is off |
| `STATEGRAPH_OAUTH_CLIENT_ID` | | OAuth client ID. Required with `STATEGRAPH_OAUTH_TYPE` |
| `STATEGRAPH_OAUTH_CLIENT_SECRET` | | OAuth client secret. Required with `STATEGRAPH_OAUTH_TYPE` |
| `STATEGRAPH_OAUTH_REDIRECT_BASE` | `http://localhost:8180` | Base URL of the `/oauth2/{provider}/callback` callbacks. Set it to the value of `STATEGRAPH_UI_BASE`, also on a local container. The default is an internal port of the container |
| `STATEGRAPH_OAUTH_EMAIL_DOMAIN` | `*` | Email domains that can sign in, comma-separated. With `*`, any identity that the provider authenticates signs in, and the first to sign in while no instance admin exists becomes one. Restrict it to your domain on any public deployment |
| `STATEGRAPH_OAUTH_DISPLAY_NAME` | `Google`, `GitHub`, or `SSO` | Provider name on the sign-in button |
| `STATEGRAPH_OAUTH_COOKIE_SECRET` | random per process | Signs the sign-in CSRF cookie, and encrypts the stored credentials that read the users' groups again: 16, 24, or 32 characters. Set it on each replica of a multi-replica deployment, or a sign-in that starts on one replica fails on another. Keep it stable: when it changes, users lose their group grants until they sign in again |
| `STATEGRAPH_OAUTH_GROUPS_TTL_MINUTES` | `60` | The groups lifetime of a tenant that sets none, from `5` to `10080`: how long group grants hold after Stategraph last read the user's groups. The first request after that reads the groups again, so a user removed from a group can use its grants at most this long. See [When a change of groups takes effect](/docs/admin/access-control/group-rules#when-a-change-of-groups-takes-effect) |
| `STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES` | unset | The groups lifetimes of some tenants, as `<tenant id or name>=<minutes>` entries separated by whitespace, each from `5` to `10080`. For example `Default=30 3f2a6c9e-4b1d-4e8a-9c7f-1d2e3f4a5b6c=120`. A UUID names a tenant by id, anything else by name; an entry by id wins over one by name, and a tenant created after the start takes its entry too. These lifetimes win over the ones that tenant admins set, which the API and the CLI then refuse to change. A malformed entry, a value out of bounds, or a tenant named twice stops the server at start |
| `STATEGRAPH_OAUTH_GROUPS_GRACE_HOURS` | `24` | The groups grace of a tenant that sets none, from `0` to `168`: how long past the groups lifetime the group grants hold while the identity provider does not answer, so that an outage of the provider does not take them away. An answer of the provider ends it, and a user it no longer vouches for loses the grants at once. `0` removes the group grants at the end of the lifetime when the provider does not answer. See [When a change of groups takes effect](/docs/admin/access-control/group-rules#when-a-change-of-groups-takes-effect) |
| `STATEGRAPH_OAUTH_GROUPS_TENANTS_GRACE_HOURS` | unset | The groups graces of some tenants, as `<tenant id or name>=<hours>` entries separated by whitespace, each from `0` to `168`. For example `Default=0`. The entries work as those of `STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES` |
| `STATEGRAPH_OAUTH_OIDC_ISSUER_URL` | | OIDC issuer URL, required with `STATEGRAPH_OAUTH_TYPE=oidc`. The provider must support discovery at `{issuer}/.well-known/openid-configuration`. The value must equal the `issuer` field of that document, a trailing slash included |
| `STATEGRAPH_OAUTH_OIDC_EXTRA_SCOPE` | unset | Scopes that OIDC sign-in requests after `openid email profile`, separated by whitespace. Add `groups` for a provider that sends the `groups` claim only on request, such as Okta, and `offline_access` so that the groups are read again after the groups lifetime. See [OIDC groups](/docs/admin/access-control/oidc#groups) |
| `STATEGRAPH_OAUTH_OIDC_GROUPS_CLAIM` | `groups` | Top-level ID token claim that holds the user's groups, for example `cognito:groups` for AWS Cognito. See [OIDC groups](/docs/admin/access-control/oidc#groups) |
| `STATEGRAPH_OAUTH_OIDC_USE_AUTH0_LOGOUT` | `false` | Use the Auth0 logout endpoint for OIDC sign-out. Set it to `true` for an Auth0 custom domain. An issuer URL that contains `.auth0.com` uses that endpoint without it |
| `STATEGRAPH_OAUTH_GOOGLE_GROUP` | unset | Google Groups whose members can sign in, comma-separated. Needs the two variables below |
| `STATEGRAPH_OAUTH_GOOGLE_ADMIN_EMAIL` | unset | Google Workspace super admin email, for Google Groups API access. With the service account key and no group, every user signs in and group rules get all of the user's groups |
| `STATEGRAPH_OAUTH_GOOGLE_SERVICE_ACCOUNT_JSON` | unset | Google Admin API service account key, as inline JSON or a file path |
| `STATEGRAPH_OAUTH_GITHUB_ORG` | | GitHub organizations whose members can sign in, comma-separated. Required with `STATEGRAPH_OAUTH_TYPE=github`. The GitHub hosts are `GITHUB_WEB_BASE_URL` and `GITHUB_API_BASE_URL` |

A missing or invalid sign-in variable stops the server at start, with the reason in the server log. If the sign-in provider cannot be set up, the server logs the reason, tries again every second, and accepts no requests until the setup succeeds.

## Server tuning

| Variable | Default | Description |
|----------|---------|-------------|
| `STATEGRAPH_DWF_CONCURRENCY` | `40` | Workflow concurrency |
| `STATEGRAPH_PREVIEW_EXEC_TIMEOUT_MINUTES` | `60` | Wall-clock limit for a plan preview |
| `STATEGRAPH_PREVIEW_IDLE_TIMEOUT_MINUTES` | `60` | Idle limit for a plan preview |
| `STATEGRAPH_COMMIT_EXEC_TIMEOUT_MINUTES` | `60` | Wall-clock limit for a commit |
| `STATEGRAPH_COMMIT_IDLE_TIMEOUT_MINUTES` | `60` | Idle limit for a commit |
| `STATEGRAPH_FOCUS_SYNC_PARALLELISM` | | Parallelism of focus synchronization |
| `STATEGRAPH_INTERP_MEMO` | on | Memoization in the HCL interpreter. `false`, `0`, or `off` turns it off |
| `STATEGRAPH_INTERP_MEMO_VERIFY` | off | `true`, `1`, or `on` compares memoized results with a fresh evaluation |

## Orchestration

[Connect GitHub or GitLab](/docs/admin/self-hosting/orchestration) explains the database and the GitHub and GitLab setup.

| Variable | Default | Description |
|----------|---------|-------------|
| `STATEGRAPH_ORCHESTRATION_ENABLED` | on | `false` or `0` turns off the Orchestration services. Otherwise they run, and a failure to start them stops the server. `stategraph-server migrate` creates the Orchestration tables either way |
| `TERRAT_API_BASE` | `STATEGRAPH_UI_BASE` plus `/api` | Public base of the Orchestration API. The runner base URL, the webhook URL, and the callback URLs of a GitHub App created from the console come from it |
| `TERRAT_UI_BASE` | `STATEGRAPH_UI_BASE` | Public URL of the Terrateam console. The run links of a `terrateam`-brand repository point there: see `TERRAT_BRAND`. Give it a host of its own, which then serves the Terrateam console instead of the Stategraph console. When it names the `STATEGRAPH_UI_BASE` host, the default, that host keeps the Stategraph console |
| `TERRAT_WEB_BASE_URL` | `https://app.terrateam.io` | Base of the run links in comments and commit checks when `STATEGRAPH_UI_BASE` and `TERRAT_UI_BASE` are unset |
| `TERRAT_SESSION_COOKIE_NAME` | `terrat_session`, set in the container | Orchestration session cookie. It must differ from the console `session` cookie on the shared origin, or a VCS OAuth callback signs the console user out. Set it container-wide: Stategraph expires it at sign-out |
| `TERRAT_BRAND` | unset | Brand of comments and commit-check names when the repository configuration names none. `.stategraph/config` or a `stategraph` centralized repository gives `stategraph`, and `.terrateam/config` or a `terrateam` one gives `terrateam`. Others get this value, or `stategraph` when unset. Any value except `stategraph` or `terrateam` is a configuration error: Orchestration does not start |
| `TERRAT_TELEMETRY_LEVEL` | `anonymous` | `anonymous` or `disabled`. Other values stop Orchestration at start |
| `TERRAT_TELEMETRY_URI` | `https://telemetry.terrateam.io` | Where anonymous telemetry goes |
| `TERRAT_ADMIN_TOKEN` | unset | Bearer token for the Orchestration admin endpoints |
| `TERRAT_DEFAULT_TIER` | `unlimited` | Default tier of a new installation |
| `TERRAT_EVENT_EVALUATOR_SLOTS` | `20` | Concurrent event evaluations |
| `TERRAT_STATEMENT_TIMEOUT` | `5s` | Statement timeout for the Orchestration queries |
| `TERRAT_VCS_CALL_TIMEOUT` | `20` | Timeout, in seconds, of one call to GitHub or GitLab. It must be a positive number: another value stops Stategraph at start |
| `TERRAT_REPO_TREE_RETENTION_DAYS` | `7` | Days of repo-tree history the daily retention task keeps: at least N days, up to N+1 day bounds, because the partitions are whole days. It must be an integer of at least 1: another value stops Orchestration at start |
| `TERRAT_INSTALLATION_RETENTION` | `off` | Deletion of the data of uninstalled GitHub and GitLab installations by a daily task. `off` runs no task. `schedule` records when the data of each uninstalled installation is due for deletion and deletes nothing. `delete` also deletes the data of each installation whose deletion is due and has no hold. Another value stops Orchestration at start |
| `TERRAT_INSTALLATION_RETENTION_DAYS` | `30` | Days the data of an installation is kept after its uninstall. It must be an integer of at least 1: another value stops Orchestration at start |
| `TERRAT_INSTALLATION_RETENTION_NOTICE_DAYS` | `7` | Days a deletion is recorded before it is due, at the least. It must be an integer of at least 0: another value stops Orchestration at start |
| `GITHUB_WORKFLOW_PATH_OVERRIDE` | unset | Path of the GitHub Actions workflow file that Orchestration dispatches, in place of the default |
| `TERRATUNNEL_API_ENDPOINT` | unset | Development only: `TERRAT_API_BASE` comes from a tunnel |
| `INFRACOST_PRICING_API_ENDPOINT` / `SELF_HOSTED_INFRACOST_API_KEY` | empty | Infracost pricing API endpoint and key, for cost estimation in pull requests. Without them, Orchestration uses the price book when `PRICING_DB_HOST` is set. See [Cost estimation in pull requests](/docs/orchestration/external-tools/infracost) |

### Upgrade from two databases

Stategraph reads these variables only to merge the two databases of an earlier release. See [Upgrade from two databases](/docs/admin/self-hosting/orchestration#upgrade-from-two-databases).

| Variable | Default | Description |
|----------|---------|-------------|
| `TERRAT_DB_NAME` | `terrateam` | Orchestration database of the earlier release. The merge copies its tables into the database of `DB_NAME`. It never takes `DB_NAME` |
| `TERRAT_DB_HOST` / `TERRAT_DB_PORT` / `TERRAT_DB_USER` / `TERRAT_DB_PASS` | the `DB_*` values | Connection to that database. Each unset one takes the matching `DB_*` value |
| `STATEGRAPH_FDW_HOST` / `STATEGRAPH_FDW_PORT` | `localhost` / `5432` | Where the PostgreSQL server reaches that database for the copy, which goes through `postgres_fdw`. The defaults fit when both databases are on one PostgreSQL server |
| `STATEGRAPH_MERGE_SIZE_LIMIT_MB` | `10240` | Largest Orchestration database, in MB, that a start merges. Above it, the start stops with a message, before it changes anything |
| `STATEGRAPH_MERGE_ABOVE_SIZE_LIMIT` | off | `true` or `1` merges an Orchestration database above `STATEGRAPH_MERGE_SIZE_LIMIT_MB` too |

### GitHub

An instance admin creates the GitHub App from the console, and Stategraph stores it in its database. The variables below pass an App that you manage outside the console. When `GITHUB_APP_ID` is set, they win over the stored App.

| Variable | Default | Description |
|----------|---------|-------------|
| `GITHUB_APP_ID` | unset | GitHub App ID. Setting it makes the environment the source of the App |
| `GITHUB_APP_PEM` | | Private key of the App. Literal `\n` sequences become newlines |
| `GITHUB_APP_CLIENT_ID` / `GITHUB_APP_CLIENT_SECRET` | | OAuth client of the App, for Orchestration and Stategraph. For tenant self-claim, Stategraph reads both or neither |
| `GITHUB_WEBHOOK_SECRET` | | Webhook secret of the App. Required with `GITHUB_APP_ID`: unset or empty, Orchestration does not start |
| `GITHUB_APP_URL` | unset | App install URL, behind the console **Install on GitHub** button. An App created from the console carries its own. Unset with `GITHUB_APP_ID`, the console says to install the App from the GitHub organization settings. Leave it unset, not empty |
| `GITHUB_API_BASE_URL` | `https://api.github.com` | GitHub Enterprise Server API base |
| `GITHUB_API_CACHE_CAPACITY_MB` | `100` | Capacity, in MB, of the process-wide cache that revalidates GitHub responses. Unset reads as the default. Only a positive integer is accepted: an empty, malformed, zero, or negative value stops Orchestration at start |
| `GITHUB_API_CACHE_404_TTL_SECONDS` | `60` | Lifetime, in seconds, of a cached GitHub 404 response. Unset reads as the default. Only a positive integer is accepted: an empty, malformed, zero, or negative value stops Orchestration at start |
| `GITHUB_API_CACHE_404_CAPACITY_KB` | `1024` | Capacity, in KB, of the cache that replays GitHub 404 responses. Same validation as `GITHUB_API_CACHE_404_TTL_SECONDS` |
| `GITHUB_WEB_BASE_URL` | `https://github.com` | GitHub Enterprise Server web base |
| `GITHUB_RATE_LIMIT_MAX_WAIT` | `10` | Longest pause, in seconds, that the GitHub client takes before a request. A longer pause fails the request instead of waiting for it. An unreadable `retry-after` header counts as a 30-second wait, so at the default such a request fails. The tenant-claim GitHub client ignores every `GITHUB_RATE_LIMIT_*` knob. It must be a positive number: another value stops Orchestration at start |
| `GITHUB_RATE_LIMIT_LOG_WAIT_THRESHOLD` | `5` | Pause length, in seconds, at or above which the client logs and reports a rate-limit wait. Shorter pauses are taken in silence. It must be a positive number: another value stops Orchestration at start |

### GitLab

| Variable | Default | Description |
|----------|---------|-------------|
| `GITLAB_APP_ID` | unset | Application ID of a GitLab OAuth application. A non-empty value turns on GitLab in Orchestration |
| `GITLAB_APP_SECRET` | unset | Application secret. Required with `GITLAB_APP_ID`, or Orchestration does not start |
| `GITLAB_ACCESS_TOKEN` | unset | Access token with the `api` scope. Required with `GITLAB_APP_ID`, or Orchestration does not start |
| `GITLAB_API_BASE_URL` | `https://gitlab.com` | Root URL of a self-managed instance, for example `https://gitlab.example.com`, without `/api/v4`. Orchestration and the GitLab connect step of the console use it |
| `GITLAB_WEB_BASE_URL` | `https://gitlab.com` | Web URL of a self-managed instance, for example `https://gitlab.example.com`. Only Orchestration reads it |

## Cost estimation

See [Enable cost estimation](/docs/admin/self-hosting/cost).

| Variable | Default | Description |
|----------|---------|-------------|
| `STATEGRAPH_COST_ENABLED` | off | `true` or `1` turns on cost estimation |
| `STATEGRAPH_PRICING_SERVICE_URL` | `http://localhost:8090` | Pricing endpoint. Set it only for an external pricing service |
| `STATEGRAPH_PRICING_DEFAULT_REGION` | `us-east-1` | Region for a resource that does not specify one |
| `STATEGRAPH_COST_SCHEDULE_HOURS` | `24` | Interval of the scheduled per-state cost recompute |
| `STATEGRAPH_COST_EVENT_DEBOUNCE_HOURS` | `6` | Minimum gap before an apply triggers a recompute |
| `STATEGRAPH_COST_PRICING_CALL_TIMEOUT_SECONDS` | `30` | Timeout of one pricing call |
| `PRICING_DB_HOST` / `PRICING_DB_PORT` / `PRICING_DB_USER` / `PRICING_DB_PASSWORD` / `PRICING_DB_NAME` | `db` / `5432` / `stategraph` / `stategraph` / `cloud_pricing` | Price-book database. It does not take `DB_*`, but the `load-pricing-data` loader does, for host, port, user, and password. When `PRICING_DB_HOST` is set, Orchestration also answers Infracost pricing requests from this database, unless `INFRACOST_PRICING_API_ENDPOINT` and `SELF_HOSTED_INFRACOST_API_KEY` are both set |
| `PRICING_DB_SSLMODE` | `disable` | `disable` or `require`. Set it to `require` for a remote pricing database. With `PRICING_DB_HOST` set, `verify-ca` and `verify-full` can stop Stategraph at start, and the pricing service does not accept `allow` or `prefer` |
| `PRICING_REFRESH_HOURS` | `168` | Price-book refresh interval. `0` turns off the refresh |
| `PRICING_DATA_URL` | the price book that Stategraph hosts | Where the loader downloads `products.csv.gz` from |
| `LISTEN_ADDR` | `:8090` | Pricing endpoint listen address. It has no authentication: do not publish the port |

## MCP server

Enterprise only. See [MCP server](/docs/ai/mcp).

| Variable | Default | Description |
|----------|---------|-------------|
| `STATEGRAPH_MCP_ENABLED` | `true` | `true` or `1` turns the MCP server on. Any other value that is not empty turns it off |
| `STATEGRAPH_MCP_DOCS_URL` | the docs of your server's version | The docs that `search_docs` reads, over `https`, `http`, or `file://`. Another scheme stops the server at start. Empty turns the docs tools off |

## Security scanning

See [Enable security scanning](/docs/admin/self-hosting/security-scanning).

| Variable | Default | Description |
|----------|---------|-------------|
| `STATEGRAPH_SECURITY` | off | `true` or `1` turns on security scanning |
| `STATEGRAPH_SECURITY_SCHEDULE_HOURS` | `24` | Scheduled rescan interval per state |
| `STATEGRAPH_SECURITY_EVENT_DEBOUNCE_HOURS` | `1` | Minimum gap before an apply triggers another scan |

## Read by the CLI, not the server

The `stategraph` CLI reads these when it runs, by hand or on a runner. The server ignores them.

| Variable | Description |
|----------|-------------|
| `TF_CMD` | Terraform or tofu binary that the CLI runs. It must exist when set |
| `STATEGRAPH_ACTUATOR_CHUNK_SIZE` | Size of the chunks that the CLI uploads |
| `STATEGRAPH_FETCH_RESULT_PARALLELISM` | Parallelism of the CLI result fetches |
| `STATEGRAPH_REMOTE_MODULE_BATCH_BYTES` | Byte budget of the query of one batch of the CLI's committed reads. The default leaves room under the 8 KiB request line of the server image's nginx. A value that is not a positive integer falls back to the default |
| `STATEGRAPH_REMOTE_MODULE_PARALLELISM` | How many batch requests of the CLI's committed reads are in flight at once. A value that is not a positive integer falls back to the default |

## Not supported

Stategraph ignores `CUSTOM_CA_CERT`: the container installs no certificates at start. To trust a custom CA, build a derived image. See [Self-signed certificates](/docs/orchestration/security/self-signed-certificates).

If a configuration change has no effect, check the server metrics first: see [Observability](/docs/admin/operations/observability). Otherwise, [contact support](/docs/support) with your server logs and deployment version.

## Next steps

- [Docker Compose](/docs/admin/self-hosting/docker-compose): the reference setup
- [Connect GitHub or GitLab](/docs/admin/self-hosting/orchestration)
- [Upgrades](/docs/admin/operations/upgrades): variables whose behavior changed between releases

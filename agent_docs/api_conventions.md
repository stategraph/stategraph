# API Schema and HTTP Conventions

## API Schema Boundary (Strict Enforcement)

All request and response types must be defined in `api.json` (`api_schemas/stategraph/api.json`).

- Never define custom request types in endpoint files
- Never construct raw JSON responses using `` `Assoc `` and `` `String ``
- Always use generated types from `Sgs_api_components_*` modules
- Response body for every HTTP status code must match the type defined in `api.json`
- If api.json defines an empty response, use an empty string body
- Every schema, property, and query parameter added to `api.json` carries a `"description"` — concise, on-point, sentence-case prose ending in a period. Name the units/format and the null/absent semantics when they exist (see `cost-breakdown-entry` for the style). Don't put a `description` beside a bare `$ref` (OpenAPI 3.0 ignores it); describe the referenced component instead. Keep the file `jq -S` normalized: insert keys in sorted position.

See `code/src/sgs_service_users/sgs_service_users_ep_create.ml` for response type usage.

**Never manually parse JSON with `Yojson.Safe.Util`.** Always use generated `of_yojson` functions. See `code/src/sgs_service_auth/sgs_service_auth_ep_login_password.ml` for correct request parsing with error handling.

## Paginated List Endpoints

An endpoint that serves "a page of rows plus a `Link` header" is built on MQL, not on a hand-rolled
cursor query (#1720): build the query as an `Mql.Build` AST (over a table of the MQL catalog in
`code/src/sgs_mql/sgs_mql_paged.ml`, backed by a tenant-scoped CTE in
`code/src/sgs_mql/sql/select_mql_page.sql`) and serve it through `Sgs_mql_paged.respond`, which
supplies the row limit, the keyset cursor, the `Link` next/prev
headers and the uniform 400/500 answers. Declare `400: bad-request-err` on the path
(`APPLY_PAGE_ERR`, `TIMEOUT_ERR`). Per-resource authorization stays in the endpoint, before the page
is served.

See `code/src/sgs/sgs_ep_tx_output.ml` (a plain endpoint) and `code/src/sgs/sgs_security_paged_endpoint.ml`
(a functor adding endpoint-family concerns on top).

## Request Body Decoding

Initial JSON decoding happens in the router via `/* Body.decode ~json:...`, not in the endpoint.

See `code/src/sgs_service_users/sgs_service_users.ml` for router-level decoding.

## Error Types

- Error variants must be self-describing without string payloads
- Prefer multiple specific variants over generic variant with string
- All error variants must end with `_err` suffix

See `code/src/sgs/sgs_authorization.mli` for a clean error type definition.

## HTTP Error Responses

Use the `error-response` type from api.json with `id` (ALL_CAPS machine identifier) and `data` (optional human message).

See `code/src/sgs_service_auth/sgs_service_auth_ep_login_password.ml` for error response construction.

Common error IDs: `INVALID_REQUEST_BODY`, `INVALID_CREDENTIALS`, `OAUTH_MODE_ENABLED`, `PASSWORD_VALIDATION_FAILED`, `SETUP_ALREADY_COMPLETE`, `NOT_FOUND_USER`.

## Logging

ALL log messages must include:
1. `Brtl_ctx.token` as the first parameter
2. An ALL_CAPS_IDENTIFIER immediately after the token

Format: `"%s : ALL_CAPS_IDENTIFIER : Human-readable message" (Brtl_ctx.token ctx) ...args`

See `code/src/sgs_setup/sgs_setup_ep_admin_create.ml` for correct log format.

Every error handler in an EP file MUST include a log statement:
- `Logs.err` - Database errors, unexpected errors, system failures
- `Logs.warn` - Validation failures, permission denied, business logic errors
- `Logs.info` - Successful operations

See `code/src/sgs_setup/sgs_setup_ep_admin_create.ml` for error handler with log.

Common identifiers: `LOGIN_SUCCESS`, `LOGIN_FAILED`, `OAUTH_MODE_ACTIVE`, `ACCESS_DENIED`, `ADMIN_REQUIRED`, `USER_CREATED`, `USER_UPDATED`, `USER_DELETED`, `PASSWORD_CHANGED`, `VALIDATION_FAILED`, `DB_ERROR`, `UNEXPECTED_ERROR`, `SETUP_COMPLETE`.

Verify all logs have identifiers:
```bash
grep -n 'Logs\.(info\|warn\|err)' code/src/sgs/sgs_ep_*.ml | grep -v '[A-Z_]\{2,\}'
```

## API Type Generation

When `api_schemas/stategraph/api.json` is modified, regenerate **both** backend and frontend types:

### Backend (OCaml)

```bash
cd code
make stategraph-api            # Regenerate OCaml types from api.json
```

This runs the OpenAPI code generator and overwrites all files in `code/src/sgs_api/`. **Never hand-write files in `sgs_api/`** — they are generated and will be overwritten. After regenerating, rebuild with `make stategraph` to verify the generated types compile.

If `make stategraph-api` changes the type of a field (e.g. `string` → variant with enum), update all code that references that type to use the new constructors.

### Frontend (TypeScript)

```bash
cd code/src/hermes
npm run generate-api-types     # Regenerate TypeScript from OpenAPI
npm run check-api-types        # Verify types match api.json
```

## Session Management

Use `Sgs_user_session.Session.fetch_key` instead of querying encryption keys directly. See `code/src/sgs_service_auth/sgs_service_auth_ep_login_password.ml`.

---
title: Group Rules
description: Grant Stategraph plan, apply, and admin rights from identity provider groups, kept in step with the provider, with tenant-scoped group rules.
order: 7
---


Group rules grant capabilities to users from the groups that their identity provider reports. A rule pairs a condition on group membership with a capability grant. Each rule belongs to one tenant, and grants capabilities only in that tenant.

With a minimal [default capability](/docs/admin/access-control/access-tokens#default-capabilities-for-new-users) for new users, your identity provider controls access: a user's groups set what the user can plan, apply, or administer.

## How rules apply

At each sign-in through an OAuth or OIDC provider that reports the user's groups, and at each read of the groups after it (see below), Stategraph recomputes the user's capabilities. The result reaches the user's browser sessions and access tokens at their next request, and an access token can do no more than it was created with. The result is the union of:

- The user's baseline: the system-wide default, plus any rights granted to the user directly.
- The grants of every rule whose condition matches the user's groups.

A right that a rule grants comes back at the next read of the user's groups, even after a tenant admin removes it from the user. To take it away, remove the user from the group, or delete the rule.

### When a change of groups takes effect

When the provider gives Stategraph a way to read the user's groups again without the user, Stategraph keeps it, encrypted with `STATEGRAPH_OAUTH_COOKIE_SECRET`:

| Provider | Reads the groups again with |
|----------|-----------------------------|
| GitHub | The user's token of the sign-in |
| OIDC | The refresh token, which the provider issues when the sign-in requests `offline_access`. See [OIDC groups](/docs/admin/access-control/oidc#groups) |
| Google, with a group lookup | The service account |

The group grants of such a sign-in hold for the groups lifetime after Stategraph last read the groups. The first request of the user after that, from a browser session or an access token, waits while Stategraph reads the groups again and recomputes the capabilities, then gets the result. So a user removed from a group can use its grants at most one lifetime after their groups were last read, without a new sign-in, as long as the provider answers.

- The groups lifetime is the shortest among the tenants whose rules grant the user something. A tenant admin sets the lifetime of their tenant with `stategraph caps group settings set-ttl-minutes`, from 5 minutes to a week; a tenant that sets none takes `STATEGRAPH_OAUTH_GROUPS_TTL_MINUTES` (60 by default). An operator can set the lifetimes of tenants in the server's configuration instead, with `STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES` (for example `Default=30`): these win, and tenant admins cannot change them. A new lifetime applies at each user's next read of their groups.
- If the provider no longer vouches for the user, the group grants go at once. For example, the user left the GitHub organizations of `STATEGRAPH_OAUTH_GITHUB_ORG`, revoked the token, or the provider refuses the refresh token.
- If the provider does not answer, the group grants hold for the groups grace past the lifetime, so that an outage of the provider does not take them away. A request waits at most 10 seconds for the read, which then finishes in the background. If the read fails, Stategraph waits 5 minutes before the next one. When the grace ends without an answer, the user keeps their baseline until a read or a sign-in succeeds.
- The groups grace is the shortest among the tenants whose rules grant the user something. A tenant admin sets the grace of their tenant with `stategraph caps group settings set-grace-hours`, from 0 to 168 hours; a tenant that sets none takes `STATEGRAPH_OAUTH_GROUPS_GRACE_HOURS` (24 by default). `STATEGRAPH_OAUTH_GROUPS_TENANTS_GRACE_HOURS` sets the graces of tenants in the server's configuration, as `STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES` does the lifetimes. With a grace of 0, the group grants go at the end of the lifetime when the provider does not answer.
- Groups are not stored. During the grace, the user keeps the group grants of the last read, so a rule deleted or changed meanwhile reaches them when the provider answers again or when the grace ends.
- A new group, or a new rule, reaches the user at their next sign-in or at the next read of their groups.

When the provider gives no such way, as with an OIDC sign-in that does not request `offline_access`, the group grants reach the user's browser sessions, which last at most 24 hours, and not their access tokens. Stategraph logs `OAUTH2_GROUPS_NOT_RENEWABLE` at such a sign-in.

The admins of a tenant manage its rules, and an installation admin can manage the rules of any tenant. So every `stategraph capabilities group` command takes `--tenant` (or `STATEGRAPH_TENANT_ID`). `stategraph caps` is an alias for `stategraph capabilities`.

## Conditions

A condition is a JSON object:

| Condition | Meaning |
|-----------|---------|
| `{"group": "<glob>"}` | The user is in a group matching the glob. |
| `{"any": [<cond>, ...]}` | At least one of the conditions holds. |
| `{"all": [<cond>, ...]}` | Every condition holds. |

A group matches by exact name, or by a prefix glob that ends in `*`:

- `{"group": "platform-eng"}` matches one group.
- `{"group": "eng-*"}` matches `eng-web`, `eng-db`, and so on.
- `{"any": [{"group": "developers"}, {"group": "devops"}]}` matches either of two groups.
- `{"group": "github:Acme/platform"}` matches the members of the team `platform` of the GitHub organization `Acme`, and `{"group": "github:Acme"}` the members of the organization, with [GitHub sign-in](/docs/admin/access-control/github#what-stategraph-reads-from-github).

## stategraph capabilities group create

Create a rule that grants capabilities to the members of the matching groups when they sign in.

```bash
stategraph capabilities group create --tenant <tenant-id> [capability flags] '<condition-json>'
```

| Flag | Description |
|------|-------------|
| `--tenant <uuid>` | ID of the tenant. Required, or set `STATEGRAPH_TENANT_ID`. The rule's capabilities are scoped to this tenant. |
| `--admin` | Grant admin, scoped to `--tenant`. |
| `--plan` | Grant plan (preview), scoped to `--tenant`. Narrow it further with `--plan-modified` or `--plan-pulled-in`. |
| `--plan-modified <STATE_ID=PATTERN>` | Restrict plan to the directly modified resources in a state that match PATTERN (repeatable). |
| `--plan-pulled-in <STATE_ID=PATTERN>` | Restrict what plan can pull in: the resources pulled in as cone or blast dependencies in that state must match PATTERN (repeatable). |
| `--apply` | Grant apply (commit), scoped to `--tenant`. Narrow it further with `--apply-modified` or `--apply-pulled-in`. |
| `--apply-modified <STATE_ID=PATTERN>` | Restrict apply to the directly modified resources in a state that match PATTERN (repeatable). |
| `--apply-pulled-in <STATE_ID=PATTERN>` | Restrict what apply can pull in: the resources pulled in as cone or blast dependencies in that state must match PATTERN (repeatable). |
| `--freeze` | Grant freeze, scoped to `--tenant`. |
| `--users-manage` | Grant users-manage, scoped to `--tenant`. |
| `--read-sensitive` | Grant read-sensitive, scoped to `--tenant`. Narrow it further with `--read-sensitive-state`. |
| `--read-sensitive-state <STATE>` | Restrict read-sensitive to these states in `--tenant` (repeatable). A value is a state id, a prefix that ends in `*`, `*` alone, or a leading `!` to refuse. |
| `--capabilities-json <json>` | Raw grant capabilities JSON object. Mutually exclusive with the individual capability flags. The request is refused if this grant reaches beyond the scope of `--tenant`. |
| `--capabilities-file <file>` | As `--capabilities-json`, but read the JSON object from a file. Cannot be combined with `--capabilities-json` or the individual capability flags. |
| `--description <text>` | Optional description of the rule. |

State patterns have the same `STATE_ID=PATTERN` form as for [access tokens](/docs/admin/access-control/access-tokens): `*` for the whole state, a prefix such as `sid=module.foo.*`, and a leading `!` to deny.

A rule cannot grant installation-level capabilities: unscoped `admin`, `sudo`, and access-token create and refresh. Stategraph refuses a grant that names another tenant, or a state that another tenant owns.

## stategraph capabilities group list

List the tenant's rules.

```bash
stategraph capabilities group list --tenant <tenant-id>
```

With `--format json`, each rule has `id`, `condition`, `grant`, `description`, `created_at`, and `created_by`.

## stategraph capabilities group show

Show one rule by id.

```bash
stategraph capabilities group show --tenant <tenant-id> <rule-id>
```

## stategraph capabilities group delete

Delete a rule by id.

```bash
stategraph capabilities group delete --tenant <tenant-id> <rule-id>
```

The rule stops applying at the next read of each affected user's groups, or at their next sign-in when their groups cannot be read again. An unknown id, a rule of another tenant, or a rule already deleted returns `404`.

## stategraph capabilities group settings

Show or change the groups lifetime and the groups grace of a tenant.

```bash
stategraph capabilities group settings show --tenant <tenant-id>
stategraph capabilities group settings set-ttl-minutes --tenant <tenant-id> 30
stategraph capabilities group settings set-grace-hours --tenant <tenant-id> 0

# Use the installation default again
stategraph capabilities group settings set-ttl-minutes --tenant <tenant-id> --default
```

For what the two settings do, see [When a change of groups takes effect](#when-a-change-of-groups-takes-effect). For the options, see [the CLI reference](/docs/cli/capabilities).

## Example: two teams, two states

Rights for two teams and two states in one tenant:

```bash
# The tenant these rules apply within (also settable via STATEGRAPH_TENANT_ID).
TENANT=<tenant-id>

# Baseline for everyone: can plan, nothing else.
stategraph caps default set --plan

# Anyone in an "eng-*" group may also apply within this tenant.
stategraph caps group create '{"group":"eng-*"}' --tenant "$TENANT" \
  --apply --description "Engineers may apply"

# Anyone in "platform-admins" is an admin of this tenant.
stategraph caps group create '{"group":"platform-admins"}' --tenant "$TENANT" \
  --admin --description "Platform admins"

# team-a owns the prod-network state: this rule lets it plan and apply changes to that state only. A change may still pull in resources from other states of the tenant.
stategraph caps group create '{"group":"team-a"}' --tenant "$TENANT" \
  --plan-modified '<prod-network-state-id>=*' --apply-modified '<prod-network-state-id>=*' \
  --description "team-a owns prod-network"

# team-b owns the prod-db state.
stategraph caps group create '{"group":"team-b"}' --tenant "$TENANT" \
  --plan-modified '<prod-db-state-id>=*' --apply-modified '<prod-db-state-id>=*' \
  --description "team-b owns prod-db"
```

For a signed-in user, the `capabilities` object of [`stategraph user whoami`](/docs/cli/user) shows the result.

## API

| Method | Endpoint | Purpose |
|--------|----------|---------|
| `GET` | `/api/v1/tenants/{tenant_id}/caps/group-rules` | List the tenant's active rules. |
| `POST` | `/api/v1/tenants/{tenant_id}/caps/group-rules` | Create a rule. The body has `condition`, `grant` (a capabilities object), and an optional `description`. The response is the new `id`. |
| `GET` | `/api/v1/tenants/{tenant_id}/caps/group-rules/{id}` | Show a rule. |
| `DELETE` | `/api/v1/tenants/{tenant_id}/caps/group-rules/{id}` | Delete a rule. |
| `GET` | `/api/v1/tenants/{tenant_id}/caps/group-settings` | Show the groups lifetime and the groups grace of the tenant. |
| `PUT` | `/api/v1/tenants/{tenant_id}/caps/group-settings` | Replace both. The body has `groups_ttl_minutes` and `groups_grace_hours`. `null` takes the installation default. |

All need admin of the tenant (`403` otherwise). Create returns `400` when the condition is malformed or the grant is invalid, and `422` when the grant reaches beyond the tenant. A settings change returns `400` when a value is out of bounds, and `409` when it changes a value that the server configuration sets. For such a setting, send the value that the `GET` returns.

## Next steps

- [Access Tokens and Capabilities](/docs/admin/access-control/access-tokens): the capability model and new-user defaults
- [Tenants and Administration](/docs/admin/access-control/tenants): instance admin versus tenant admin
- [OIDC Setup](/docs/admin/access-control/oidc), [Google OAuth Setup](/docs/admin/access-control/google-oauth), and [GitHub OAuth Setup](/docs/admin/access-control/github): the providers that report groups

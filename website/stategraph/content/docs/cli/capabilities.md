---
title: Capabilities Commands
description: Use the stategraph capabilities commands to set the default capabilities of new users and to grant capabilities by identity provider group.
order: 14
---


The `stategraph capabilities` commands set the system-wide default capabilities of new users, and manage group rules that grant capabilities to the members of an identity provider group. `stategraph caps` is an alias.

For the capability model, see [Access tokens and capabilities](/docs/admin/access-control/access-tokens). For identity provider groups, see [Group rules](/docs/admin/access-control/group-rules).

## Commands

| Command | Description |
|---------|-------------|
| `stategraph capabilities default show` | Show the default capabilities of new users |
| `stategraph capabilities default set` | Set the default capabilities of new users |
| `stategraph capabilities group create` | Create a group rule |
| `stategraph capabilities group list` | List the group rules |
| `stategraph capabilities group show` | Show a group rule by ID, and what it grants |
| `stategraph capabilities group delete` | Delete a group rule by ID |
| `stategraph capabilities group settings show` | Show the groups lifetime and grace of a tenant |
| `stategraph capabilities group settings set-ttl-minutes` | Set the groups lifetime of a tenant |
| `stategraph capabilities group settings set-grace-hours` | Set the groups grace of a tenant |

Each command takes `--api-base` (or `STATEGRAPH_API_BASE`) and `--format` (`table` by default, `json`, or `simple`). The `group` commands also take `--tenant` (or `STATEGRAPH_TENANT_ID`).

## Capability flags

`default set` and `group create` take the capability flags of [`stategraph user access-tokens create`](/docs/cli/user), with the scope differences after the table.

| Flag | Description |
|------|-------------|
| `--admin` | Grant the admin capability. |
| `--plan` | Grant the plan capability. Narrow it with `--plan-modified` / `--plan-pulled-in`. |
| `--plan-modified <STATE_ID=PATTERN>` | Limit plan to the directly modified resources in a state that match PATTERN. Repeatable. |
| `--plan-pulled-in <STATE_ID=PATTERN>` | Limit the resources that plan pulls in from a state, as cone or blast dependencies, to those that match PATTERN. Repeatable. |
| `--apply` | As `--plan`, for apply. |
| `--apply-modified <STATE_ID=PATTERN>` | As `--plan-modified`, for apply. |
| `--apply-pulled-in <STATE_ID=PATTERN>` | As `--plan-pulled-in`, for apply. |
| `--freeze` | Grant the freeze capability. |
| `--users-manage` | Grant the users-manage capability. |
| `--read-sensitive` | Grant the read-sensitive capability. `default set` reads every tenant and state unless `--read-sensitive-tenant` or `--read-sensitive-state` is given; `group create` reads the states of `--tenant` only. |
| `--capabilities-json <json>` | Raw capabilities JSON object. You cannot use it with the individual flags. |
| `--capabilities-file <file>` | As `--capabilities-json`, but read the JSON object from a file. Cannot be combined with `--capabilities-json` or the individual capability flags. |

A pattern is one of:

- `*`, for the whole state: `sid=*`
- a prefix: `sid=module.foo.*`
- a leading `!`, to deny: `sid=!module.foo.output.*`

Repeated flags add their patterns together.

A STATE_ID of `*` stands for the states that no other value of the same flag names. To leave one state out, pass `--plan-modified '*=*' --plan-modified 'sid=!*'`. A STATE_ID cannot start with `!`.

Without `--plan-pulled-in` or `--apply-pulled-in`, what a change pulls in is not limited beyond the tenants that the capability reaches, whatever `--plan-modified` or `--apply-modified` says.

`default set` also accepts `--admin-tenant`, `--plan-tenant`, `--apply-tenant`, `--freeze-tenant`, `--users-manage-tenant`, `--sudo-user`, `--access-token-create`, `--access-token-refresh`, and `--read-sensitive-tenant`, as `access-tokens create` does. `group create` does not take these: each capability that a rule grants is scoped to the `--tenant` of the rule. `group create` takes `--read-sensitive-state <STATE>` (repeatable) to limit its read-sensitive grant to the states that match. As for `default set`, a `--read-sensitive-state` value alone grants the capability, scoped to the same tenant.

## stategraph capabilities default show

```bash
stategraph capabilities default show
```

The output is the `field | value` capability table that `stategraph user whoami` prints:

```text
field                   value
----------------------  ------
capabilities
  admin                 (none)
  access-token-create   false
  access-token-refresh  false
  plan
    modified
      * / *             *
    pulled-in
      * / *             *
  apply
    modified
      * / *             *
    pulled-in
      * / *             *
  read-sensitive        (none)
  freeze                (none)
  sudo                  (none)
  users-manage          (none)
```

Under `plan` and `apply`, each row is `<tenant> / <state>` and the address patterns that the capability reaches there. `*` matches everything, a leading `!` refuses, and `(none)` means that nothing is granted.

## stategraph capabilities default set

Replaces the default capabilities of new users, and prints the new default as `default show` does.

- Give at least one capability flag, `--capabilities-json`, or `--capabilities-file`. With none, the command fails.
- Every default is replaced: a capability that you do not pass is no longer granted. To change one capability, save the output of `stategraph capabilities default show --format json`, edit it, and pass it back with `--capabilities-file`.
- The new default applies to users created after it, not to existing users.

```bash
# New users start with plan-only rights
stategraph capabilities default set --plan
```

## stategraph capabilities group create

Each rule is scoped to a tenant. It grants capabilities only in that tenant, and the admins of that tenant manage it. An installation admin can manage the rules of any tenant.

```bash
stategraph capabilities group create --tenant <tenant-id> [capability flags] [--description <text>] <condition-json>
```

### Arguments

| Argument | Required | Description |
|----------|----------|-------------|
| `<condition-json>` | Yes | The rule condition, a JSON object: `{"group": <glob>}`, `{"any": [<cond>, ...]}`, or `{"all": [<cond>, ...]}`. A group matches by exact name, or by a prefix glob that ends in `*`: `{"group": "eng-*"}` matches `eng-web`, `eng-db`, and so on. To match a GitHub team, use `github:<organization>/<team slug>`, with the organization spelled as GitHub spells it: `{"group": "github:Acme/platform"}`. `github:<organization>` matches every member of the organization. Both work only for users who sign in with GitHub. Teams match only for the organizations in `STATEGRAPH_OAUTH_GITHUB_ORG`. See [Group Rules](/docs/admin/access-control/group-rules). |

### Options

| Option | Required | Description |
|--------|----------|-------------|
| `--tenant` | Yes | Tenant ID (UUID), or set `STATEGRAPH_TENANT_ID`. |
| `--description` | No | A description for people to read. |
| `--capabilities-json` | No | Raw capabilities JSON to grant. Refused if the grant reaches beyond `--tenant`. |
| `--capabilities-file` | No | As `--capabilities-json`, but read the JSON object from a file. Cannot be combined with `--capabilities-json` or the individual capability flags. |

The [capability flags](#capability-flags) select what the rule grants.

### Example

Plan-only rights for everyone, apply for engineers, and per-team ownership of two states:

```bash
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

Output:

```text
id
------------------------------------
9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d
```

## stategraph capabilities group list

```bash
stategraph capabilities group list --tenant <tenant-id>
```

The default table shows `id`, `created_at`, `condition`, and `description`. `--format json` gives the full rule objects, which also include `created_by` and the `grant` capabilities object.

## stategraph capabilities group show

```bash
stategraph capabilities group show --tenant <tenant-id> <rule-id>
```

The default table shows `id`, `created_at`, `created_by`, `condition`, `description`, and the capability rows that `default show` prints. `--format json` gives the full rule object.

## stategraph capabilities group delete

```bash
stategraph capabilities group delete --tenant <tenant-id> <rule-id>
```

The command prints the `id` of the deleted rule.

## stategraph capabilities group settings show

The groups lifetime of a tenant bounds how long the group grants of its rules hold after the identity provider last confirmed the groups of a user. Its groups grace is how much longer they hold while the provider does not answer. A user's lifetime is the shortest among the tenants whose rules grant them something, and so is their grace. See [When a change of groups takes effect](/docs/admin/access-control/group-rules#when-a-change-of-groups-takes-effect).

```bash
stategraph capabilities group settings show --tenant <tenant-id>
```

Output:

```text
field                       value
--------------------------  ---------
groups_ttl_minutes          (default)
default_groups_ttl_minutes  60
groups_ttl_configured       false
groups_grace_hours          (default)
default_groups_grace_hours  24
groups_grace_configured     false
```

`(default)` means that the tenant sets no value and takes the installation default: `default_groups_ttl_minutes` (`STATEGRAPH_OAUTH_GROUPS_TTL_MINUTES` on the server) or `default_groups_grace_hours` (`STATEGRAPH_OAUTH_GROUPS_GRACE_HOURS`). With `--format json`, the output leaves out `groups_ttl_minutes` or `groups_grace_hours` in that case. `groups_ttl_configured` is `true` when the server's configuration sets the lifetime of the tenant (`STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES`), and `groups_grace_configured` when it sets its grace (`STATEGRAPH_OAUTH_GROUPS_TENANTS_GRACE_HOURS`): `settings set-ttl-minutes` or `settings set-grace-hours` cannot change it then.

The admins of the tenant can show and set its group settings. An installation admin can do so for any tenant.

## stategraph capabilities group settings set-ttl-minutes

Sets the groups lifetime of a tenant, or makes it take the installation default again, and prints the new settings as `settings show` does.

```bash
stategraph capabilities group settings set-ttl-minutes --tenant <tenant-id> (<minutes> | --default)
```

| Option | Required | Description |
|--------|----------|-------------|
| `--tenant` | Yes | Tenant ID (UUID), or set `STATEGRAPH_TENANT_ID`. |
| `<minutes>` | One of the two | The groups lifetime, in minutes, from `5` to `10080` (a week). The server refuses a value outside these bounds, and refuses any change to a tenant whose lifetime its configuration sets. |
| `--default` | One of the two | Take the installation default lifetime. |

A change applies at each user's next read of their groups: their next sign-in, or their first request after their current lifetime ends.

```bash
# Group grants of this tenant's rules hold for 15 minutes after the groups were last read
stategraph caps group settings set-ttl-minutes --tenant "$TENANT" 15

# Back to the installation default
stategraph caps group settings set-ttl-minutes --tenant "$TENANT" --default
```

## stategraph capabilities group settings set-grace-hours

Sets the groups grace of a tenant, or makes it take the installation default again, and prints the new settings as `settings show` does. The grace is how long past their lifetime the group grants of the tenant's rules hold while the identity provider does not answer. An answer of the provider ends it: a user it no longer vouches for loses the group grants at once.

```bash
stategraph capabilities group settings set-grace-hours --tenant <tenant-id> (<hours> | --default)
```

| Option | Required | Description |
|--------|----------|-------------|
| `--tenant` | Yes | Tenant ID (UUID), or set `STATEGRAPH_TENANT_ID`. |
| `<hours>` | One of the two | The groups grace, in hours, from `0` to `168` (a week). `0` removes the group grants at the end of their lifetime when the provider does not answer. The server refuses a value outside these bounds, and refuses any change to a tenant whose grace its configuration sets. |
| `--default` | One of the two | Take the installation default grace. |

A change applies at each user's next read of their groups.

```bash
# Group grants of this tenant's rules go at the end of their lifetime if the provider does not answer
stategraph caps group settings set-grace-hours --tenant "$TENANT" 0

# Back to the installation default
stategraph caps group settings set-grace-hours --tenant "$TENANT" --default
```

## Next steps

- [Access tokens and capabilities](/docs/admin/access-control/access-tokens): the capability model and tokens.
- [Group rules](/docs/admin/access-control/group-rules): identity provider groups and capabilities.
- [User Commands](/docs/cli/user): `whoami` shows the capabilities of a session.
- [Tenants and administration](/docs/admin/access-control/tenants): installation and tenant admins.

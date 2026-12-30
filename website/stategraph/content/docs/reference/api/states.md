---
title: States
description: API endpoints that create, import, export, and delete states, serve the Terraform HTTP backend, and read instances, modules, and summaries.
order: 6
---


These endpoints create, import, export, and delete states, serve the Terraform HTTP backend, and read the instances, blast radius, modules, and summaries of states.

## States

### List states

```text
GET /api/v1/tenants/{tenant_id}/states
```

Returns all states of a tenant.

| Parameter | Type | Required | Description |
|-----------|------|----------|-------------|
| `tenant_id` | path | Yes | Tenant ID |
| `page` | query | No | Pagination cursor |
| `limit` | query | No | Max results (default: 20, maximum: 100) |
| `q` | query | No | Accepted, but the server ignores it |
| `tz` | query | No | Accepted, but the server ignores it |

Response:

```json
{
  "results": [
    {
      "id": "550e8400-e29b-41d4-a716-446655440000",
      "name": "networking",
      "group_id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
      "workspace": "default",
      "created_at": "2024-01-15T10:30:00Z"
    }
  ]
}
```

### Create state

```text
POST /api/v1/tenants/{tenant_id}/states
```

Creates a state.

Request body:

```json
{
  "name": "networking",
  "group_id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
  "workspace": "production"
}
```

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `name` | string | Yes | State name |
| `group_id` | uuid | No | Group identifier (UUID; defaults to a generated UUID) |
| `workspace` | string | No | Workspace name (default: `default`) |

Response: `201 Created` with the state object. `409`: the group already has this workspace (`STATE_WORKSPACE_CONFLICT`), or the tenant already has this name (`STATE_NAME_CONFLICT`). `423`: a freeze covers the workspace.

### Import state

```text
POST /api/v1/tenants/{tenant_id}/states/import
```

Imports an existing Terraform state file.

Request body:

```json
{
  "name": "networking",
  "group_id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
  "workspace": "production",
  "state": { ... },
  "tags": { "source": "migration" }
}
```

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `name` | string | Yes | State name |
| `state` | object | Yes | Terraform state JSON |
| `group_id` | uuid | No | Group identifier (UUID; defaults to a generated UUID) |
| `workspace` | string | No | Workspace name |
| `tags` | object | No | Accepted, but the server ignores it |

Response: `201 Created` with the state object. `400`: the state is not valid. `423`: a freeze covers the workspace.

### Export state

```text
GET /api/v1/states/{state_id}/export
```

Returns the full Terraform state as JSON, like `terraform state pull` and `stategraph states export`.

```bash
curl "$STATEGRAPH_API_BASE/api/v1/states/$STATE_ID/export" \
  -H "Authorization: Bearer $STATEGRAPH_API_KEY"
```

### Delete state

```text
DELETE /api/v1/states/{state_id}
```

Permanently deletes a state and all its related data: resources, instances, providers, outputs, raw states, transaction logs, and check entries and results. You cannot undo this. Requires admin privileges.

| Parameter | Type | Required | Description |
|-----------|------|----------|-------------|
| `state_id` | path | Yes | State ID (UUID) |

Response codes:

| Code | Description |
|------|-------------|
| `200 OK` | State deleted |
| `401 Unauthorized` | Not authenticated |
| `403 Forbidden` | The caller is not an admin of the tenant of the state |
| `404 Not Found` | State does not exist |
| `423 Locked` | The state is frozen (`STATE_FROZEN`) |
| `500 Internal Server Error` | Server error |

Example:

```bash
curl -X DELETE "$STATEGRAPH_API_BASE/api/v1/states/550e8400-e29b-41d4-a716-446655440000" \
  -H "Authorization: Bearer $STATEGRAPH_API_KEY"
```

Error response (403 Forbidden):

```json
{
  "id": "CAPABILITY_UNAUTHORIZED",
  "reasons": [
    { "kind": "admin", "detail": "requires the admin capability for the state's tenant" }
  ],
  "truncated": false
}
```

Error response (404 Not Found):

```json
{
  "id": "STATE_NOT_FOUND",
  "data": "State not found"
}
```

### State freezes

```text
GET    /api/v1/states/freezes/{group_id}
POST   /api/v1/states/freezes/{group_id}
DELETE /api/v1/states/freezes/{group_id}?workspace={workspace}
```

A freeze blocks changes to the states of a group, or to one workspace of it. While a state is frozen, previews and commits that change it fail, and create, import, delete, and the HTTP backend `POST` answer `423 STATE_FROZEN`. For the CLI, see [States](/docs/cli/states#stategraph-states-freeze).

- `GET` returns `{ "freezes": [...] }`. `?include_unfrozen=true` adds the ended ones. It needs only membership of the tenant.
- `POST` takes `{ "workspace", "reason" }`, both optional, and returns `201`. `409` is `STATE_FROZEN_ALREADY`, `STATE_APPLYING`, or `STATE_GROUP_IN_TENANTS`.
- `DELETE` ends the freeze on `workspace` and returns it. Without `workspace`, it ends the freeze that covers every workspace of the group, and leaves the freezes on single workspaces.

`POST` and `DELETE` need the `freeze` or `admin` capability for the tenant (`403` otherwise). `404` is `STATE_NOT_FOUND`, `WORKSPACE_NOT_FOUND`, or `STATE_FREEZE_NOT_FOUND`.

### Terraform HTTP backend

```text
GET  /api/v1/states/backend/{group_id}
POST /api/v1/states/backend/{group_id}
GET  /api/v1/states/backend/{group_id}/{workspace}
POST /api/v1/states/backend/{group_id}/{workspace}
```

Reads or writes the Terraform state document of a state, by group ID and workspace. `GET` returns the document as JSON. `POST` stores the request body as the new state. Without a workspace segment, the path addresses the `default` workspace.

Send the API key as the password of HTTP Basic authentication, with any username. The state must exist: create it first with [Create state](#create-state).

```hcl
terraform {
  backend "http" {
    address  = "https://stategraph.example.com/api/v1/states/backend/<group_id>/<workspace>"
    username = "stategraph"
  }
}
```

Set the password in `TF_HTTP_PASSWORD`.

- `400`: no state has this group ID and workspace, or the body is not a valid state document (`SCHEMA_ERR`).
- `403`: you are not a member of the tenant, or the key does not have the `commit` capability over every address of the state.
- `404` on `GET`: the state exists, but nothing is stored in it yet.
- `423`: the state is frozen (`STATE_FROZEN`).

### Revision endpoints

```text
POST /api/v1/states/{state_id}/revision
POST /api/v1/states/{state_id}/revision/compare
POST /api/v1/states/{state_id}/revision/hash
GET  /api/v1/states/{state_id}/revision/scopes
```

The CLI uses these to record and compare per-node revision hashes for a state in a transaction:

- `revision` takes `{ "tx_id", "scope": { "hash", "module" }, "nodes": [{ "key", "hash" }] }`. `module` is `{ "source", "version", "kind" }`, and is absent for the root module.
- `compare` takes `{ "tx_id", "scope" }` and returns `node_ids`.
- `hash` returns the current `hash` of the state, or `404` when there is none.
- `scopes` returns `root_hash` and the `modules` that the state holds. `root_hash` is absent when the state has no root module revision.

## Instances and modules

### List instances

```text
GET /api/v1/states/{state_id}/instances
```

Returns the resource instances of a state.

| Parameter | Type | Required | Description |
|-----------|------|----------|-------------|
| `state_id` | path | Yes | State ID |
| `page` | query | No | Pagination cursor |
| `limit` | query | No | Max results (default: 20, maximum: 100) |
| `q` | query | No | Filter of space-separated `key:value` terms. Keys: `address`, `resource_address`, `module`, `provider`, `type`, and `attr:<key>:<value>`. Example: `type:aws_instance` |
| `tz` | query | No | Accepted, but the server ignores it |

Response:

```json
{
  "results": [
    {
      "address": "aws_instance.web",
      "type": "aws_instance",
      "provider": "provider[\"registry.terraform.io/hashicorp/aws\"]",
      "module": null,
      "attributes": { ... },
      "dependencies": ["aws_subnet.main", "aws_security_group.web"]
    }
  ]
}
```

### Get blast radius

```text
GET /api/v1/states/{state_id}/instances/{instance_address}/blast-radius
```

Returns the resources that a change to the instance affects. The analysis follows the dependency graph of the Terraform configuration across linked states. A result can belong to a state other than the one in the path.

| Parameter | Type | Required | Description |
|-----------|------|----------|-------------|
| `state_id` | path | Yes | State ID |
| `instance_address` | path | Yes | URL-encoded instance address |
| `max_depth` | query | No | How many dependency edges to follow, 1 to 100 (default: 100) |
| `limit` | query | No | Max nodes, 1 to 1000 (default: 1000) |

Response:

```json
{
  "root_id": "n1",
  "nodes": [
    {
      "id": "n1",
      "address": "aws_instance.web",
      "kind": "resource",
      "module_address": "",
      "resource_type": "aws_instance",
      "state_id": "550e8400-e29b-41d4-a716-446655440000",
      "state_name": "networking",
      "instance_count": 1,
      "instance_addresses": ["aws_instance.web"],
      "is_seed": true
    },
    {
      "id": "n2",
      "address": "aws_eip.web",
      "kind": "resource",
      "module_address": "",
      "resource_type": "aws_eip",
      "state_id": "550e8400-e29b-41d4-a716-446655440000",
      "state_name": "networking",
      "instance_count": 1,
      "instance_addresses": ["aws_eip.web"],
      "is_seed": false
    }
  ],
  "edges": [
    { "from_id": "n2", "to_id": "n1", "kind": "reads", "attr_path": ["id"] }
  ],
  "total_nodes": 2,
  "truncated": false
}
```

Each node is an HCL block, which includes locals, variables, outputs, module calls, and data sources. In an edge, the block at `from_id` depends on the block at `to_id`.

- `kind` of an edge is `reads`, `binds`, `reads_file`, or `reads_tfvar`.
- `truncated` is `true` when `max_depth` or `limit` cut the answer.
- `instance_addresses` holds at most 50 addresses.
- `resource_type` is present only when the block has one.
- Treat `id` as opaque.

An unknown address returns empty `nodes` and an empty `root_id`. An unknown state returns `404`.

### List modules

```text
GET /api/v1/states/{state_id}/modules
```

Returns the modules in a state. Takes `page` and `limit` (default: 20, maximum: 100).

Response:

```json
{
  "results": [
    {
      "name": "module.vpc",
      "instance_count": 25,
      "resource_count": 10
    }
  ]
}
```

## Summaries

### State summary

```text
GET /api/v1/states/{state_id}/summary
```

Returns aggregate statistics for a state.

Response:

```json
{
  "instances": 150,
  "resources": 45,
  "modules": 8,
  "providers": 3,
  "edges": 234
}
```

### Resources summary

```text
GET /api/v1/states/{state_id}/resources/summary
```

Returns instance counts by resource type.

Response:

```json
{
  "aws_instance": { "instances": 20 },
  "aws_security_group": { "instances": 15 },
  "aws_subnet": { "instances": 6 }
}
```

### Tenant summary

```text
GET /api/v1/tenants/{tenant_id}/summary[?state_id={state_id}]
```

Returns inventory aggregates for a tenant, or for one state with `?state_id`: totals, provider and resource-type distributions, graph structure, largest and most-deployed modules, and orphaned-resource counts.

Response (abridged):

```json
{
  "total_states": 15,
  "total_resources": 1234,
  "total_instances": 1890,
  "total_modules": 42,
  "total_providers": 3,
  "total_edges": 2310,
  "provider_distribution": [],
  "resource_type_distribution": [],
  "top_resource_type": "aws_iam_role",
  "largest_module": "module.vpc",
  "most_deployed_module": "module.service",
  "orphaned_count": 7,
  "graph_roots": 12,
  "graph_leaves": 340
}
```

### Resource types

```text
GET /api/v1/tenants/{tenant_id}/resource-types[?state_id={state_id}]
```

Returns, per state and resource type, the number of declared resources and deployed instances, with tenant totals. Not paginated. `state_id` limits the result to one state. See [Resource types](/docs/infrastructure-as-a-database/query/resource-types).

Response:

```json
{
  "resource_types": [
    {
      "state_id": "550e8400-e29b-41d4-a716-446655440000",
      "state_name": "networking",
      "type": "aws_subnet",
      "resource_count": 3,
      "instance_count": 6
    }
  ],
  "total_resources": 45,
  "total_instances": 150
}
```

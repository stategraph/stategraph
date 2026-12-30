---
title: Self-hosting
description: "Run Stategraph Orchestration on your own infrastructure: the deployment paths, the editions, and the setup that they share."
order: 1
---


Run Stategraph Orchestration on your own infrastructure. Orchestration plans and applies your Terraform and OpenTofu changes from pull requests on GitHub and merge requests on GitLab, with policy checks, cost estimates, and drift detection. It is on in every deployment path below.

## Get started

To go from nothing to a first plan on a pull request on one host, follow the [Open Source quickstart](/docs/get-started/quickstart/self-hosted).

1. Deploy Stategraph with [Docker Compose](/docs/admin/self-hosting/docker-compose), [Kubernetes](/docs/admin/self-hosting/kubernetes), [Amazon ECS](/docs/admin/self-hosting/ecs), or [Google Cloud Run](/docs/admin/self-hosting/cloud-run).
2. Open the console, and create the first admin account on the setup screen.
3. [Connect GitHub or GitLab](/docs/admin/self-hosting/orchestration) from the **Get Started** page.
4. Set up your first repository from the same page, and open a pull request.

## Choose a deployment

- [Docker Compose](/docs/admin/self-hosting/docker-compose): one host, with PostgreSQL included. The quickest path and the reference setup.
- [Kubernetes](/docs/admin/self-hosting/kubernetes): the Helm chart, with an ingress and an external PostgreSQL.
- [Amazon ECS](/docs/admin/self-hosting/ecs): Fargate behind an Application Load Balancer, with RDS, from a Terraform module.
- [Google Cloud Run](/docs/admin/self-hosting/cloud-run): a serverless service, with Cloud SQL through the Auth Proxy sidecar.

## Editions

The pages of this section use the Open Source image, `ghcr.io/stategraph/stategraph-server-oss`. It is MPL-2.0 licensed and needs no key.

For the licensed build, use `ghcr.io/stategraph/stategraph-server`, and add the license key: set `STATEGRAPH_LICENSE_KEY`, or enter the key on the setup screen. The key completes the first-time setup, and the server checks it at each start afterwards. See [Editions](/docs/get-started/editions) for the features of each edition.

## What you need

- The Stategraph container: `ghcr.io/stategraph/stategraph-server-oss` or `ghcr.io/stategraph/stategraph-server`.
- A PostgreSQL server, version 15 or later. The Docker Compose setup runs PostgreSQL 17.
- A public URL for Stategraph, for example `https://stategraph.example.com`, that GitHub or GitLab can reach.
- A GitHub organization or account, or a GitLab group, where you can install an App or add webhooks.
- A reverse proxy, an ingress, or a load balancer that terminates TLS in front of the container.

Plans and applies run in your CI, on GitHub Actions or GitLab CI/CD, on hosted or [private runners](/docs/orchestration/security/private-runners). The licensed image also includes the `stategraph` CLI at `/usr/local/bin/stategraph`, to run by hand or from a runner.

## Ports

Publish only port `8080`. It serves the console, the API, the OAuth callbacks, the health endpoints, and the Orchestration webhook and runner paths.

Keep all other ports closed. Port `8090`, for state cost, answers requests without authentication.

## Databases

Stategraph uses one PostgreSQL server with up to two databases:

| Database | Variable | Needed for | Created by |
|----------|----------|------------|------------------|
| `stategraph` | `DB_NAME` | Always | You, before the first start. The Docker Compose file creates it as `POSTGRES_DB`. |
| `cloud_pricing` | `PRICING_DB_NAME` | State cost, Enterprise | The `load-pricing-data` loader, at the first start. |

The `stategraph` database holds the Stategraph tables in the schema `public`, and the Orchestration tables in the schema `orchestration`. `stategraph-server migrate` creates both, also when Orchestration is off. On PostgreSQL 15 and later, the role that Stategraph connects as must own the database, because PostgreSQL closes the `public` schema to other roles.

With state cost on, the database user needs `CREATEDB`, so that the loader creates `cloud_pricing`. The bundled PostgreSQL of Docker Compose and the Helm chart, and the RDS instance of the Amazon ECS module, meet this.

Earlier releases kept Orchestration in a second database, `terrateam`. A server with that setup merges the two databases at its first start on this release: see [Upgrade from two databases](/docs/admin/self-hosting/orchestration#upgrade-from-two-databases).

## Start and migrations

At each start, Stategraph migrates its database, then serves requests.

- `/health/live` answers `200` as soon as the web server is up.
- `/health/ready` answers `200` only after the Stategraph server has migrated its database and serves requests.
- An interrupted start leaves the database consistent, at the last completed migration step.
- Replicas that start at the same time migrate safely.

See [Health checks](/docs/admin/operations/health-checks) and [Upgrades](/docs/admin/operations/upgrades).

## Required settings

Stategraph needs its database connection and its public URL. All other settings have defaults.

| Variable | Value |
|----------|-------|
| `DB_HOST` / `DB_PORT` / `DB_USER` / `DB_PASS` / `DB_NAME` | The `stategraph` database |
| `STATEGRAPH_UI_BASE` | The public URL that users open, for example `https://stategraph.example.com`. The `migrate` command also needs it, because it loads the configuration first. |

## Optional features

Each feature is off by default. To turn one on, set its variables in the container environment.

| Feature | Setting |
|---------|---------|
| [State cost](/docs/admin/self-hosting/cost), Enterprise | `STATEGRAPH_COST_ENABLED=true` |
| [Security scanning](/docs/admin/self-hosting/security-scanning), Enterprise | `STATEGRAPH_SECURITY=1` |
| [Google, GitHub, or OIDC sign-in](/docs/admin/access-control) | `STATEGRAPH_OAUTH_TYPE=google`, `github`, or `oidc` |

Cost estimates in pull requests run Infracost on your runner, in both editions: see [Cost estimation in pull requests](/docs/orchestration/external-tools/infracost) for the Infracost API key.

Keep the default command of the image. It starts the web server, the Stategraph server, and, with `STATEGRAPH_COST_ENABLED=true`, the pricing service.

## Move to the licensed build

Open Source and the licensed build use the same databases. To move a server to the licensed build, change the image to `ghcr.io/stategraph/stategraph-server` and set `STATEGRAPH_LICENSE_KEY`. Your repositories, `.stategraph/config.yml`, GitHub App, and run history stay. [Contact sales](https://stategraph.com/contact) for a license key.

## Next steps

- [Connect GitHub or GitLab](/docs/admin/self-hosting/orchestration): the GitHub App, GitLab groups, and self-managed GitLab.
- [Environment variables](/docs/admin/operations/environment-variables): all settings that Stategraph reads.
- [Upgrades](/docs/admin/operations/upgrades): install a new version safely and verify the image signature.
- [Migrate from Terrateam](/docs/admin/self-hosting/migrate-from-terrateam): replace a self-hosted Terrateam server with the Stategraph server image and keep its database.

---
title: Upgrades
description: Upgrade self-hosted Stategraph safely, with start-time migrations, rolling replacement, release changes, and cosign checks.
order: 10
---


To upgrade [self-hosted Stategraph](/docs/admin/self-hosting), run a newer tag of the Stategraph container. It migrates its databases at start, with no separate migration step.

## Pick a version

The [releases page](https://github.com/stategraph/releases/releases) lists versions and notes. The Open Source and licensed images use the same versions. In production, pin a version tag, not `latest`, where `<version>` is the latest release:

```yaml
services:
  server:
    image: ghcr.io/stategraph/stategraph-server-oss:<version>
```

Then:

- Docker Compose: `docker compose pull` and `docker compose up -d`
- Kubernetes: run `helm upgrade` with the chart `--version` that ships the release, or set `stategraph.image.tag`
- Amazon ECS: set `stategraph_version` and run `terraform apply`
- Google Cloud Run: mirror the new tag into Artifact Registry, update `image:` in the service definition, and redeploy

Releases follow [semantic versioning](https://semver.org/). For the CLI and images, see [Releases](/docs/reference/releases).

## Boot-time migrations

At each start, Stategraph migrates its database, then serves requests.

- Stategraph checks that the applied migrations are a prefix of its own list. If they differ, it exits non-zero and applies nothing on top.
- Each migration commits by itself, so an interrupted run leaves a consistent prefix, never a partial migration.
- Replicas that migrate at the same time are safe: primary keys guard the bookkeeping rows. The loser of the race fails with a visible duplicate-key error, retries at restart, and never applies a migration twice.
- `/health/ready` answers `502` until Stategraph has migrated and serves, so a load balancer or readiness probe keeps traffic on the old containers. `/health/live` answers `200` as soon as Stategraph listens on port 8080. See [Health checks](/docs/admin/operations/health-checks).
- The Orchestration migrations are part of the same list. A failed one stops the start, also with Orchestration off.
- A failed Stategraph server restarts every few seconds. In Docker Compose, the container waits for a healthy PostgreSQL through `depends_on`.

## Go back to the earlier release

Make a backup of the database before you upgrade to 4.0.0 or a later release from 3.2. The first start of 4.0 converts the database (see [Upgrade from two databases](/docs/admin/self-hosting/orchestration#upgrade-from-two-databases)). If it fails, you can start 3.2.55, the last 3.2 release, again:

- With a second database for Orchestration (`TERRAT_DB_NAME`, `terrateam` by default), a first start that fails before the copy commits leaves the Stategraph database as it was. Start 3.2.55 again. If the Stategraph database holds the table `public.orchestration_merge`, the copy committed: start 4.0.0 or a later release again, which continues the merge, or restore both backups.
- Without one, 3.2.55 refuses the migrations of the failed start, with `diverged after ... database has create-schema-orchestration`. If `public.migrations` does not hold `pin-orchestration-trigger-search-path`, the first start of 4.0 stopped before it converted the database. Remove what it added, in the Stategraph database, then start 3.2.55:

  ```sql
  begin;
  drop schema if exists orchestration cascade;
  delete from public.migrations
    where name = 'create-schema-orchestration' or name like 'terrateam/%';
  commit;
  ```

  Never run it on a database that held Terrateam tables: the first start moved them to the schema `orchestration`, and the statement drops them.

  If `public.migrations` holds `pin-orchestration-trigger-search-path`, the conversion completed: restore the backup instead.

## Rolling replacement

At stop, Stategraph refuses new requests, finishes those in progress, then shuts down, within a 60 second grace period. Give the container that period: `stop_grace_period: 60s` in Compose, `stopTimeout` of 60 on ECS, or `terminationGracePeriodSeconds: 60` on the pod. Stopping it sooner cuts requests short.

The first start of 4.0.0 on a deployment that kept Orchestration in a second database is the exception. Stop every server before that upgrade. See [Upgrade from two databases](/docs/admin/self-hosting/orchestration#upgrade-from-two-databases).

For zero downtime, run several replicas and let readiness control traffic. With Google, GitHub, or OIDC sign-in, give each the same `STATEGRAPH_OAUTH_COOKIE_SECRET`, so that a sign-in in progress can finish on any replica. The Helm chart and the ECS module do this.

## Behavior changes to check

Read the release notes of the versions that you skip. These changes affect running self-hosted deployments:

- Releases after 4.0.19: Stategraph answers `429` to a client address that sends too many requests. When many users or runners share one address, raise the [rate limits](/docs/admin/operations/environment-variables#rate-limits).
- 4.0.10: To save a state through the Terraform state backend, a token needs the `apply` capability over the whole state. If not, the save gets `403`.
- 4.0.0: Stategraph keeps the Orchestration tables in the schema `orchestration` of its own database. A deployment with a second Orchestration database merges it at the first start. Before that upgrade, make a backup of both databases and stop every server. To go back, restore both backups: an earlier release does not start on the merged database. See [Upgrade from two databases](/docs/admin/self-hosting/orchestration#upgrade-from-two-databases).
- 4.0.0: Orchestration runs unless `STATEGRAPH_ORCHESTRATION_ENABLED` is `false`, and a failure to start it stops the server. A deployment that runs without Orchestration must set the variable to `false`. Helm chart 0.5.1 sets it.
- 3.2.48: An access token never does more than its user can do now. When you reduce the capabilities of a user, the existing tokens of that user lose them too. From 3.2.50, open browser sessions also take a change of capabilities at their next request, without a new sign-in.
- Releases after 2.5.8: The licensed build checks the license at each start. On a database that has users and no valid license, from `STATEGRAPH_LICENSE_KEY` or entered in the console, it exits with `LICENSE_REQUIRED`, restarts every few seconds, and `/health/ready` answers `502`. A deployment that completed setup with `STATEGRAPH_LICENSE_KEY` must keep the variable set.
- 2.5.7: The container sets `TERRAT_SESSION_COOKIE_NAME=terrat_session`, so the Orchestration session cookie no longer collides with the console `session` cookie. A deployment that replaces the whole container environment must keep it, or a VCS OAuth callback signs console users out.
- 2.5.6: Orchestration does not start when `GITHUB_APP_ID` is set without `GITHUB_WEBHOOK_SECRET`, and no longer accepts unsigned webhook events. A running deployment with GitHub credentials and no secret stops starting Orchestration until you set one. Only the container log shows the failure.
- 2.5.2: The self-hosted setup wizard image moved to `ghcr.io/stategraph/orchestration-setup`.
- 2.5.2: The users API renamed `/api/v1/users/toggle-admin` to `/api/v1/users/set-instance-admin` and the `is_admin` fields to `is_instance_admin`, and added `is_tenant_admin`. Update API clients that create or delete users.

## Verify an image

The licensed images have a [Sigstore](https://www.sigstore.dev/) keyless signature and a SLSA build provenance attestation. Each per-arch image also has an SPDX SBOM attestation. The signing certificate records the repository, release workflow, and source commit. Check it with [cosign](https://docs.sigstore.dev/cosign/installation/) before you run a new tag:

```bash
cosign verify \
  --certificate-identity-regexp '^https://github\.com/stategraph/mono/\.github/workflows/release\.yml@' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/stategraph/stategraph-server:<version>
```

Read the provenance with the same identity:

```bash
cosign verify-attestation --type slsaprovenance1 \
  --certificate-identity-regexp '^https://github\.com/stategraph/mono/\.github/workflows/release\.yml@' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/stategraph/stategraph-server:<version> \
  | jq -r .payload | base64 -d | jq .predicate
```

The predicate names the builder, the source commit, and the workflow run that built the image.

Read the SBOM, an SPDX list of the packages in the image, from the per-arch tag for your hosts:

```bash
cosign verify-attestation --type spdxjson \
  --certificate-identity-regexp '^https://github\.com/stategraph/mono/\.github/workflows/release\.yml@' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/stategraph/stategraph-server:<version>-amd64 \
  | jq -r .payload | base64 -d | jq .predicate
```

- `latest` resolves to the same digest as its version, so both tags check the same signature.
- The per-arch tags `<version>-amd64` and `<version>-arm64` have their own signature and provenance, and both commands accept them with the same identity flags.
- The CLI image, `ghcr.io/stategraph/stategraph`, verifies the same way.
- Only the per-arch tags carry an SBOM. `<version>` and `latest` do not.
- Tags before 2.5.2 have no signature, and `cosign verify` fails for them.
- Tags released before SBOM attestations started have no SBOM, and `cosign verify-attestation --type spdxjson` fails for them.

## Next steps

- [Releases](/docs/reference/releases): downloads, the CLI, and release notes
- [Health checks](/docs/admin/operations/health-checks)
- [Environment variables](/docs/admin/operations/environment-variables)
- [Migrate from Terrateam](/docs/admin/self-hosting/migrate-from-terrateam): the container swap from a self-hosted Terrateam server

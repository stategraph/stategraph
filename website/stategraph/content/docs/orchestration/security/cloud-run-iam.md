---
title: Cloud Run IAM
description: "Run Stategraph Orchestration jobs against a self-hosted Stategraph server on Cloud Run that requires IAM authentication."
order: 9
---


A self-hosted Stategraph server on Cloud Run can require IAM authentication. Cloud Run then rejects every request that does not carry a Google-signed ID token. Set `TERRATEAM_CLOUD_RUN_ID_TOKEN`, and the runner sends an ID token on each request that it makes to the server.

The runner sends the ID token in the `X-Serverless-Authorization` header. Cloud Run checks the token and passes the `Authorization` header, which carries the work token, to the server. The server authenticates the run with the work token.

This page covers runs of the `terrateamio/action` GitHub Action.

## Choose a token source

`TERRATEAM_CLOUD_RUN_ID_TOKEN` selects where the runner gets the ID token:

| Value | Runner | Identity |
|-------|--------|----------|
| `metadata` | A self-hosted runner on Compute Engine or GKE | The service account of the machine or of the GKE workload |
| `github-oidc` | Any runner, GitHub-hosted runners too | A service account through Workload Identity Federation |

In both cases, the service account needs `roles/run.invoker` on the Cloud Run service:

```bash
gcloud run services add-iam-policy-binding stategraph \
  --region us-central1 \
  --member serviceAccount:stategraph-runner@my-project.iam.gserviceaccount.com \
  --role roles/run.invoker
```

### Metadata server

The runner reads the ID token from the metadata server of its machine. On GKE, the metadata server gives the token of the Kubernetes service account that Workload Identity maps to a Google service account.

Set one variable:

| Variable | Value |
|----------|-------|
| `TERRATEAM_CLOUD_RUN_ID_TOKEN` | `metadata` |

### GitHub OIDC

The runner exchanges the GitHub OIDC token of the job for a federated token, and then asks the IAM Credentials API for an ID token of the service account. This needs a Workload Identity Federation pool and provider for GitHub, and `id-token: write` in the permissions of the job.

To create the pool and provider, see [OIDC for Google Cloud](/docs/orchestration/cloud-providers/gcp/oidc).

Let the provider principal create ID tokens for the service account:

```bash
gcloud iam service-accounts add-iam-policy-binding \
  stategraph-runner@my-project.iam.gserviceaccount.com \
  --role roles/iam.serviceAccountOpenIdTokenCreator \
  --member "principalSet://iam.googleapis.com/projects/123456789/locations/global/workloadIdentityPools/github/attribute.repository/my-org/infrastructure"
```

Set three variables:

| Variable | Value |
|----------|-------|
| `TERRATEAM_CLOUD_RUN_ID_TOKEN` | `github-oidc` |
| `TERRATEAM_CLOUD_RUN_WORKLOAD_IDENTITY_PROVIDER` | `projects/123456789/locations/global/workloadIdentityPools/github/providers/github` |
| `TERRATEAM_CLOUD_RUN_SERVICE_ACCOUNT` | `stategraph-runner@my-project.iam.gserviceaccount.com` |

New IAM permissions can take a few minutes to apply. If the first run fails with a `403` from `generateIdToken`, wait and run it again.

## Set the variables

Create the variables under **Settings**, **Secrets and variables**, **Actions**, **Variables**, on the repository, the organization, or a GitHub Environment. The default workflow passes them to the runner. You can also set them in the `env` block of the Stategraph step in `.github/workflows/stategraph.yml`.

The runner reads these variables when it starts, before any workflow step. An `env` hook in `.stategraph/config.yml` runs too late.

## Audience

The ID token is issued for an audience. By default, the audience is the scheme and host of the API base URL of the run, for example `https://stategraph-abc123-uc.a.run.app`. That is the Cloud Run service URL when the runner reaches the server through it. When the runner reaches the server through a custom domain or a load balancer, set `TERRATEAM_CLOUD_RUN_AUDIENCE` to the Cloud Run service URL, or to a custom audience of the service.

Google ID tokens expire after one hour. The runner fetches a new token five minutes before the current one expires, so a long apply keeps its access.

## Limits

- **Webhooks and the console.** Cloud Run IAM checks every request. GitHub webhooks and browser sessions carry no ID token, so they need their own path to the server, for example a relay that adds a token.
- **Tool downloads.** The runner downloads OpenTofu and Terragrunt releases from GitHub, not through the server.
- **Infracost.** The self-hosted pricing endpoint is on the server, and Infracost does not send the ID token. Set `INFRACOST_API_KEY` to use Infracost Cloud.
- **Stategraph CLI.** The `stategraph` CLI does not send the ID token. The [`stategraph` engine](/docs/orchestration/workflows/advanced/engine-setup) runs the CLI, so its `STATEGRAPH_API_BASE` must be a URL that accepts requests without an ID token.

## Next steps

- [Private runners](/docs/orchestration/security/private-runners): run jobs on Compute Engine or GKE.
- [Cloud credentials](/docs/orchestration/security/cloud-credentials): OIDC for the cloud providers that your plans use.

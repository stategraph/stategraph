---
title: Kubernetes
description: Deploy Stategraph Orchestration on Kubernetes with the Helm chart, connect GitHub or GitLab, and set up the ingress, an external PostgreSQL, the health probes, and replicas.
order: 3
---


The [Stategraph Helm chart](https://github.com/stategraph/helm-charts) deploys [Stategraph Orchestration](/docs/admin/self-hosting) on Kubernetes, with an ingress, health probes, and a bundled or external PostgreSQL.

The chart installs the Open Source image, `ghcr.io/stategraph/stategraph-server-oss`. For the [licensed build](/docs/get-started/editions), set `stategraph.edition=enterprise`: the value `enterprise` selects the licensed build, and the chart then installs `ghcr.io/stategraph/stategraph-server`. The licensed build needs a license key, in `stategraph.license.key` or `stategraph.license.existingSecret`, or entered on the setup screen. Each chart version pins a server release, and `stategraph.image.tag` overrides it.

## Before you begin

- Kubernetes 1.19 or later, Helm 3, and `kubectl` configured for your cluster.
- An ingress controller, for external access.

## Quick start

Install the chart in its own namespace:

```bash
helm repo add stategraph https://stategraph.github.io/helm-charts
helm repo update
helm install stategraph stategraph/stategraph \
  --namespace stategraph \
  --create-namespace
```

For a local trial, forward the service, and create the first admin account on the setup screen at <http://localhost:8080>.

```bash
kubectl port-forward -n stategraph svc/stategraph 8080:80
```

Stategraph Orchestration is on. To connect GitHub or GitLab, Stategraph needs a public HTTPS URL: see [Production installation](#production-installation).

!!! note "Cookie security follows the URL"
    An `https://` URL in `STATEGRAPH_UI_BASE` sets the `Secure` cookie flag, and an `http://` URL does not. So `stategraph.ui.base=http://myserver:8080` allows sign-in over plain HTTP, for a port-forward or an internal network.

## Production installation

Install with HTTPS, an ingress, and a cert-manager issuer:

```bash
helm install stategraph stategraph/stategraph \
  --namespace stategraph \
  --create-namespace \
  --set stategraph.ui.base="https://stategraph.example.com" \
  --set stategraph.ui.oauthRedirectBase="https://stategraph.example.com" \
  --set ingress.enabled=true \
  --set ingress.hosts[0].host="stategraph.example.com" \
  --set ingress.hosts[0].paths[0].path="/" \
  --set ingress.hosts[0].paths[0].pathType="Prefix" \
  --set ingress.tls[0].secretName="stategraph-tls" \
  --set ingress.tls[0].hosts[0]="stategraph.example.com" \
  --set ingress.annotations."cert-manager\.io/cluster-issuer"="letsencrypt-prod"
```

Open `https://stategraph.example.com`, create the first admin account on the setup screen, then [connect GitHub or GitLab](#connect-github-or-gitlab).

## Configuration

`helm show values stategraph/stategraph` lists all chart values. The common ones:

| Value | Description | Default |
|-------|-------------|---------|
| `stategraph.edition` | `oss` or `enterprise`: the server image | `oss` |
| `stategraph.image.repository` | Server image. Empty: the image of the edition | empty |
| `stategraph.image.tag` | Image version, from the [releases page](https://github.com/stategraph/releases/releases) | the chart's `appVersion` |
| `stategraph.replicaCount` | Number of server pods | `1` |
| `stategraph.ui.base` | Public URL (`STATEGRAPH_UI_BASE`) | `http://localhost:8080` |
| `stategraph.ui.oauthRedirectBase` | OAuth callback base (`STATEGRAPH_OAUTH_REDIRECT_BASE`) | `stategraph.ui.base` |
| `stategraph.orchestration.enabled` | Stategraph Orchestration | `true` |
| `postgresql.enabled` | Run the bundled PostgreSQL | `true` |
| `postgresql.auth.existingSecret` | Secret with the database password | `""` |
| `postgresql.persistence.size` | Database volume | `10Gi` |
| `ingress.enabled` | Create an ingress | `false` |

Server settings are [environment variables](/docs/admin/operations/environment-variables). Many have a value of their own in the chart, which `helm show values` lists. Set the others in `stategraph.extraEnv`:

```yaml
# values.yaml
stategraph:
  oauth:
    emailDomain: "example.com"
  extraEnv:
    - name: STATEGRAPH_ACCESS_LOG
      value: "/dev/stdout"
```

Then roll out the change:

```bash
helm upgrade stategraph stategraph/stategraph -n stategraph --reset-then-reuse-values -f values.yaml
```

`--reset-then-reuse-values` needs Helm 3.14 or later. Without it, Helm drops the values that you set with `--set` at install.

## Using external PostgreSQL

To use your own PostgreSQL server:

```bash
helm install stategraph stategraph/stategraph \
  --namespace stategraph \
  --create-namespace \
  --set postgresql.enabled=false \
  --set postgresql.host="postgres.internal.example.com" \
  --set postgresql.port=5432 \
  --set postgresql.auth.username="stategraph" \
  --set postgresql.auth.existingSecret="external-db-secret"
```

Create the secret with the database password:

```bash
kubectl create secret generic external-db-secret \
  --from-literal=db-password='your-password' \
  -n stategraph
```

Create the `stategraph` database before the first start. For the rights of the database user, see [Databases](/docs/admin/self-hosting#databases).

## Authentication

Local email and password sign-in is on by default. For Google, GitHub, or OIDC, set the OAuth values at install. `stategraph.oauth.type` is `google`, `github`, or `oidc`. GitHub also needs `stategraph.oauth.github.org`, and OIDC needs `stategraph.oauth.oidc.issuerUrl`:

```bash
helm install stategraph stategraph/stategraph \
  --namespace stategraph \
  --create-namespace \
  --set stategraph.ui.base="https://stategraph.example.com" \
  --set stategraph.ui.oauthRedirectBase="https://stategraph.example.com" \
  --set stategraph.oauth.enabled=true \
  --set stategraph.oauth.type="google" \
  --set stategraph.oauth.clientId="your-client-id" \
  --set stategraph.oauth.clientSecret="your-client-secret"
```

In your provider, register `https://stategraph.example.com/oauth2/google/callback`, `/oauth2/github/callback`, or `/oauth2/oidc/callback` as the redirect URI. To limit sign-in to your domain, set `stategraph.oauth.emailDomain`. With its default, `*`, every identity that Google or your OIDC provider authenticates can sign in. GitHub sign-in is always limited to the members of `stategraph.oauth.github.org`. The chart generates the cookie secret that signs the sign-in, and gives each pod the same value. With `stategraph.oauth.existingSecret`, name its key in `stategraph.oauth.existingSecretKeys.cookieSecret`. See [Access control](/docs/admin/access-control).

## Health checks

The chart sets `livenessProbe` to `/health/live`, which answers `200` when the web server is up, and `readinessProbe` to `/health/ready`, which answers `200` when the server has migrated and serves requests. To change them:

```yaml
# values.yaml
stategraph:
  startupProbe:
    httpGet:
      path: /health/ready
      port: http
    periodSeconds: 5
    failureThreshold: 120
  livenessProbe:
    httpGet:
      path: /health/live
      port: http
    periodSeconds: 10
    failureThreshold: 3
  readinessProbe:
    httpGet:
      path: /health/ready
      port: http
    periodSeconds: 5
    timeoutSeconds: 5
    failureThreshold: 12
```

Migrations run before the server starts. By default, the startup probe gives them 5 minutes, and then Kubernetes restarts the pod. For a large database, raise `stategraph.startupProbe.failureThreshold`. See [Health checks](/docs/admin/operations/health-checks).

## Enable cost estimation

Enterprise only. Turn it on in the values:

```yaml
# values.yaml
stategraph:
  cost:
    enabled: true
```

The chart connects cost estimation to the same PostgreSQL server as Stategraph. At the first start, Stategraph loads the price book into the `cloud_pricing` database in the background. Give that database durable storage: the bundled PostgreSQL volume, or your managed server. For a server that requires TLS, set `stategraph.cost.sslMode` to `require`. See [Enable cost estimation](/docs/admin/self-hosting/cost).

## Connect GitHub or GitLab

Stategraph Orchestration is on by default: `stategraph.orchestration.enabled` is `true`, and `false` turns it off. Its tables are in the schema `orchestration` of the `stategraph` database. Open **Get Started > Set up your first repository** in the console as the instance admin, and connect GitHub or GitLab. For GitHub, the console creates the GitHub App and stores it, with no change to the values. See [Connect GitHub or GitLab](/docs/admin/self-hosting/orchestration).

To bring a GitHub App that you manage yourself, put its credentials in a secret:

```bash
kubectl create secret generic stategraph-github -n stategraph \
  --from-literal=github-app-id="$GITHUB_APP_ID" \
  --from-literal=github-app-client-id="$GITHUB_APP_CLIENT_ID" \
  --from-literal=github-app-client-secret="$GITHUB_APP_CLIENT_SECRET" \
  --from-literal=github-app-pem="$GITHUB_APP_PEM" \
  --from-literal=github-webhook-secret="$GITHUB_WEBHOOK_SECRET"
```

```bash
helm upgrade stategraph stategraph/stategraph -n stategraph --reset-then-reuse-values \
  --set stategraph.orchestration.github.existingSecret=stategraph-github \
  --set stategraph.orchestration.github.appUrl="$GITHUB_APP_URL"
```

`--reset-then-reuse-values` needs Helm 3.14 or later.

Then set the webhook URL of the App to `https://stategraph.example.com/api/github/v1/events`.

For GitLab, the secret carries `gitlab-app-id`, `gitlab-app-secret`, and `gitlab-access-token`, and `stategraph.orchestration.gitlab.existingSecret` names it. For self-managed GitLab, also set `stategraph.orchestration.gitlab.apiBaseUrl` and `stategraph.orchestration.gitlab.webBaseUrl` to the root URL of the instance. Then connect each group from the **Get Started** page. The connect wizard shows the project webhook URL, `https://stategraph.example.com/api/v1/gitlab/events`, and the secret.

## Enable security scanning

Enterprise only. Set `stategraph.security.enabled=true`. See [Enable security scanning](/docs/admin/self-hosting/security-scanning).

## Upgrading

```bash
helm repo update
helm upgrade stategraph stategraph/stategraph -n stategraph --reset-then-reuse-values
```

`--reset-then-reuse-values` needs Helm 3.14 or later. It keeps the values that you set, and takes the defaults of the new chart. Each chart version pins a server release; to run another one, set `stategraph.image.tag`. From chart 0.2.x, a deployment of the licensed build adds `--set stategraph.edition=enterprise`. Chart 0.4.0 turns on Orchestration: on an external PostgreSQL, check the [rights of the database user](#using-external-postgresql) first, or add `--set stategraph.orchestration.enabled=false`. With an earlier Helm, upgrade from 0.3.x with `--reuse-values --set stategraph.orchestration.enabled=true`. From a chart before 0.4.3, the licensed build also needs `--set stategraph.mcp.enabled=true --set stategraph.mcp.docs.enabled=true`. See [Upgrades](/docs/admin/operations/upgrades).

### Upgrade from two databases

An install that ran Orchestration on an earlier release has a second database, `terrateam`. At its first start on 4.0.0 or any later release, the server copies the Orchestration tables into the Stategraph database, and keeps running on it. See [Upgrade from two databases](/docs/admin/self-hosting/orchestration#upgrade-from-two-databases).

1. A rolling update starts the new pods before the old ones stop. Stop every pod first:

```bash
kubectl scale deployment stategraph -n stategraph --replicas=0
```

2. Upgrade:

```bash
helm upgrade stategraph stategraph/stategraph -n stategraph --reset-then-reuse-values
```

`--reset-then-reuse-values` needs Helm 3.14 or later. From chart 0.2.x, a deployment of the licensed build adds `--set stategraph.edition=enterprise`.

The upgrade starts `stategraph.replicaCount` pods again.

## Uninstalling

```bash
helm uninstall stategraph -n stategraph
kubectl delete namespace stategraph
```

## Troubleshooting

```bash
kubectl get pods -n stategraph
kubectl logs -n stategraph -l app.kubernetes.io/component=server --tail=-1
kubectl get events -n stategraph --sort-by='.lastTimestamp'
```

A pod that never becomes ready is usually still migrating, or it failed at start and its log shows why:

- A sign-in provider with a bad configuration.

When Orchestration fails to start, the server restarts every few seconds, and the pod stays `Running` but not ready. Set `stategraph.orchestration.enabled=false` to run without it until it is fixed: the chart then passes no GitHub or GitLab credentials. The log shows the reason:

- `Orchestration failed to start`: `GITHUB_WEBHOOK_SECRET` is missing or empty.
- A line that starts with `Migration failed`, then a line with `Bad_pem` or `Key_error`: the private key of the GitHub App is not valid, or `stategraph.extraEnv` sets `GITLAB_APP_ID` without `GITLAB_APP_SECRET` or `GITLAB_ACCESS_TOKEN`. Credentials in `stategraph.extraEnv` also reach the server with Orchestration off, so remove them there.

A pod in `CreateContainerConfigError` names a secret that does not have one of the keys.

## Next steps

- [Import your Terraform state](/docs/infrastructure-as-a-database/import-state)
- [Connect GitHub or GitLab](/docs/admin/self-hosting/orchestration)
- [Observability](/docs/admin/operations/observability)

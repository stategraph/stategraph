<p align="center">
  <a href="https://stategraph.com">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/stategraph/brand-artifacts/c6f63a114680a786452b2f28af87637c66c3ec10/logos/wordmark/stategraph_logo_wordmark_white.svg">
      <img alt="Stategraph" src="https://raw.githubusercontent.com/stategraph/brand-artifacts/c6f63a114680a786452b2f28af87637c66c3ec10/logos/wordmark/stategraph_logo_wordmark_black.svg" width="360">
    </picture>
  </a>
</p>

<p align="center">
  <b>Self-hosted pull request automation for Terraform and OpenTofu</b><br>
  The most secure way to manage your infrastructure.
</p>

<p align="center">
  <a href="https://stategraph.com/docs/get-started/quickstart/self-hosted">Quickstart</a> ·
  <a href="#deploy-to-production">Deploy</a> ·
  <a href="#enterprise">Enterprise</a> ·
  <a href="https://stategraph.com/docs/admin/self-hosting">Docs</a> ·
  <a href="https://stategraph.com/slack">Slack</a>
</p>

<p align="center">
  <a href="https://github.com/stategraph/stategraph/releases"><img alt="Release" src="https://img.shields.io/github/v/release/stategraph/stategraph?color=%239F50DA"></a>
  <a href="LICENSE"><img alt="License: MPL-2.0" src="https://img.shields.io/badge/license-MPL--2.0-blue"></a>
  <a href="https://ocaml.org"><img alt="Written in OCaml" src="https://img.shields.io/badge/written%20in-OCaml-EC6813?logo=ocaml&logoColor=fff"></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/pr-comment-dark.svg">
    <img src="assets/pr-comment-light.svg" alt="A Stategraph comment on a GitHub pull request: a table of the planned directories with their creates, updates, and deletes, the plan output, the cost change, and the stategraph apply command" width="800">
  </picture>
</p>

Stategraph is open source. It plans every Terraform change on the pull request and applies it from a comment or on merge. You run all of it.

Whatever runs `terraform apply` holds the keys to production. Self-host it, and the keys stay with you. The server, the credentials, and the state sit behind your own network, access controls, and audit logs.

| | Where it lives |
|---|---|
| **Server** | A container and a PostgreSQL database that you run |
| **Plans and applies** | Your GitHub Actions or GitLab CI runners |
| **Cloud credentials** | Your runners. The server never receives them. |
| **Terraform state** | The backend you already use, such as S3, GCS, or Azure Storage |

## Quickstart

```bash
git clone --depth 1 https://github.com/stategraph/stategraph.git
cd stategraph/docker/stategraph
docker compose up -d
```

Open <http://localhost:8080> and follow the [self-hosted guide](https://stategraph.com/docs/get-started/quickstart/self-hosted) to connect GitHub or GitLab.

## Deploy to production

| Deploy on | With |
|---|---|
| [Kubernetes](https://stategraph.com/docs/admin/self-hosting/kubernetes) | [Helm chart](https://github.com/stategraph/helm-charts) |
| [Amazon ECS](https://stategraph.com/docs/admin/self-hosting/ecs) | [Terraform module](https://github.com/stategraph/terraform-aws-stategraph-ecs) for Fargate and RDS |
| [Google Cloud Run](https://stategraph.com/docs/admin/self-hosting/cloud-run) | Cloud SQL |

Stategraph works with GitHub, GitHub Enterprise Server, GitLab, and self-managed GitLab. Moving from another tool is covered in the [migration guides](https://stategraph.com/docs/orchestration/migration).

## Features

- Parallel plans across every directory and workspace a pull request touches
- Directory locks that prevent conflicting applies across pull requests
- Policy checks with OPA and Conftest
- Security scans with Checkov
- Cost estimates in the pull request
- Applies in dependency order across directories
- Scheduled drift detection
- Support for monorepos and multi-repo setups
- Terraform, OpenTofu, Terragrunt, CDKTF, and Pulumi on GitHub and GitLab

## Configuration

Without a config file, Stategraph plans every directory whose Terraform files change in a pull request. To choose the engine, apply on merge, or schedule drift detection, add a `.stategraph/config.yml` file at the root of the repository:

```yaml
engine:
  name: tofu            # terraform, tofu, stategraph, terragrunt, cdktf, pulumi, or custom
when_modified:
  autoapply: true       # apply on merge
drift:
  enabled: true
  schedules:
    nightly:
      tag_query: ""     # all directories
      schedule: daily
```

See the [configuration reference](https://stategraph.com/docs/orchestration/configuration) for all options.

## Enterprise

Enterprise runs in your infrastructure too, and adds Infrastructure as a Database: your Terraform state as a graph, in a PostgreSQL database that you run.

- Pull requests on the same state apply together
- Plans read only the resources a change touches
- SQL across every state
- RBAC, CODEOWNERS enforcement, approval gates, and centralized configuration
- Dedicated support

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/subgraph-execution-dark.svg">
    <img src="assets/subgraph-execution-light.svg" alt="Animation: behind a global lock, changes run one after another; on the graph, changes to independent resources run in parallel" width="800">
  </picture>
</div>

To move an Open Source server to Enterprise, change the image and add a license key. Your repositories, configuration, and run history stay.

```bash
# docker/stategraph/.env
STATEGRAPH_IMAGE=ghcr.io/stategraph/stategraph-server:latest
STATEGRAPH_LICENSE_KEY=<key>
```

[Contact sales](https://stategraph.com/contact-sales) for a license key, or to plan an air-gapped deployment. Pro has unlimited users and the governance features, without Infrastructure as a Database. See [Editions](https://stategraph.com/docs/get-started/editions).

## Stategraph Cloud

To have us run the server, sign up for [Stategraph Cloud](https://app.stategraph.cloud).

## Community

- Questions: [Slack](https://stategraph.com/slack)
- Bugs and feature requests: [GitHub Issues](https://github.com/stategraph/stategraph/issues)
- Contributing: [CONTRIBUTING.md](CONTRIBUTING.md)

## License

[MPL-2.0](LICENSE)

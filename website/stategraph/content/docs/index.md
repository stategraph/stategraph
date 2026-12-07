---
title: Documentation
description: Stategraph is infrastructure as code with a database underneath. Orchestration runs plans and applies in pull requests, and Infrastructure as a Database replaces the state file.
order: 0
---


Stategraph runs Terraform and OpenTofu plans and applies from your pull requests, and keeps your state in a database that you can query with SQL. It works with the code that you have.

## Start here

<div class="docs-products">
  <a href="/docs/get-started/quickstart/cloud" class="docs-product-card">
    <h3>Stategraph Cloud</h3>
    <p>Sign up, connect GitHub or GitLab, and get your first plan on a pull request.</p>
  </a>
  <a href="/docs/get-started/quickstart/self-hosted" class="docs-product-card">
    <h3>Self-hosted</h3>
    <p>Run Stategraph Open Source with Docker Compose, connect GitHub or GitLab, and get your first plan on a pull request.</p>
  </a>
  <a href="/docs/get-started/agents" class="docs-product-card">
    <h3>With an AI agent</h3>
    <p>Give Claude Code, Codex, or another coding agent the docs, and let it run the setup with you.</p>
  </a>
</div>

## Common tasks

- [Configure your repository](/docs/orchestration/configuration): which directories plan, workflows, and guardrails.
- [Give runs cloud credentials](/docs/orchestration/security/cloud-credentials): OIDC or secrets for AWS, GCP, and Azure.
- [Apply after merge](/docs/orchestration/workflows/apply-after-merge): apply on merge, not on a comment.
- [Migrate](/docs/orchestration/migration/terraform-cloud): from Terraform Cloud, Atlantis, Spacelift, env0, or Digger.
- [Import your state](/docs/infrastructure-as-a-database/import-state): scoped plans, resource locks, and SQL over every state.
- [Deploy for production](/docs/admin/self-hosting): Kubernetes, Amazon ECS, or Google Cloud Run.

To see what Stategraph changes and how a change runs, read [How it works](/docs/get-started/how-it-works). For help, see [Support](/docs/support).

---
title: How it works
description: "Why Stategraph, how a change runs through Orchestration and Infrastructure as a Database, and where each part of Stategraph runs."
order: 2
---


Stategraph runs a change to your cloud in one of two ways: Orchestration runs it from a pull request, and the `stategraph` CLI runs it with Infrastructure as a Database.

## Why Stategraph

<figure class="docs-figure">
<div class="yt-lite" data-id="bjN6e8Znag0">
<button type="button" aria-label="Play the video: What is Stategraph?" onclick="var b=this.closest('.yt-lite'),f=document.createElement('iframe');f.src='https://www.youtube-nocookie.com/embed/'+b.dataset.id+'?autoplay=1&amp;rel=0&amp;iv_load_policy=3&amp;cc_load_policy=0&amp;playsinline=1&amp;color=white';f.title=this.getAttribute('aria-label');f.allow='accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture';f.allowFullscreen=true;b.replaceChildren(f);"><span class="yt-poster"><span class="yt-poster-kicker">Video &middot; 2 min</span><span class="yt-poster-title">What is Stategraph?</span></span><span class="yt-play" aria-hidden="true"></span></button>
</div>
<figcaption>What is Stategraph, in 2 minutes. <a href="https://youtu.be/bjN6e8Znag0">Watch on YouTube</a>.</figcaption>
</figure>

A Terraform state file is one JSON file per workspace, and each run locks all of it. Teams split the state so that they can work at the same time, and then connect the states by hand or with Terragrunt. Stategraph removes these limits.

<figure class="docs-figure docs-why">
<div class="docs-why-pair">
<div class="docs-why-panel bad">
<p class="docs-why-label">State file</p>
<div class="docs-why-lane"><span class="docs-why-name">vpc + subnet</span><span class="docs-why-track"><span class="docs-why-bar first">plan and apply</span></span></div>
<div class="docs-why-lane"><span class="docs-why-name">bucket + policy</span><span class="docs-why-track"><span class="docs-why-wait first">waiting</span><span class="docs-why-bar second">plan and apply</span></span></div>
<p class="docs-why-foot">One run at a time.</p>
</div>
<div class="docs-why-panel good">
<p class="docs-why-label">Stategraph</p>
<div class="docs-why-lane"><span class="docs-why-name">vpc + subnet</span><span class="docs-why-track"><span class="docs-why-bar first">plan and apply</span></span></div>
<div class="docs-why-lane"><span class="docs-why-name">bucket + policy</span><span class="docs-why-track"><span class="docs-why-bar first">plan and apply</span></span></div>
<p class="docs-why-foot">Both at the same time.</p>
</div>
</div>
<figcaption>Two changes to one state.<br> With a state file, the second change waits for the lock.<br> With Stategraph, changes that do not overlap run at the same time.</figcaption>
</figure>

<figure class="docs-figure docs-why">
<div class="docs-why-pair">
<div class="docs-why-panel bad">
<p class="docs-why-label">State file</p>
<svg class="docs-why-graph" viewBox="0 0 250 118" role="img" aria-label="All five resources of the state are locked."><line x1="64" y1="32" x2="64" y2="46"/><line x1="64" y1="72" x2="64" y2="86"/><line x1="186" y1="32" x2="186" y2="46"/><g class="lock"><rect x="8" y="6" width="112" height="26" rx="4"/><text x="64" y="19">aws_sg</text></g><g class="lock"><rect x="8" y="46" width="112" height="26" rx="4"/><text x="64" y="59">aws_db</text></g><g class="lock"><rect x="8" y="86" width="112" height="26" rx="4"/><text x="64" y="99">aws_db_replica</text></g><g class="lock"><rect x="130" y="6" width="112" height="26" rx="4"/><text x="186" y="19">aws_bucket</text></g><g class="lock"><rect x="130" y="46" width="112" height="26" rx="4"/><text x="186" y="59">bucket_policy</text></g></svg>
<p class="docs-why-foot">The full state locks.</p>
</div>
<div class="docs-why-panel good">
<p class="docs-why-label">Stategraph</p>
<svg class="docs-why-graph" viewBox="0 0 250 118" role="img" aria-label="Only aws_db and aws_db_replica are locked."><line x1="64" y1="32" x2="64" y2="46"/><line x1="64" y1="72" x2="64" y2="86"/><line x1="186" y1="32" x2="186" y2="46"/><g><rect x="8" y="6" width="112" height="26" rx="4"/><text x="64" y="19">aws_sg</text></g><g class="lock"><rect x="8" y="46" width="112" height="26" rx="4"/><text x="64" y="59">aws_db</text></g><g class="lock"><rect x="8" y="86" width="112" height="26" rx="4"/><text x="64" y="99">aws_db_replica</text></g><g><rect x="130" y="6" width="112" height="26" rx="4"/><text x="186" y="19">aws_bucket</text></g><g><rect x="130" y="46" width="112" height="26" rx="4"/><text x="186" y="59">bucket_policy</text></g></svg>
<p class="docs-why-foot">Only the changed resources lock.</p>
</div>
</div>
<figcaption>A change to <code>aws_db</code> and <code>aws_db_replica</code>. With Stategraph, the rest of the state stays free for other changes.</figcaption>
</figure>

<figure class="docs-figure docs-why">
<div class="docs-why-pair">
<div class="docs-why-panel bad">
<p class="docs-why-label">State files</p>
<div class="docs-why-states"><span class="docs-why-state ok">networking</span><span class="docs-why-arrow">&rarr;</span><span class="docs-why-state ok">compute</span><span class="docs-why-arrow">&rarr;</span><span class="docs-why-state fail">application</span></div>
<p class="docs-why-foot">One apply per state. A failure leaves a partial change.</p>
</div>
<div class="docs-why-panel good">
<p class="docs-why-label">Stategraph</p>
<div class="docs-why-states tx"><span class="docs-why-state">networking</span><span class="docs-why-state">compute</span><span class="docs-why-state">application</span></div>
<p class="docs-why-foot">One transaction. All states apply, or none do.</p>
</div>
</div>
<figcaption>A change that reaches three states.</figcaption>
</figure>

| Problem | With Stategraph |
|---------|-----------------|
| Runs wait for the lock on the full state. | Stategraph detects conflicts per resource. Changes that do not overlap plan and apply at the same time, in the same state. See [Resource-level locking](/docs/infrastructure-as-a-database/resource-locking). |
| A large state makes each plan slow. | A plan reads only the resources that the change reaches. See [Infrastructure as a Database](/docs/infrastructure-as-a-database). |
| Split states need dependencies that you connect by hand. | A plan follows the dependencies between states. The states that a change reaches plan and apply as one transaction: all of them apply, or none do. See [Multi-state transactions](/docs/infrastructure-as-a-database/multi-state). |
| A rename or a move can lose state. | A refactor session follows your HCL changes and writes the `moved` blocks for you. See [Refactoring](/docs/infrastructure-as-a-database/refactoring). |
| Changes reach the cloud without review. | Each change goes through a pull request: a plan, policy checks, approvals, and an apply on a comment or on merge. An apply locks the directories and workspaces that it changes, so no other pull request applies over them. Layered runs and stacks put dependent changes in order. See [Pull request workflow](/docs/orchestration/workflows). |
| Anyone with access can apply to production. | With the Pro plan, RBAC, CODEOWNERS enforcement, approval gates, and centralized configuration control who can plan and apply. Runs can get cloud credentials through OIDC. See [Security best practices](/docs/orchestration/security). |
| Changes made outside Terraform stay hidden. | Scheduled drift detection compares your infrastructure with your code, and can open an issue. See [Drift detection](/docs/orchestration/governance/drift-detection). |
| You cannot see what you run or how it changed. | Query every state with SQL, and keep your queries in dashboards. See the blast radius, the dependency graph, the history of each change, and the cloud resources that no state manages. See [Query](/docs/infrastructure-as-a-database/query). |
| You see what a change costs only on the bill. | Stategraph estimates the cost of each plan and shows it in the pull request. It totals the cost per state and per tenant, and attributes it by tag. See [Cost](/docs/infrastructure-as-a-database/cost). |
| AI agents need wide access to your infrastructure. | Skills for Claude Code and other agents, tokens with limited capabilities, and a timeline of each action. See [AI agents](/docs/ai). |

Adopt Stategraph in two steps:

1. Start with Orchestration and the tool that you use now: Terraform, OpenTofu, Terragrunt, Pulumi, or CDKTF. Your state stays where it is.
2. Change to the [`stategraph` engine](/docs/infrastructure-as-a-database/orchestration), and [import your state](/docs/infrastructure-as-a-database/import-state) into Infrastructure as a Database. You can export it back to a Terraform state file.

## The pull request flow

<figure class="docs-figure">
<div class="yt-lite" data-id="AEWnITtgLhA">
<button type="button" aria-label="Play the video: Stategraph Orchestration, how it works" onclick="var b=this.closest('.yt-lite'),f=document.createElement('iframe');f.src='https://www.youtube-nocookie.com/embed/'+b.dataset.id+'?autoplay=1&amp;rel=0&amp;iv_load_policy=3&amp;cc_load_policy=0&amp;playsinline=1&amp;color=white';f.title=this.getAttribute('aria-label');f.allow='accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture';f.allowFullscreen=true;b.replaceChildren(f);"><span class="yt-poster"><span class="yt-poster-kicker">Video &middot; 4 min</span><span class="yt-poster-title">Stategraph Orchestration, how it works</span></span><span class="yt-play" aria-hidden="true"></span></button>
</div>
<figcaption>Orchestration in 4 minutes. <a href="https://youtu.be/AEWnITtgLhA">Watch on YouTube</a>.</figcaption>
</figure>

1. You open, update, or comment on a pull request.
2. Orchestration finds the directories that the change touches. You can set [which files count](/docs/reference/orchestration/configuration/when-modified).
3. Your CI runner plans each directory, as if the pull request were merged.
4. Orchestration posts the plan on the pull request.
5. Your [policy checks](/docs/orchestration/external-tools/opa) and a cost estimate run with the plan. A failed check can [block the apply](/docs/orchestration/governance/gatekeeper) until someone approves it.
6. You comment `stategraph apply`, or you merge, if you turned on [apply after merge](/docs/orchestration/workflows/apply-after-merge).
7. Orchestration applies the plan that you reviewed, and [locks](/docs/orchestration/workflows/advanced/lock-management) those directories until the pull request merges.

- If another pull request changes the same directories first, the apply stops and asks for a new plan.
- Before a `stategraph apply` runs, [your rules](/docs/reference/orchestration/configuration/apply-requirements) must pass, for example approvals.
- With the Pro plan, you can also [control who can run each command](/docs/reference/orchestration/configuration/access-control).

## Infrastructure as a Database

<figure class="docs-figure">
<div class="yt-lite" data-id="LBTpPQHlDZo">
<button type="button" aria-label="Play the video: Stategraph, how it works" onclick="var b=this.closest('.yt-lite'),f=document.createElement('iframe');f.src='https://www.youtube-nocookie.com/embed/'+b.dataset.id+'?autoplay=1&amp;rel=0&amp;iv_load_policy=3&amp;cc_load_policy=0&amp;playsinline=1&amp;color=white';f.title=this.getAttribute('aria-label');f.allow='accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture';f.allowFullscreen=true;b.replaceChildren(f);"><span class="yt-poster"><span class="yt-poster-kicker">Video &middot; 3 min</span><span class="yt-poster-title">Infrastructure as a Database, how it works</span></span><span class="yt-play" aria-hidden="true"></span></button>
</div>
<figcaption>Infrastructure as a Database in 3 minutes. <a href="https://youtu.be/LBTpPQHlDZo">Watch on YouTube</a>.</figcaption>
</figure>

1. You run `stategraph plan` or `stategraph apply`. In a pull request, [Orchestration can do this for you](/docs/infrastructure-as-a-database/orchestration).
2. The CLI sends your Terraform code and the change to the server.
3. The server records the change and returns only the code that the change needs: the changed resources, what they depend on, and what depends on them.
4. The CLI runs Terraform or OpenTofu on it, with your local credentials, and reports the result to the server.
5. The CLI shows the diff, the errors, or a summary.

- The server keeps your state as a graph in PostgreSQL. It does not run your plans and applies.
- Stategraph [locks single resources](/docs/infrastructure-as-a-database/resource-locking), not the whole state. Changes to different resources run at the same time. If two changes touch the same resource, the later one fails.

## Where each part runs

- Stategraph runs on Stategraph Cloud, or on your own Docker Compose, Kubernetes, Amazon ECS, or Google Cloud Run deployment: see [Self-hosting](/docs/admin/self-hosting). It stores your states, transactions, users, and tenants, and serves the console and the API. The open-source edition runs Orchestration.
- Plans and applies run on your GitHub Actions or GitLab CI runners. The `stategraph` CLI runs there or on your machine.
- With Orchestration, you can query runs, pull requests, drift schedules, and more with SQL in your tenant.

## Next steps

- [Core concepts](/docs/get-started/core-concepts): the vocabulary.
- [Workflows](/docs/orchestration/workflows): pull request triggers.
- [Self-hosting](/docs/admin/self-hosting): run Stategraph yourself.
- [Connect GitHub or GitLab](/docs/admin/self-hosting/orchestration): the GitHub App, GitLab, and the webhook secret.
- [Infrastructure as a Database](/docs/infrastructure-as-a-database): transactions, locking, and multi-state transactions.
- [Use with Orchestration](/docs/infrastructure-as-a-database/orchestration): pull request runs with Infrastructure as a Database.

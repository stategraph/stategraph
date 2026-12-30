---
title: AWS OIDC
description: Set up OpenID Connect between GitHub Actions and AWS so Stategraph Orchestration assumes an IAM role without storing long-lived access keys.
order: 2
---

With OpenID Connect (OIDC), the GitHub Actions job that runs your plan assumes an IAM role with a short-lived token from GitHub. You store no AWS access keys in your repository. It is the recommended method for production.

Setup has two steps:

1. Create the OIDC provider and the IAM role in AWS. Do this one time, from your workstation with your own AWS credentials, not through Orchestration.
2. Add an `oidc` hook to `.stategraph/config.yml`.

## Get your organization ID

The trust policy of the role matches the subject (`sub`) of the GitHub token. The subject has two formats:

| Repository | Subject |
|---|---|
| Created, renamed, or transferred after July 15, 2026, or opted in to [immutable subject claims](https://docs.github.com/en/actions/reference/security/oidc#immutable-subject-claims) | `repo:GITHUB_ORG@GITHUB_ORG_ID/REPO@REPO_ID:...` |
| All others | `repo:GITHUB_ORG/REPO:...` |

Each setup method on this page trusts both formats, for all repositories of the organization. `GITHUB_ORG` is your GitHub organization or user name, and it is case-sensitive. `GITHUB_ORG_ID` is its numeric ID:

```bash
gh api users/GITHUB_ORG --jq .id
```

## Quick setup

Create the provider and the role with Terraform, the AWS CLI, or the AWS Console. For a custom trust policy, use the [manual setup](#manual-setup).

### Terraform

You need Terraform and AWS credentials on your workstation, from the AWS CLI or from environment variables.

1. Create `main.tf`:

```hcl
locals {
  github_org    = "GITHUB_ORG"
  github_org_id = "GITHUB_ORG_ID"
}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  thumbprint_list = [
    "6938fd4d98bab03faadb97b34396831e3780aea1",
    "1c58a3a8518e8759bf075b76b750d4f2df264fcd",
  ]
}

resource "aws_iam_role" "stategraph" {
  name = "stategraph"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Condition = {
        StringLike = {
          "token.actions.githubusercontent.com:sub" = [
            "repo:${local.github_org}/*",
            "repo:${local.github_org}@${local.github_org_id}/*",
          ]
        }
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "stategraph" {
  role       = aws_iam_role.stategraph.name
  policy_arn = "arn:aws:iam::aws:policy/PowerUserAccess"
}
```

An AWS account can have only one provider for the GitHub URL. If yours has one, change the `aws_iam_openid_connect_provider` resource to a `data` source with only the `url` argument, and add `data.` to the reference in the role.

2. Apply it:

```bash
terraform init
terraform apply
```

### AWS CLI

Create a CloudFormation stack from the [setup template](https://terrateam-io-public.s3.us-east-2.amazonaws.com/stategraph-setup-cloudformation.yml). If your AWS account already has a provider for the GitHub URL, set `CreateGithubOIDCProvider` to `false`.

```bash
aws cloudformation create-stack \
--stack-name stategraph-setup \
--template-url https://terrateam-io-public.s3.us-east-2.amazonaws.com/stategraph-setup-cloudformation.yml \
--parameters ParameterKey=GithubOrg,ParameterValue=GITHUB_ORG \
ParameterKey=GithubOrgId,ParameterValue=GITHUB_ORG_ID \
ParameterKey=RoleArn,ParameterValue=arn:aws:iam::aws:policy/PowerUserAccess \
ParameterKey=CreateGithubOIDCProvider,ParameterValue=true \
ParameterKey=RoleName,ParameterValue=stategraph \
--capabilities CAPABILITY_NAMED_IAM
```

### AWS Console

1. Open **CloudFormation**, choose **Create stack**, and enter this Amazon S3 URL as the template source:

```text
https://terrateam-io-public.s3.us-east-2.amazonaws.com/stategraph-setup-cloudformation.yml
```

2. Set `GithubOrg` (case-sensitive) and `GithubOrgId`. Set `RoleArn` to `arn:aws:iam::aws:policy/PowerUserAccess`, or to another IAM policy.
3. Keep the default stack options. Orchestration needs none of them.
4. Review and create the stack.

!!! tip "Policy choice"
    `PowerUserAccess` is a starting point. For production, use a custom policy with fewer permissions.

## Configure Orchestration for OIDC

Add an `oidc` hook to `.stategraph/config.yml` at the root of your repository. Replace `AWS_ACCOUNT_ID` with your AWS account ID.

```yaml
hooks:
  all:
    pre:
      - type: oidc
        provider: aws
        role_arn: "arn:aws:iam::AWS_ACCOUNT_ID:role/stategraph"
```

Before each operation, the hook calls `aws sts assume-role-with-web-identity` with the GitHub token. It exports `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and `AWS_SESSION_TOKEN` for the rest of the run. It also sets `AWS_REGION` to the `region` key of the hook, `us-east-1` by default, in place of any earlier value. For `region`, `duration`, `assume_role_arn`, and the other keys, see the [hooks reference](/docs/reference/orchestration/configuration/hooks).

## Manual setup

Use these steps for a custom configuration, or to see each resource that the quick setup creates.

1. Create the OIDC provider, so that AWS trusts the GitHub identity provider:

```bash
aws iam create-open-id-connect-provider \
--url https://token.actions.githubusercontent.com \
--client-id-list sts.amazonaws.com \
--thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1 1c58a3a8518e8759bf075b76b750d4f2df264fcd
```

2. Create `trustpolicy.json` on your workstation. Replace `AWS_ACCOUNT_ID`, `GITHUB_ORG`, and `GITHUB_ORG_ID` with your values.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::AWS_ACCOUNT_ID:oidc-provider/token.actions.githubusercontent.com"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringLike": {
          "token.actions.githubusercontent.com:sub": [
            "repo:GITHUB_ORG/*",
            "repo:GITHUB_ORG@GITHUB_ORG_ID/*"
          ]
        },
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com"
        }
      }
    }
  ]
}
```

To trust only some repositories, replace the two values with one value for each repository. This command prints the value for `REPO`:

```bash
gh api repos/GITHUB_ORG/REPO/actions/oidc/customization/sub --jq '.sub_claim_prefix + ":*"'
```

For tighter conditions, see [Hardening AWS OIDC](/docs/orchestration/security/hardening-aws-oidc).

3. Create the IAM role with the trust policy:

```bash
aws iam create-role \
--role-name stategraph \
--assume-role-policy-document file://trustpolicy.json
```

4. Attach a permissions policy to the role. `PowerUserAccess` is a starting point. For production, use a custom policy.

```bash
aws iam attach-role-policy \
--policy-arn arn:aws:iam::aws:policy/PowerUserAccess \
--role-name stategraph
```

5. Add the `oidc` hook, as in [Configure Orchestration for OIDC](#configure-orchestration-for-oidc).

## Multiple environments

To use one IAM role per environment, put the `oidc` step in [workflows](/docs/reference/orchestration/configuration/workflows), not in `hooks`. Each workflow selects directories with a `tag_query` and runs its own steps.

```yaml
workflows:
  - tag_query: "terraform/production in dir"
    plan:
      - type: oidc
        provider: aws
        role_arn: "arn:aws:iam::PROD_ACCOUNT_ID:role/stategraph-prod"
      - type: init
      - type: plan
    apply:
      - type: oidc
        provider: aws
        role_arn: "arn:aws:iam::PROD_ACCOUNT_ID:role/stategraph-prod"
      - type: init
      - type: apply
  - tag_query: "terraform/staging in dir"
    plan:
      - type: oidc
        provider: aws
        role_arn: "arn:aws:iam::STAGING_ACCOUNT_ID:role/stategraph-staging"
      - type: init
      - type: plan
    apply:
      - type: oidc
        provider: aws
        role_arn: "arn:aws:iam::STAGING_ACCOUNT_ID:role/stategraph-staging"
      - type: init
      - type: apply
```

The role ARN can also come from a repository secret, as `${AWS_ROLE_ARN}`. For more patterns, see [Cloud credentials](/docs/orchestration/security/cloud-credentials).

## Next steps

- [Hardening AWS OIDC](/docs/orchestration/security/hardening-aws-oidc): restrict the trust policy to specific repositories, branches, and environments
- [Multi-environment](/docs/orchestration/workflows/advanced/multi-environment): structure directories and workflows per environment
- [Apply requirements](/docs/reference/orchestration/configuration/apply-requirements): require approvals and passing checks before an apply

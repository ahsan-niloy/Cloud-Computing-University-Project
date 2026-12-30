# Aura Digital Bank

AWS infrastructure for a mock digital bank, written in Terraform and deployed through GitHub Actions. Built by Ahsan Habib Niloy and Kareena Zaman Eula for SENG 4620 at Thompson Rivers University.

## Architecture

| Tier | What runs there |
| --- | --- |
| Public subnets | Application Load Balancer and one NAT gateway |
| Private subnets | EC2 Auto Scaling group, 2 to 4 servers, scaling at 50% CPU |
| Isolated subnets | RDS MySQL, Multi-AZ and encrypted, with no route to the internet |

Each tier spans two availability zones in `ca-central-1`.

## How a change is deployed

1. A pull request runs the format check, validation and `terraform plan` with a read-only role.
2. After the merge, the apply job waits for a second person to approve it.
3. The job plans again and applies exactly that saved plan.

GitHub signs in to AWS through OIDC, so no AWS keys are stored in the repository.

## Daily audit

A Python Lambda runs every day. It finds transfers above CAD 10,000, saves a CSV report to S3, and sends alerts through SNS and SES. It reads the database password from Secrets Manager and connects over TLS.

## A trade-off we made

We used one NAT gateway instead of two to save money. If its zone fails, servers in the other zone lose outbound internet access.

## Folders

| Folder | What it holds |
| --- | --- |
| `infra/modules` | Terraform modules: network, database, app and audit |
| `infra/envs/prod` | The production configuration |
| `infra/bootstrap` | Terraform state bucket, OIDC and deploy roles |
| `lambda/audit_report` | The daily audit function |
| `legacy` | The earlier version, built by hand before Terraform |

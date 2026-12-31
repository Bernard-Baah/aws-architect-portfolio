# AWS Solutions Architect Portfolio

Five hands-on AWS projects, built with Terraform, that together form one connected environment:
a highly available app, a serverless pipeline, multi-region disaster recovery, a governed
multi-account landing zone, and full observability with measured cost savings.

Built by **Bernard Baah**, AWS data center infrastructure technician (L3 troubleshooting, rack
deployments, fiber) and AWS Certified Solutions Architect – Professional. · [bernardbaah.com](https://www.bernardbaah.com)

## Projects

| # | Project | What it proves | Status |
|---|---------|----------------|--------|
| 0 | [Shared setup](00-setup/) | Remote state, CI with OIDC (immutable repo IDs), PR annotations for fmt/validate errors | ✅ Done |
| 1 | [HA multi-tier web app](01-ha-web-app/) | CloudFront + WAF → internal ALB → ASG → RDS Multi-AZ. Measured: 100% availability on graceful replacement, 96.5% on instance crash, 40 s DB failover | ✅ Done |
| 2 | [Serverless event-driven pipeline](02-serverless-pipeline/) | S3 → EventBridge → Step Functions → Lambda/DynamoDB/SNS; IAM-auth query API. Measured: 500-file burst with 0 lost (10-concurrency account, throttles absorbed), ≈ $0.19 per 1,000 files, incident drill DLQ → redrive → alarm OK; 38 unit tests | ✅ Done |
| 3 | [Multi-region disaster recovery](03-multi-region-dr/) | Warm standby us-east-1 → us-west-2: CloudFront origin failover, cross-region RDS replica, password never in state. Game day: **100% availability** through a primary-region outage, **writable in 9 min 15 s** (target 15) | ✅ Done |
| 4 | [Multi-account landing zone](04-landing-zone/) | Adopted an existing AWS Organization into Terraform: guardrail SCPs, org CloudTrail into a locked Log Archive, GuardDuty + Config + Security Hub run from an Audit account, Identity Center SSO. Tested: an Identity Center **admin is denied** turning off Config by the SCP; Security Hub failed checks **236 → 152** and critical **26 → 12** by day 3 | ✅ Done |
| 5 | [Observability & FinOps](05-observability-finops/) | Project 02 redeployed into the landing zone's dev account with SLOs, one composite page and a runbook. Game day: a bad IAM change **paged in ~2 min**, no data lost. Dev telemetry visible from Audit. Cost model priced live and **matched the bill to the cent**: dev-sized Project 01 is **51% cheaper** | ✅ Done |
| 6 | [Multi-tenant Kubernetes platform](06-eks-platform/) | EKS in the landing zone's dev account, built in Terraform (~15 min) with access entries, managed add-ons and Karpenter on Spot via Pod Identity. Measured: **5 pods on 2 new Spot nodes in 37 s**, consolidated back in **127 s**. GitOps with Argo CD: **merge → live in 1 min 42 s**, hand edits reverted in **12 s**. Two tenants isolated by RBAC, quotas, default-deny network policy, Pod Security and Argo CD projects: **12/12 guardrail checks pass**. Prometheus, Grafana and a 99.5% SLO: an outage **paged in 82 s** and cleared 25 s after GitOps restored it. Kyverno refuses non-compliant deploys (**10/10 policy checks**) and Trivy in CI caught **9 critical CVEs** in the app's own image before they could ship again. Next: an operator and RKE2 portability | 🚧 Phases 1–5 ✅ |

## Project 01 at a glance

[![Project 01 architecture](docs/diagrams/01-ha-web-app.svg)](01-ha-web-app/)

## Project 02 at a glance

[![Project 02 architecture](docs/diagrams/02-serverless-pipeline.svg)](02-serverless-pipeline/)

## Project 03 at a glance

[![Project 03 architecture](docs/diagrams/03-multi-region-dr.svg)](03-multi-region-dr/)

## Project 04 at a glance

[![Project 04 architecture](docs/diagrams/04-landing-zone.svg)](04-landing-zone/)

## Project 05 at a glance

[![Project 05 architecture](docs/diagrams/05-observability-finops.svg)](05-observability-finops/)

## Repository layout

```
.
├── 00-setup/                 # Account setup + Terraform remote-state bootstrap
├── 01-ha-web-app/
├── 02-serverless-pipeline/
├── 03-multi-region-dr/
├── 04-landing-zone/
├── 05-observability-finops/
├── 06-eks-platform/          # infra/ (Terraform), gitops/, apps/, scripts/
├── modules/                  # Reusable Terraform modules shared across projects
├── docs/diagrams/            # Architecture diagrams (draw.io source + PNG exports)
└── .github/workflows/        # Terraform fmt/validate on every pull request
```

## Conventions

- **Everything is code.** Every project deploys with `terraform apply` and is removed with `terraform destroy`.
- **Tags on everything:** `Project=<project-name>`, `Owner=bernard`, `ManagedBy=terraform`.
- **No long-lived keys.** CI assumes an AWS role through GitHub OIDC.
- **Cost guardrails.** A $25/month AWS Budget with alerts; labs are destroyed after each session.

## Each project README covers

1. Problem statement and business scenario
2. Architecture diagram
3. Key design decisions and trade-offs
4. Results with numbers (RTO, latency, cost/month, % saved)
5. Well-Architected pillars addressed
6. Deploy / destroy commands
7. What I'd change for production

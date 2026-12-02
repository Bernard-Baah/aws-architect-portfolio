# 04 · Secure multi-account landing zone

> **Status:** ✅ Core landing zone deployed and tested (organization, guardrails, logging, detection, hardening, Identity Center)

![Project 04 architecture](../docs/diagrams/04-landing-zone.png)

## Problem
Projects 01–03 ran in one account where any admin could do anything, anywhere. Real companies split workloads, logs and security tooling across accounts so that one compromised or careless identity can't erase the evidence or switch off detection. This project turns the portfolio account into the management account of an AWS Organization with guardrails, central logging and central security findings, all in Terraform.

**Brownfield start:** the account already managed an organization from an earlier project. Terraform adopts it with an `import` block and brings it under code, instead of creating a fresh one, and reuses its two idle member accounts as dev and prod. That's the more common situation at real companies.

## Structure
```
Management account (the existing portfolio account: Organizations, billing, Terraform state)
├── Security OU      → lz-log-archive, lz-audit
├── Workloads OU     → dev, prod (adopted from the earlier org)
└── Sandbox OU       → (empty)
```

## Why hand-built Terraform instead of Control Tower
| | Control Tower | This build |
|---|---|---|
| What you learn | Clicks through a wizard | Every Organizations, SCP, CloudTrail, GuardDuty and Identity Center resource |
| Change review | Console drift, landing-zone upgrades | Pull request + `terraform plan` in CI |
| Lab cost | Config recorders in every governed region from day one | Only what each layer turns on |
| Teardown | Unmanage accounts first, then decommission | `terraform destroy` per layer |

Control Tower is the right call for a real company that wants AWS to own the upgrades. Building the pieces by hand is how you understand what it does.

## Layers
Each layer is its own Terraform stack, so a later layer's provider can assume a role in an account that the earlier layer already created.

| Layer | Folder | What it creates |
|---|---|---|
| 1 | `organization/` | Organization (imported), 3 OUs, 2 new + 2 adopted member accounts, centralized root access, 2 SCPs |
| 2 | `security/` | Org CloudTrail → Log Archive (Object Lock, KMS), then GuardDuty + Security Hub delegated to Audit and EventBridge auto-response |
| 3 | `identity/` | IAM Identity Center permission sets: Admin (break-glass), PowerUser → Dev, ReadOnly → Prod |

## Guardrails (layer 1)
| SCP | Denies | Exempt |
|---|---|---|
| `guardrails` | Leaving the org; stopping or deleting CloudTrail, GuardDuty, Config, Security Hub; any action by a member account's root user | `OrganizationAccountAccessRole` (baseline statement only, so Terraform can still manage and tear down) |
| `region-allowlist` | Regional APIs outside us-east-1 and us-west-2 (global services like IAM, CloudFront, Route 53 excepted) | Nobody |

SCPs never apply to the management account, which is why no workloads run there.

**Centralized root access** removes long-lived root passwords and keys from every member account. Root-only tasks (like unlocking a bucket policy that locks everyone out) go through short-lived `sts:AssumeRoot` sessions from the management account.

## Deploy layer 1
Account creation is real and slow to undo, so read the plan before typing `yes`.

```bash
cd 04-landing-zone/organization
cp example.tfvars terraform.tfvars
terraform init -backend-config="bucket=bernard-tfstate-40b007"
terraform plan
terraform apply
```

Expect around 5 to 10 minutes: each account takes a few minutes to provision.

## Deploy layer 2a: organization CloudTrail
One trail in the management account logs every API call in every account and region into `org-cloudtrail-<log-archive-id>` in Log Archive:
- **SSE-KMS** with a customer managed key owned by Log Archive. Only CloudTrail can encrypt with it; Audit can decrypt for investigations.
- **Object Lock** (governance mode, 7 days in this lab) and **log file validation**, so deleting or editing a log is blocked or detectable.
- **Bucket policy** lets CloudTrail write only when the request comes from this trail (`aws:SourceArn`), and denies non-TLS access.

```bash
cd 04-landing-zone/security
terraform init -backend-config="bucket=bernard-tfstate-40b007"
terraform plan
terraform apply
```

Terraform reaches Log Archive by assuming `OrganizationAccountAccessRole` from the management account. CI validates this stack but doesn't plan it: the CI role is read-only in the management account and deliberately can't assume admin roles in member accounts.

## Deploy layer 2b: GuardDuty
The management account makes Audit the GuardDuty **delegated administrator** in us-east-1 and us-west-2. From Audit, GuardDuty is auto-enabled for every existing and future account, so findings from all 5 accounts land in one place. Members can't switch it off: they aren't the admin, and the guardrails SCP denies the delete and disassociate calls.

```bash
cd 04-landing-zone/security
terraform init
terraform apply
```

## Deploy layer 2c: AWS Config
Security Hub scores accounts from AWS Config, so every account records its resources first:
- **Every account, both regions:** `modules/account-config` (Config's service-linked role + daily recorder + delivery channel), one call per account. The first version used a custom recorder role; Security Hub's critical control **Config.1** requires the service-linked role, so the recorders were switched in place.
- **Delivery:** one bucket in Log Archive. Only principals in this organization named `config-recorder*` can write, and only under their own account's prefix.
- **Daily** recording instead of continuous keeps cost to cents for quiet lab accounts. Global resources (IAM) are recorded in us-east-1 only.

**Lesson learned: why not a StackSet?** The first version used a service-managed CloudFormation StackSet so new accounts would get Config automatically. Every stack failed with "AWS::Config::ConfigurationRecorder ... did not stabilize". CloudFormation's recorder resource starts recording as soon as it's created, which needs a delivery channel, but a delivery channel can't be created without a recorder, so the two deadlock. Terraform creates the recorder stopped, adds the channel, then starts recording. Trade-off: a new account needs one more module call (Control Tower or a StackSet with a custom resource would automate it).

**Second lesson: the guardrails stopped our own cleanup.** Deleting the failed stacks also failed in the accounts where a recorder had been created. StackSet stacks in member accounts run as a normal IAM execution role, not a service-linked role, so the guardrails SCP's deny on `config:DeleteConfigurationRecorder` applied to CloudFormation too. Fix: detach those stack instances with `--retain-stacks`, then delete the stacks directly as `OrganizationAccountAccessRole`, the one role the SCP exempts. The guardrail worked exactly as designed; the cleanup path just has to go through the exempt role.

## Deploy layer 2d: Security Hub
Security Hub CSPM with **central configuration**: Audit is the delegated admin, us-east-1 is the home region (findings from us-west-2 aggregate there), and a single configuration policy associated with the org root turns on **AWS Foundational Security Best Practices** in every current and future account. Members can't opt out; only the admin's policy decides.

**Lesson learned:** the first apply stopped at central configuration with `ResourceNotFoundException: Central configuration couldn't be enabled because data from organization ... is still syncing. Retry later.` Delegating the admin starts an asynchronous copy of the organization's account list into Security Hub. The 4 resources already created were kept in state; re-running `terraform apply` about 15 minutes later created the remaining 3 (central configuration took 1m09s, the root association 1m31s).

## Layer 3a: hardening from the baseline findings
Most baseline failures came in tens: one per account per region, which means account settings rather than resources. Fixed in code (`modules/account-hardening`, once per account):

| Fix | Controls | Baseline failed checks |
|---|---|---|
| Block public sharing of SSM documents | SSM.7 (critical) | 10 |
| Block public EBS snapshot sharing | EC2.182 (high) | 10 |
| EBS encryption by default | EC2.7 | 10 |
| Account-level S3 Block Public Access | S3.1 | 10 |
| IAM password policy (14+ chars, all classes, no reuse of last 24, no forced expiry per NIST 800-63B) | IAM.7 | 10 |
| SSM Automation output logged to CloudWatch | SSM.6 | 10 |
| Security alternate contact on every account (details in a gitignored `terraform.tfvars`) | Account.1 | 10 |
| Org trail also streams to CloudWatch Logs (`/aws/cloudtrail/org-trail`, 90-day retention; S3 keeps the long-term copy) | CloudTrail.5 | 10 |
| Delete unused default VPCs (`scripts/delete-default-vpcs.sh`, dry run by default, skips any VPC with network interfaces) | EC2.2, EC2.6, EC2.10, EC2.15, EC2.55–58, EC2.60 | ~140 |

**Default VPC result:** 9 of 10 deleted. The script skipped the management account's us-east-1 default VPC because it still had 2 network interfaces: a 2023 test instance (terminated) and a stopped instance belonging to a separate personal project (kept). That VPC stays on purpose until that workload moves into its own member account, which is the landing-zone way to separate it from the management account.

Deferred on purpose: **Inspector.1–4, Macie.1, GuardDuty.5–13** (paid scanning/protection plans; decision documented rather than switched on blindly).

## Layer 3b: IAM Identity Center
People sign in once at the access portal and choose an account and role. No IAM users or long-lived keys exist in member accounts. The Identity Center instance already existed from the earlier project, so `identity/` reads it with a data source and adds only `LZ-`-prefixed resources.

| Permission set | Policy | Session | Assigned to `lz-platform-team` in |
|---|---|---|---|
| LZ-Admin | AdministratorAccess | 1 h | log-archive, audit, dev, prod |
| LZ-PowerUser | PowerUserAccess | 4 h | dev |
| LZ-ReadOnly | ReadOnlyAccess | 4 h | prod, audit |

Access goes to a **group**, never directly to a user, so onboarding a teammate is one group membership. Each permission set becomes an `AWSReservedSSO_*` role in its accounts, and those roles are **not** exempt from the guardrails SCP: even LZ-Admin can't stop CloudTrail or delete GuardDuty.

## Cost switches (after the measurements)
Security Hub CSPM is billed per security check and AWS Config per configuration item and per rule evaluation, and Security Hub's checks run as Config rules. Measured on day 4 (233 checks for one account-region), the pair would cost roughly **$30/month** across 5 accounts × 2 regions after the trial: more than the $25 org budget. With the before/after scores recorded, both are switched off:

```bash
cd 04-landing-zone/security
terraform apply
```

- `security_hub_enabled = false` (default): the same central policy, still on the org root, becomes **Security Hub disabled**, so AWS turns it off in every member account. A disabled policy can't switch off the delegated admin's own hub, and Audit can't change it locally, so a second policy attached directly to Audit keeps its hub with **no standards** (no checks, no bill).
- `config_enabled = false` (default): the recorders, delivery channels and service-linked roles are removed; the central bucket keeps the snapshots.
- **Result (2026-11-11):** Config 0 recorders in all 10 account-regions; Security Hub "not subscribed" in all 8 member account-regions; Audit keeps its admin hub with no standards enabled.
- **Lessons:** central configuration means *only the admin's policies* can change a member, including the admin itself (`BatchDisableStandards` → "only the administrator can access this operation"), and a disabled policy never disables the delegated admin. Also, once the policy removed the management account's hub, Terraform tried to re-enable it and was refused, so every per-account Security Hub resource has to follow the same switch.
- `cloudtrail_enabled = false` (default, added at the lab teardown): the org trail, its Log Archive bucket, KMS key and CloudWatch log group are removed. Object Lock decides the order: logging was stopped first (`aws cloudtrail stop-logging`, 2026-11-18), the last log files' 7-day governance locks expired on 2026-11-26, and only then did `terraform apply` empty and delete the bucket with no bypass needed. The KMS key waits out its 7-day deletion window.
- **Kept:** GuardDuty (measured at cents per account), SCPs, Identity Center, hardening, budgets. A full rebuild is one apply away with `-var cloudtrail_enabled=true -var security_hub_enabled=true -var config_enabled=true`.

## Cost
Layer 1 is free: Organizations, OUs, SCPs and idle accounts cost nothing. AWS Config (daily recording) costs cents per account-region for quiet accounts. Security Hub CSPM and GuardDuty each have a 30-day free trial per account and region, then is usage-based (small for idle lab accounts). Layer 2a: the first copy of management events is free; expect about $1/month for the KMS key plus cents of S3. Later layers add CloudTrail data storage, GuardDuty and Security Hub (both have 30-day free trials per account), noted in each layer.

## Teardown (read before deploying)
- `terraform destroy` **closes** the member accounts (`close_on_deletion = true`) rather than removing them, because a removed account would need its own payment method and root login.
- AWS lets an organization close at most **10 member accounts per rolling 30 days**; this build has 4.
- Destroying the stack would also delete the imported organization once it has no member accounts.
- A closed account stays in a **90-day post-closure period**: it can be reopened through Support, still counts toward the organization's account quota, and its email address can never be used for another AWS account.
- The organization itself deletes once it has no member accounts. Closed accounts drop out after the 90 days.

## Build checklist
- [x] Hand-built Organizations + Terraform (no Control Tower)
- [x] SCPs: deny leave-org, deny disabling CloudTrail/GuardDuty/Config/Security Hub, region allow-list, deny root
- [x] Centralized root access for member accounts
- [x] Org CloudTrail → Log Archive (Object Lock, KMS)
- [x] GuardDuty delegated to Audit (both regions, auto-enable all members)
- [x] AWS Config in every account and both regions (Terraform module per account)
- [x] Security Hub delegated to Audit (central configuration, FSBP in every account, us-west-2 linked)
- [x] Free account-wide hardening from the Security Hub baseline (layer 3a)
- [ ] EventBridge → Lambda auto-response for high-severity findings
- [x] IAM Identity Center permission sets (Admin, PowerUser dev, ReadOnly prod/audit) via a group
- [ ] Redeploy Project 01 into Dev via GitHub Actions + a per-account OIDC role

## Results
| Metric (FSBP v1.0.0, 5 accounts × 2 regions) | First reading | Day 2 (after layer 3a) | Day 3 (all fixes) |
|--------|--------|-------|-------|
| Security Hub security score | 92% (342 passed / 29 failed controls) | 87% (323 passed / 48 failed controls) | **88%** (326 passed / 45 failed) |
| Failed checks | 214 / 3,533 | 236 / 3,666 | **152 / 3,660** (−36% vs day 2) |
| Failed by severity | 26 critical · 54 high · 134 medium · 0 low | 16 critical · 78 high · 132 medium · 10 low | **12 critical** · 59 high · 71 medium · 10 low |

**Why the score went *down* after fixing things.** The first reading was taken a few hours after AWS Config started, before its first full snapshot, so Security Hub hadn't evaluated every resource yet (+133 checks the next day, including the new log buckets, KMS key and IAM roles). And the score counts **controls**, not checks: a control fails if a single resource fails it. One default VPC kept on purpose in the management account (it hosts a separate workload) keeps ~9 VPC controls failing org-wide on its own. The per-control check counts show what the fixes actually did:

| Control | First reading | Day 2 |
|---------|--------------:|------:|
| SSM.7 (critical) | 10 | **0** |
| SSM.6 · S3.1 · EC2.7 | 10 each | **0** |
| EC2.10 · EC2.55–58 · EC2.60 | 10 each | 1 each (the kept VPC) |
| EC2.15 | 50 | 20 (deleted subnets still ageing out) |
| Config.1 (critical) | 10 | 10 → fixed day 2 by switching to the service-linked role (all 10 recorders confirmed on `AWSServiceRoleForConfig`) |

Day 3, after Config.1, Account.1 and CloudTrail.5 were fixed: failed checks fell from 236 to 152 and critical from 16 to 12. Most of what remains is the deferred paid services (Inspector, Macie, extra GuardDuty plans) and the one default VPC kept on purpose.

Lesson: measure a baseline only after the data source has completed a full cycle, and report per-control results next to the headline score.

| Layer 1 deploy | Result |
|----------------|--------|
| Existing organization adopted | 3 imported, 10 added, 3 changed, **0 destroyed** |
| New accounts (log-archive, audit) | Created in 12–13 s each |
| Adopted accounts (dev, prod) | Moved into Workloads OU, names and emails unchanged |
| CI plan after apply | No changes (code matches the org) |

| SCP test (dev account, as `OrganizationAccountAccessRole`, an admin) | Result |
|-----------------------------|--------|
| `sts get-caller-identity` | ✅ Allowed: management account can administer dev |
| `ec2 describe-vpcs` in us-east-1 | ✅ Allowed (allow-listed region) |
| `ec2 describe-vpcs` in eu-west-1 | ⛔ **Denied**: "explicit deny in a service control policy" naming the `region-allowlist` policy |
| Stop the org CloudTrail from dev as Identity Center **LZ-Admin** | ⛔ **Denied** by CloudTrail itself ("no permission to operate on this resource"): the org trail belongs to the management account, so members can't touch it at all |
| Stop the Config recorder in dev as Identity Center **LZ-Admin** (`AWSReservedSSO_LZ-Admin_*`) | ⛔ **Denied**: "explicit deny in a service control policy" naming the `guardrails` policy. A full admin of the account still can't switch off the security baseline |

| CloudTrail → CloudWatch Logs test | Result |
|------------------------------------|--------|
| Apply | 3 added, 1 changed, 0 destroyed |
| Logs Insights `stats count(*) by recipientAccountId` over the first minutes | ✅ **All 5 accounts** in one log group (management 115, log-archive 16, audit 4, prod 2, dev 1) |

| Identity Center test (layer 3b) | Result |
|---------------------------------|--------|
| Apply | 16 added, 0 destroyed (existing instance reused, `LZ-` names) |
| Sign-in | Access portal with password + MFA; shows the 4 member accounts, never management |
| Roles | dev → LZ-Admin, LZ-PowerUser; prod → LZ-Admin, LZ-ReadOnly; audit → LZ-Admin, LZ-ReadOnly; log-archive → LZ-Admin |

| Org CloudTrail test (layer 2a) | Result |
|--------------------------------|--------|
| Trail status from management | `IsLogging: true` |
| Dev account activity in Log Archive | ✅ Delivered to `AWSLogs/<org-id>/<dev-id>/CloudTrail/` about 4 minutes after the calls |
| SCP-denied eu-west-1 call | ✅ **Still recorded**: a log file appeared under `eu-west-1/` even though the call was blocked |
| Delete a log file version as a Log Archive admin | ⛔ **AccessDenied**: "object protected by object lock" |

| GuardDuty test (layer 2b) | Result |
|---------------------------|--------|
| Audit is delegated admin in us-east-1 and us-west-2 | ✅ Org auto-enable = `ALL` |
| Members listed in Audit right after apply | 0: auto-enable enrolls *existing* accounts in the background, so members are now added explicitly in code |
| Members after explicit enrollment | ✅ 4/4 **Enabled** (management, log-archive, dev, prod) |

| AWS Config test (layer 2c) | Result |
|----------------------------|--------|
| Recorders across 5 accounts × 2 regions | ✅ **10/10 recording**, daily mode |
| Delivery to the central Log Archive bucket | ✅ 10/10 `lastStatus: SUCCESS` (cross-account bucket policy works) |
| Final apply | 36 added, 1 changed, **0 destroyed** |

**Lesson learned:** enrolling the management account failed twice under Terraform with "Provider produced inconsistent result: Root object was present, but now absent". The same `create-members` call succeeded by hand minutes later, so it was eventual consistency right after its detector was created. Fix: enroll by hand, then adopt with `import` blocks so the code still describes reality.

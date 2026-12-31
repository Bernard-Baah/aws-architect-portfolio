# 06 · Multi-tenant Kubernetes platform on EKS

A Terraform-built EKS platform where two tenant teams deploy through GitOps, with isolation, observability, policy and a failure test for each claim. It runs in the **dev account of the [Project 04 landing zone](../04-landing-zone/)**, so the cluster sits under the same SCP guardrails, region allow-list and GuardDuty as any other workload.

| Folder | What lives there |
|---|---|
| `infra/` | Terraform: VPC, EKS control plane, node group, add-ons |
| `gitops/` | `apps/`: one Argo CD Application per app; the root app deploys whatever is here |
| `apps/` | Helm charts for the tenant apps (`storefront`, reused by tenant-b as `catalog`) |
| `platform/` | `tenants`: the platform-owned guardrails for every tenant team; `monitoring`: Prometheus, Grafana, probes and SLO alerts; `policy`: Kyverno and its admission policies; `tenant-operator`: the Tenant CRD and operator |
| `charts/` | `karpenter-nodepool` (NodePool + EC2NodeClass) and `argocd-root` (the app-of-apps root), both installed by Terraform |
| `rke2/` | Phase 6b: one RKE2 node (Terraform, dev account) running the same Argo CD and Git path as EKS |
| `operator/` | The tenant operator: Go, controller-runtime, unit tests; CI builds, scans and publishes its image |
| `scripts/` | `up.sh` (build + time to healthy), `scale-test.sh`, `gitops-test.sh`, `tenancy-test.sh`, `observe-test.sh`, `policy-test.sh`, `operator-test.sh` (one test per phase); `rke2-up.sh`, `rke2-test.sh`, `rke2-down.sh` (Phase 6b), `down.sh` (teardown) |

## Plan
| Phase | Build | Result to measure | Status |
|---|---|---|---|
| 1. Cluster | EKS in Terraform, managed node group, managed add-ons, Pod Identity, Karpenter | Built in **~15 min**; Karpenter scales out in **37 s** and back in **127 s**; zero long-lived keys | ✅ Done |
| 2. GitOps | Helm chart for a sample app, Argo CD app-of-apps, Git as the only path to the cluster | Merge → live in **1 min 42 s**; hand edits reverted in **12 s** | ✅ Done |
| 3. Multi-tenancy | Namespace per tenant, RBAC, quotas, default-deny NetworkPolicies, Pod Security Standards, Argo CD projects | **12/12 guardrail checks pass**: cross-tenant traffic, quota overrun, privileged pods and cross-tenant deploys all refused | ✅ Done |
| 4. Observability | Prometheus + Grafana, blackbox probes, 99.5% SLO with burn-rate alerts | Outage paged in **82 s** (fast-burn page at 113 s); cleared **25 s** after Argo CD restored the app | ✅ Done |
| 5. Policy | Kyverno policies, Trivy scanning in CI | **10/10 policy checks pass**: every bad deploy refused at admission, running apps 30/30 compliant; CI **caught 9 real critical CVEs** in the storefront image | ✅ Done |
| 6. Portability | Small operator; same charts on RKE2 | Same app on EKS and RKE2, no chart changes | 🚧 operator ✅ (tenant onboarded in 5 s, drift fixed in 3 s); RKE2 built, test pending |

## Phase 1: the cluster
```
module.network (shared module, 2 AZs)
  public subnets  ── NAT gateway, later the load balancers
  private subnets ── EKS nodes (no public IPs)

aws_eks_cluster   API endpoint: private for nodes, public for kubectl (IAM auth, CIDR-limited)
  ├─ access entries (authentication_mode = API; no aws-auth ConfigMap)
  ├─ add-ons: vpc-cni, kube-proxy, eks-pod-identity-agent → nodes → coredns
  ├─ node group "system": 2 × t3.medium Spot, AL2023, one per AZ, SSM instead of SSH
  └─ Karpenter 1.15 (on the system nodes, AWS access via Pod Identity)
       NodePool "default": Spot first, c/m/t/r gen 5+, medium–xlarge, ≤ 8 vCPU total,
                           consolidate when empty/underused after 1 min, replace weekly
       EC2NodeClass: AL2023, private subnets, IMDSv2 only, encrypted gp3
       Interruption queue: SQS ← EventBridge (Spot warning, rebalance, health, state change)
```

**Design choices**
- **Dev account, not management.** Terraform assumes the landing zone's admin role into dev (account IDs read from the org's state), the same way Projects 02 and 05 deploy there.
- **Access entries.** `authentication_mode = "API"`: who can use the cluster is managed through the EKS API and visible in Terraform, instead of an `aws-auth` ConfigMap that one bad edit can lock everyone out of.
- **Managed add-ons, in order.** `bootstrap_self_managed_addons = false`, then the CNI, kube-proxy and Pod Identity agent go in before the nodes (a node is only Ready once the CNI runs) and CoreDNS after them (it needs nodes to schedule on).
- **No long-lived keys anywhere.** Terraform uses an assumed role, nodes use an instance role, workloads will use Pod Identity, and node shell access is Session Manager (no SSH key, no port 22).
- **Stays in standard support.** `upgrade_policy.support_type = "STANDARD"`: an out-of-date version is upgraded instead of moving to extended support at 6× the hourly price.
- **Karpenter for workload capacity.** The managed node group is a fixed floor for add-ons and Karpenter itself; Karpenter adds right-sized Spot nodes only when pods are pending and removes them a minute after they're empty or underused. A NodePool CPU limit caps what a runaway deployment can launch, and the interruption queue lets it drain a Spot node in the two-minute warning instead of losing pods.
- **Karpenter IAM from the source.** The controller policy follows Karpenter's own v1.15 CloudFormation template statement by statement, scoped by cluster and NodePool tags, and reaches AWS through a Pod Identity association rather than an IRSA trust policy.
- **Cheap by default.** One NAT gateway, Spot nodes across two instance types, 7-day control plane log retention, and the whole stack is destroyed after each session.

## Phase 2: GitOps with Argo CD
```
Terraform ─ installs ─▶ Argo CD 3.6 (system nodes) + Application "root"
                                   │ watches main: 06-eks-platform/gitops/apps
                                   ▼
                        Application "storefront" ─▶ Helm chart apps/storefront
                                                     ns storefront: 2 pods across AZs
```
- **Terraform stops at the platform.** It installs Argo CD and one root Application, nothing else. Every app after that is a file in `gitops/apps/` and a chart in `apps/`, so the only way to change what runs is a merged pull request.
- **App of apps.** The root Application deploys every manifest in `gitops/apps/`; adding an app is adding a file.
- **Self-heal and prune on every app.** A `kubectl edit` is reverted to what Git says, and an app removed from Git is removed from the cluster.
- **A hardened sample app.** `storefront` runs unprivileged nginx with a read-only root filesystem, all capabilities dropped, a seccomp profile and zone spreading; a checksum annotation rolls the pods when the page changes.
- **Git checked about every minute** (`timeout.reconciliation: 60s`), because Argo CD is only reachable through port-forward, so GitHub webhooks can't reach it.

Argo CD UI: `kubectl -n argocd port-forward svc/argocd-server 8080:80`, then http://localhost:8080 as `admin` with the password from `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d`.

Tests: `./scripts/gitops-test.sh drift` (scale to 0 and rewrite the page by hand, time the revert) and `./scripts/gitops-test.sh deploy` (run after merging a change to `apps/storefront/values.yaml`, time until it's live).

## Phase 3: Multi-tenancy
Two tenant teams share the cluster. The platform team owns the guardrails (`platform/tenants`, one list entry per team); each tenant owns only its app.

| Guardrail | How | What a tenant can't do |
|---|---|---|
| Namespace | `tenant-a`, `tenant-b`, created by the platform chart | Create namespaces or anything cluster-wide |
| RBAC | Role `tenant-developer` bound to the team's group (`tenant-a-devs`) | Touch another tenant; edit its own quota, limits, network policies or RBAC |
| Quota and defaults | ResourceQuota (1 vCPU / 1 GiB requests, 10 pods, no load balancers) + LimitRange defaults | Take more than its share, or dodge the quota by leaving requests out |
| Network | VPC CNI network policy (eBPF): default deny, allow same namespace, allow DNS only | Reach the other tenant, or the internet |
| Pod Security | Namespace label `pod-security.kubernetes.io/enforce: restricted` | Run privileged, as root, or with extra Linux capabilities |
| Argo CD | One AppProject per tenant: its own namespace as the only destination; quota, limits, network policy and RBAC blacklisted | Point an app at another tenant, or ship a change to its own guardrails |

- **Guardrails self-heal too.** The `tenants` app runs with self-heal, so a deleted quota or network policy is put back by Argo CD, the same way as an app.
- **Sync waves.** `tenants` is wave -1, so namespaces and projects exist before the tenants' apps sync; the apps also retry with backoff on a fresh cluster.
- **Network policy is the CNI's own.** `enableNetworkPolicy` on the VPC CNI add-on enforces standard Kubernetes NetworkPolicies with eBPF, so there is no extra network plugin to run; kubelet health probes from the node stay allowed.

Test: `./scripts/tenancy-test.sh` tries to break each guardrail (RBAC as an impersonated tenant developer, cross-tenant and internet traffic from a tenant pod, a pod over quota, a privileged pod, an Argo CD app aimed at the other tenant) and prints PASS/FAIL for each.

## Phase 4: Observability
`platform/monitoring` is a small wrapper chart that Argo CD deploys like everything else (a file in `gitops/apps`, nothing installed by hand):

| Piece | What it does |
|---|---|
| kube-prometheus-stack | Prometheus, Alertmanager, Grafana, node-exporter, kube-state-metrics and the stock Kubernetes alert rules. Control-plane scrapes are off: EKS runs those components, so they can't be scraped |
| Blackbox exporter + `Probe`s | Requests each tenant app's Service every 15 s, from outside the app, the way a user would. `probe_success` is the SLI |
| SLO rules | Objective: 99.5% of probes succeed (0.5% error budget, about 3.6 h per 30 days). Recording rules over 5m, 30m, 1h and 6h |
| Alerts | `TenantAppDown` (down for 1 min). `TenantAppErrorBudgetBurnFast` (page: 5m **and** 1h burn above 14.4×) and `…BurnSlow` (ticket: 30m and 6h above 6×), the multi-window burn-rate approach from Google's SRE workbook |
| Grafana dashboard | "Tenant apps: availability SLO": availability, error budget left, burn rate against the 14.4× line, response time |

Design choices:
- **Black-box first.** The probe catches what a pod's own health check can't, like a broken Service or network policy, because it tests the path users take.
- **The platform may watch tenants, not the reverse.** A new `allow-monitoring` policy in every tenant namespace lets in only the blackbox exporter's pods, only on the app port. Tenants still can't reach the monitoring namespace.
- **No disk.** Prometheus keeps 24 h in memory (the cluster lives for hours) and is marked `karpenter.sh/do-not-disrupt` so consolidation doesn't wipe it.
- **Grafana has no login to steal.** Read-only anonymous access, password login switched off, reachable only through `kubectl port-forward`.

Test: `./scripts/observe-test.sh` pauses Argo CD for the storefront (its self-heal would otherwise end the outage in seconds), scales it to 0, and times the outage → `TenantAppDown` firing → Alertmanager → the fast-burn page. Then it unpauses Argo CD, which restores the app from Git, and times until the alert clears. To watch it in Grafana: `kubectl -n monitoring port-forward svc/grafana 3000:80`, then open http://127.0.0.1:3000/d/tenant-slo.

## Phase 5: Policy
Two gates, one at each end of the path to the cluster:

| Gate | Where | What it stops |
|---|---|---|
| **Trivy** | CI, on every pull request | A tenant app image with a CRITICAL vulnerability that has a fix (the PR can't go green, so it can't be merged and Argo CD never sees it). Also scans the app chart for critical misconfigurations |
| **Kyverno** | The cluster, at admission | Anything that reaches the API server, whether through Argo CD, `kubectl` or a tenant's pipeline, if it breaks a policy |

Kyverno policies (`platform/policy`, deployed by Argo CD; all `Enforce`, tenant namespaces only):

| Policy | Rule | Why |
|---|---|---|
| `restrict-image-registries` | Images only from approved registries | No images from wherever a tenant happens to find them |
| `disallow-latest-tag` | Every image has a version tag, and it isn't `:latest` | A rollback or a new node must run the same code |
| `require-workload-standards` | Deployments/StatefulSets have the `app.kubernetes.io/name` label, a readiness probe, and a read-only root filesystem | Monitoring and network policy select on the label; a broken version never gets traffic; a compromised container can't rewrite itself |

Design choices:
- **Kyverno fills the gaps Pod Security leaves.** Pod Security "restricted" already blocks privileged and root containers, so the policies cover what it can't: where images come from, tags, probes, labels.
- **Pod rules cover controllers too.** Kyverno applies the image rules to Deployments, StatefulSets and Jobs as well as pods, so a bad Deployment is refused before it creates a single pod, with a clear error, rather than failing later in a ReplicaSet.
- **Fail closed.** If Kyverno is down, tenant deploys are refused rather than let through unchecked. System namespaces aren't covered, so the platform itself can always recover.
- **Known follow-up.** Kyverno 1.19 warns that `ClusterPolicy` is deprecated in favour of the CEL-based `ValidatingPolicy`. These policies still enforce (the test proves it); migrating them is the next change to this chart.
- **Background scan.** Kyverno also checks what's already running and writes PolicyReports, so a policy added later shows what it would have caught.

Test: `./scripts/policy-test.sh`, as an impersonated tenant developer, dry-runs a compliant Deployment (admitted) and six that each break one rule (`:latest`, no tag, unapproved registry, no readiness probe, writable root, no label), plus a bare pod from an unapproved registry, and checks that the running tenant apps pass every policy in Kyverno's reports.

## Phase 6a: A tenant operator
Phase 3 adds a tenant by editing the `tenants` chart's values. The operator turns that into one object: apply a `Tenant` and it builds the namespace and every guardrail, identical to what the chart makes.

```yaml
apiVersion: platform.bernard.dev/v1alpha1
kind: Tenant
metadata:
  name: tenant-c
spec:
  group: tenant-c-devs
  quota: { cpu: "1", memory: 1Gi, memoryLimit: 2Gi, pods: "10" }
```

| Part | What it does |
|---|---|
| `Tenant` CRD | Cluster-scoped; the name becomes the namespace. Schema defaults for the quota, and a validation rule that names must start with `tenant-`, so a Tenant can never be aimed at `kube-system` or another platform namespace |
| Controller (Go, controller-runtime) | Creates or updates the namespace (Pod Security "restricted"), quota, limits, the four network policies, the developer Role and binding, and the tenant's Argo CD project. Reports a `Ready` condition |
| Ownership | The Tenant owns everything it makes, so a hand edit or delete triggers a reconcile that puts it back, and deleting the Tenant removes the whole namespace through garbage collection |
| Safety | Refuses to take over a namespace it didn't make (`NamespaceTaken`), so a Tenant named `tenant-a` can't touch the chart-made tenant |
| Least privilege | Its ClusterRole covers only the objects it builds; `escalate`/`bind` let it hand out the developer role without holding a wildcard itself |
| Delivery | Distroless, non-root, read-only image. CI runs `go vet`, 6 unit tests against a fake API server, a Trivy scan, then publishes to `ghcr.io` on merge; Argo CD deploys it like everything else |

Composes with the rest of the platform: Kyverno and the monitoring network policy find the new namespace by its `platform.bernard/tenant` label, so a new tenant is covered with no extra setup.

Test: `./scripts/operator-test.sh` onboards `tenant-c` and times it to Ready, checks its RBAC, Pod Security and Kyverno, deletes its quota (and times the repair), raises its quota through the Tenant, tries a Tenant aimed at `tenant-a` (refused), then deletes the Tenant and times the namespace's removal.

## Phase 6b: The same platform on RKE2
"Cloud-agnostic" here means: everything above the cluster lives in Git, so a different Kubernetes distribution runs it unchanged. The test cluster is one RKE2 node (Rancher's distribution, the kind run on-premises and in regulated environments) in the same dev account.

| Layer | EKS | RKE2 |
|---|---|---|
| Cluster | `infra/` (EKS, managed node group, Karpenter) | `rke2/` (one Ubuntu 24.04 EC2 node, RKE2 v1.36.8, same Kubernetes version) |
| Argo CD | Helm, `charts/argocd-values.yaml` | Helm, **the same file** (moved out of `argocd.tf` so the two can't drift) |
| Root app | `06-eks-platform/gitops/apps` on `main` | **The same path and branch** |
| Tenants, policy, operator, apps, monitoring | From Git | **From Git, no chart changes** |
| Adapter | System node group labelled `node-role=system` | RKE2 config gives the node the same label |

What is deliberately different, because it belongs to the infrastructure and not the platform: Karpenter and the EKS add-ons exist only on EKS, and the RKE2 node has **no inbound access at all** (no SSH, no public Kubernetes API). It is reached only through SSM Run Command, which is how the scripts run kubectl and the tests on it. IMDSv2 with a hop limit of 1 keeps pods away from the node's credentials, whose only permission is SSM.

Test: `./scripts/rke2-test.sh` checks that Argo CD on RKE2 follows the same path at `main`'s current commit, with every app Synced and Healthy, the storefront on the same image and the node's copy of the repo unmodified. Then it runs the EKS tests **unchanged** on the node: `tenancy-test.sh`, `policy-test.sh` and `operator-test.sh`.

## Run it
Prerequisites: Terraform ≥ 1.11, AWS CLI v2, `kubectl` (`brew install kubectl`), and a working `lz-dev` profile (from Project 04).

```bash
cd 06-eks-platform/infra
cp example.tfvars terraform.tfvars        # set api_allowed_cidrs to your IP
terraform init -backend-config="bucket=bernard-tfstate-40b007"
cd .. && ./scripts/up.sh                   # apply, then time until healthy
```

Then test Karpenter: `./scripts/scale-test.sh` asks for 5 pods of 1 vCPU each, pinned to Karpenter capacity, times how long until they're all Running on a new node, then scales to zero and times how long until the node is gone.

`up.sh` prints the time from `terraform apply` to a healthy cluster: every node `Ready`, every add-on `ACTIVE`, and a DNS lookup from a pod succeeding (which only works if the CNI, kube-proxy and CoreDNS are all up).

**Tear down after every session:** `./scripts/down.sh`.

## Cost
Roughly **$0.17 per hour** while running in us-east-1: EKS control plane $0.10, NAT gateway ~$0.045 plus its public IP, two Spot t3.medium nodes ~$0.03. A three-hour session is about 50 cents; destroyed, it costs nothing. The org's $25 budget and anomaly alerts (Project 05) still watch the dev account.

## Results
| Measurement | Result |
|---|---|
| First build, `yes` → `Apply complete` (47 resources) | **~15 min** (2026-12-05; timed by hand, see below) |
| Full platform build, `yes` → healthy (cluster, Karpenter, Argo CD, app synced from Git) | **16 min 20 s** (`up.sh`, 2026-12-20) |
| Health after build | 2/2 nodes `Ready` (v1.36.5, AL2023), all add-ons `ACTIVE`, CoreDNS rolled out, in-cluster DNS lookup OK |
| Karpenter scale-out (5 × 1 vCPU pods → all Running) | **37 s**: 2 Spot nodes launched in 2 AZs (c8i-flex.xlarge in us-east-1a, c6a.xlarge in us-east-1b), price-picked by Karpenter |
| Karpenter scale-in (pods gone → nodes terminated) | **127 s** (the 1-minute `consolidateAfter` wait + drain and terminate) |
| GitOps: hand edit (scaled to 0 + page rewritten with `kubectl`) | **Reverted by Argo CD self-heal in 12 s**: 2/2 replicas back, page back to what Git says |
| GitOps: merge → change live (PR #63, storefront 1.0.0 → 1.1.0) | **1 min 42 s** from the merge (17:31:35 UTC) to Argo CD's sync finishing (17:33:17 UTC); no `kubectl`, no pipeline credentials to the cluster |
| Tenancy: guardrail checks (`tenancy-test.sh`) | **12/12 pass** (2026-12-29): 6 RBAC checks as an impersonated tenant developer; tenant-a → tenant-b blocked (timed out after 7 s) and → internet blocked, own app reachable; 950m-CPU pod refused (`exceeded quota … used: requests.cpu=110m, limited: requests.cpu=1`); privileged pod refused by Pod Security; cross-tenant Argo CD app refused |
| Observability: failure test (`observe-test.sh`) | 2026-12-30 00:05 UTC, storefront scaled to 0: `TenantAppDown` firing in Prometheus at **+82 s** (1-min rule, 15 s probes), in Alertmanager at **+84 s**; `TenantAppErrorBudgetBurnFast` page at **+113 s**. Argo CD unpaused → app ready in 2 s, alert resolved in **25 s** |
| Full build with monitoring, `yes` → healthy | **21 min 31 s** (`up.sh`, 2026-12-29; monitoring adds about 5 min) |
| Policy: admission checks (`policy-test.sh`) | **10/10 pass** (2026-12-31): compliant Deployment admitted; `:latest`, no tag, unapproved registry, no readiness probe, writable root and missing label all refused by the named policy; a bare pod from an unapproved registry refused; Kyverno background scan: tenant-a 15/15 and tenant-b 15/15 passed. `tenancy-test.sh` still 12/12 with Kyverno in place |
| Full build with monitoring and policy, `yes` → healthy | **23 min 59 s** (`up.sh`, 2026-12-31) |
| Policy: CI fails on a critical CVE | **Caught a real one on its first run** (PR #73, 2026-12-30): the storefront's own image `nginxinc/nginx-unprivileged:1.28-alpine` had 111 HIGH/CRITICAL CVEs, **9 CRITICAL with fixes**, and the check failed. Moved to `nginx/nginx-unprivileged:1.30.9-alpine`: 0 CRITICAL, check green |
| Operator: unit tests (CI) | **6/6 pass** (create with every guardrail, repair a deleted quota, follow a quota change, refuse a namespace it doesn't own, report a bad quota, work without Argo CD); image 0 CRITICAL |
| Operator: live test (`operator-test.sh`) | **11/11 pass** (2026-12-31): one `Tenant` → namespace and all 10 guardrail objects, **Ready in 5 s**; new tenant isolated (RBAC both ways, Pod Security, Kyverno found it by label); hand-deleted quota **put back in 3 s**; quota change followed; Tenant aimed at `tenant-a` refused with its RBAC untouched; Tenant deleted → namespace and Argo CD project **gone in 13 s** |
| Full build incl. operator, `yes` → healthy | **18 min 38 s** (`up.sh`, 2026-12-31; apply 14 min 51 s) |
| RKE2: same platform (`rke2-test.sh`) | _pending_ |
| Long-lived credentials | 0 (assumed role, instance role, Pod Identity, SSM) |

## What broke, and the fix
- **kubectl timed out against a healthy cluster.** The errors showed kubectl dialing an IPv6 address (`2607:7700:…`) for an IPv4-only EKS endpoint: the home network reaches IPv4 sites through NAT64, so traffic left from a carrier IPv4 pool, not the `/32` that `checkip` reported, and the endpoint's CIDR allow-list dropped it. IPv6 CIDRs can't be added to an IPv4 cluster's allow-list, so the fix was `api_allowed_cidrs = ["0.0.0.0/0"]`, with IAM auth plus access entries still gating every request. Lesson: check the path a client actually takes before locking down by source IP.
- **Subnet tags flip-flopped on every apply.** The Kubernetes subnet tags were separate `aws_ec2_tag` resources while the shared module's `aws_subnet` owned the full tag map, so each apply removed what the other added. Fixed by giving `modules/network` per-tier tag inputs and dropping the tag resources with `removed { lifecycle { destroy = false } }` (no tag is deleted on the way).
- **The `up.sh` timer counted time spent reading the plan.** It now plans to a file, asks for approval, and starts the clock only after `yes`.
- **Karpenter's Helm install failed with "the server has asked for the client to provide credentials".** The Helm provider used a token from `aws_eks_cluster_auth`, which is created at plan time and lasts 15 minutes; a fresh cluster takes about 15 minutes, so the token had expired when Helm ran. The provider now runs `aws eks get-token` at connect time (exec auth) for the same admin role.
- **The GitOps page check said "connection refused" while the app was Healthy.** busybox `wget` in the pod resolved `localhost` to `::1`, and nginx-unprivileged listens on IPv4 only (its entrypoint can't add the IPv6 listener on a read-only root filesystem), while the readiness probes hit the pod IP over IPv4. The test now uses `127.0.0.1`.
- **Teardown hung on Karpenter's EC2NodeClass.** `terraform destroy` ran the Helm uninstall in parallel with the rest of the teardown; Karpenter's calls to EC2 and SQS started timing out, so its finalizer couldn't delete the instance profile it had created and the uninstall hit Helm's 5-minute limit. Recovered by clearing the finalizer, deleting the profile by hand, and re-running destroy. Fixed by having `down.sh` delete the EC2NodeClass while everything is still up, and by making the Karpenter release depend explicitly on the network, add-ons, queue and IAM so it is always removed first.
- **The quota never existed, and the tests caught it.** The first tenancy run passed 10 of 12: a 950m-CPU pod was admitted in `tenant-a`. Argo CD showed the `tenants` app Healthy, but both ResourceQuotas were OutOfSync: `services.loadbalancer` isn't a quota resource (the real one is `services.loadbalancers`), so the API server rejected the object while everything else in the chart applied. Fixed the key, and `up.sh` now waits for every app to be Synced as well as Healthy. The other failure was the test itself: Argo CD did refuse the cross-tenant app, but with "do not match any of the allowed destinations", which the check didn't look for.
- **A flaky home connection turned one teardown into an afternoon.** The Mac's Wi-Fi dropped (and the laptop slept) mid-`destroy` several times. Each time Terraform saved its progress to `errored.tfstate` and left the S3 state lock held; recovery was `terraform force-unlock` with the lock's ID, `terraform state push errored.tfstate`, then destroy again. The interrupted teardown also stranded a VPC CNI network interface (`aws-K8S-i-…`, status `available`) and the EKS cluster security group, which blocked the subnet and VPC deletes. Fixes: both scripts now re-run themselves under `caffeinate` so the Mac can't sleep, and `down.sh` deletes detached interfaces and the EKS security group in the cluster's VPC, then retries the destroy once.
- **The first dashboard said the error budget was -2,252% gone.** The "error budget left" panel compared the failures in a 30-minute window with the budget *rate*, so the few failed probes while the apps came up looked like a blown month. Fixed by scaling to the real 30-day budget (failed share × range ÷ 30 days ÷ 0.5%), so one minute of outage reads as about 0.5% of the budget spent.
- **The new CVE gate failed our own app first.** Trivy's first run found 9 fixable CRITICAL vulnerabilities in the storefront image. Two causes: `1.28-alpine` was past NGINX's stable line, and the image had moved from `nginxinc/` to `nginx/`, so the old name had stopped getting rebuilds. The app had been running it since Phase 2. Fixed by pinning the current stable build (`1.30.9-alpine`, full version so it only changes through a scanned PR), and the Kyverno registry list now names `nginx/`.
- **A dropped connection mid-install orphaned a Helm release.** Wi-Fi dropped four times in one evening; one drop landed while Terraform was installing Argo CD. The release existed in the cluster but not in Terraform's state, so the retry failed with "cannot re-use a name that is still in use". Recovery: delete Helm's record of it (`kubectl -n argocd delete secret -l owner=helm,name=argocd`); the next apply installs again and takes over the resources already there.
- **The policy test under-counted its own passes.** It printed 10 PASS lines, then "4 passed": six checks were called at the end of a pipe (`deployment … | expect_refused`), and in bash that runs in a subshell, so their counts were thrown away. No check was wrong, only the total. Fixed by feeding them with `< <(…)` instead of a pipe.
- **The cluster ran for ~25 h** between sessions (≈ $4) because a credential expiry stopped the run before teardown. Rule now: `./scripts/down.sh` at the end of every session, even a failed one.

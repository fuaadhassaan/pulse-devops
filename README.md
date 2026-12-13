# pulse-devops

A small Node.js web service, **pulse**, taken from source code to a production-ready, observable and securely deployed state:
container → CI/CD with security gates → AWS infrastructure as code → Kubernetes → metrics, logs, dashboards and alerts → server automation.

**Project website:** https://fuaadhassaan.github.io/pulse-devops/

The aim was not only to make each part work but to **prove** that it works. Each claim below points to the CI run or file that shows it.

| Claim | Proof |
|---|---|
| Image: 54 MB compressed, 0 CRITICAL CVEs, non-root, amd64 + arm64, signed | [Release workflow](https://github.com/fuaadhassaan/pulse-devops/actions/workflows/release.yml), [`cosign verify`](#verify-a-published-image) |
| Zero-downtime rolling update **and** `kubectl rollout undo`: **0 failed requests out of 8,912** | [Transcript](docs/evidence/k8s-rollout-demo.txt), [workflow](https://github.com/fuaadhassaan/pulse-devops/actions/workflows/k8s-demo.yml) |
| The observability stack starts, scrapes, ingests logs, and **the error-rate alert fires** on an injected incident | [Observability e2e](https://github.com/fuaadhassaan/pulse-devops/actions/workflows/observability-e2e.yml), [screenshots](#dashboards) |
| Alert rules fire, and stay quiet, exactly as intended | [promtool unit tests](observability/prometheus/tests/alerts.test.yml) |
| Health script: exit codes, JSON, rotation, webhook | [20 behaviour tests](scripts/tests/test_system_health.sh) |
| Terraform passes fmt, validate, tflint and a Trivy IaC scan | [CI workflow](https://github.com/fuaadhassaan/pulse-devops/actions/workflows/ci.yml) · AWS run: [Step 3](#evidence-of-a-real-apply-and-deploy) |

---

## Contents

1. [Quick start](#quick-start)
2. [Architecture](#architecture)
3. [Repository layout](#repository-layout)
4. [Step 1: Application and container](#step-1-application-and-container)
5. [Step 2: CI/CD](#step-2-cicd-github-actions)
6. [Step 3: Terraform on AWS](#step-3-infrastructure-as-code-terraform)
7. [Step 4: Kubernetes](#step-4-kubernetes)
8. [Step 5: Observability](#step-5-observability)
9. [Step 6: System health script](#step-6-system-health-script)
10. [Design decisions](#design-decisions)
11. [Deployment and rollback strategy](#deployment-and-rollback-strategy)
12. [Security considerations](#security-considerations)
13. [AWS cost estimate](#aws-cost-estimate)
14. [What I would improve with more time](#what-i-would-improve-with-more-time)
15. [Use of AI tools](#use-of-ai-tools)

---

## Quick start

**Prerequisites:** Docker Engine 24+ with Compose v2.24+ (Docker Desktop on macOS/Windows works), `git`, `curl`.
Optional, per section: Node.js 24 (tests), Terraform ≥ 1.10 and the AWS CLI (Step 3), k3d + kubectl (Step 4).

```bash
git clone https://github.com/fuaadhassaan/pulse-devops.git && cd pulse-devops
cp .env.example .env
# edit .env: set GRAFANA_ADMIN_PASSWORD (required) and optionally CHAOS_TOKEN
docker compose up -d --build --wait          # app + full observability stack
docker compose --profile demo up -d          # optional: steady synthetic traffic
```

| What | Where |
|---|---|
| The app | <http://localhost:8080> · `/health` · `/metrics` |
| Grafana | <http://localhost:3000>, user `admin` (or `GRAFANA_ADMIN_USER`), password from `.env` |
| Dashboards | Grafana → Dashboards → **Pulse** folder: *Application* (also the home page), *Host*, *Containers* |
| Alert rules | Grafana → Alerting → Alert rules (data source: Prometheus) |

```bash
curl -s localhost:8080/ | jq
# {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0-local"}
```

Only the app (8080) and Grafana (3000) are published on the host. Prometheus, Loki, Alloy, Alertmanager, Node Exporter and cAdvisor sit on an `internal: true` network with no host ports; reach them through Grafana → Explore, or e.g. `docker compose exec prometheus wget -qO- localhost:9090/api/v1/targets`.

Stop with `docker compose --profile demo down` (add `-v` to delete stored metrics and logs). The `Makefile` wraps the common commands: `make help`.

---

## Architecture

### Code to production

```mermaid
flowchart LR
  dev[Developer] -->|feature branch + PR| pr

  subgraph pr[Pull request: ci.yml]
    direction TB
    l[ESLint · hadolint · shellcheck · actionlint]
    t[Unit tests + 80% coverage floor]
    b[Build image with GHA layer cache]
    s[Trivy: fail on CRITICAL]
    sm[Container smoke test]
    iac[terraform validate · tflint · Trivy IaC<br/>kubeconform · helm lint · promtool]
    l --> t --> b --> s --> sm
  end

  pr -->|merge to main| rel

  subgraph rel[Release: release.yml]
    direction TB
    g[Same gates again] --> mb[Buildx linux/amd64 + linux/arm64]
    mb --> push[Push to GHCR<br/>sha-abc1234 · 1.0.0 · 1.0 · main]
    push --> rs[Re-scan the pushed digest]
    rs --> sign[Cosign keyless signature<br/>SBOM + SLSA provenance]
  end

  push --> ghcr[(GHCR)]
  sign --> dep

  subgraph dep[Deploy: deploy.yml, per environment]
    direction TB
    oidc[GitHub OIDC → IAM role<br/>no stored AWS keys] --> ssm[SSM Run Command<br/>/opt/pulse/deploy.sh image]
    ssm --> hh{Health check on the host}
    hh -->|unhealthy| rb1[deploy.sh rolls itself back]
    hh -->|healthy| smoke{External smoke test<br/>/health + version}
    smoke -->|fail| rb2[deploy.sh rollback]
    smoke -->|pass| done[Done]
  end

  dep -->|staging, then production<br/>after a required approval| ec2

  subgraph aws[AWS, provisioned by Terraform]
    ec2[EC2 Amazon Linux 2023<br/>Docker, IMDSv2, no SSH] -->|awslogs driver| cw[(CloudWatch Logs<br/>retention per environment)]
    ghcr -.->|docker pull| ec2
  end
```

### Kubernetes (local k3d)

```mermaid
flowchart LR
  u[Client] -->|pulse.localhost:8081| tr[Traefik Ingress]
  tr --> svc[Service pulse :80]
  svc --> p1[Pod] & p2[Pod]
  hpa[HPA: CPU 70%, 2-6 pods] -.scales.-> dep[Deployment<br/>maxSurge 1 · maxUnavailable 0]
  dep --> p1 & p2
  cm[ConfigMap] --> p1 & p2
  sec[Secret from git-ignored secret.env<br/>Kustomize secretGenerator] --> p1 & p2
  pdb[PDB minAvailable 1] -.protects.-> p1 & p2
  np[NetworkPolicy: 8080 in, DNS out] -.guards.-> p1 & p2
```

### Observability: how metrics and logs reach Grafana

```mermaid
flowchart LR
  subgraph host[Docker host]
    app[pulse app<br/>/metrics + JSON logs on stdout]
    ne[Node Exporter<br/>host CPU, memory, disk, network]
    ca[cAdvisor<br/>per-container CPU, memory, limits]
    dock[(Docker engine<br/>container logs)]
  end
  app -->|stdout| dock
  prom[Prometheus<br/>15d / 2GB retention<br/>7 alert rules] -->|scrape every 15s| app & ne & ca
  alloy[Grafana Alloy<br/>Docker discovery + JSON parsing] -->|read logs via Docker API| dock
  alloy -->|push| loki[Loki<br/>7d retention]
  prom -->|alerts| am[Alertmanager] -->|webhook| discord[Discord]
  graf[Grafana<br/>data sources + dashboards as code] -->|PromQL| prom
  graf -->|LogQL| loki
  user[Engineer] -->|:3000 only| graf
```

---

## Repository layout

```
app/                     Node.js service (src/, test/, package.json)
Dockerfile, .dockerignore
docker-compose.yml       app + observability stack (profile "demo" adds traffic)
.github/workflows/
  ci.yml                 PR gates (also called by release.yml)
  release.yml            main: multi-arch build, push, scan, sign, deploy
  deploy.yml             SSM deploy + smoke test + rollback (reusable or manual)
  k8s-demo.yml           rolling update + rollback proof on k3d
  observability-e2e.yml  full-stack proof + dashboard screenshots
infra/terraform/
  bootstrap/             state bucket + GitHub OIDC provider (run once)
  modules/app_host/      EC2, security group, IAM, CloudWatch, user data, deploy.sh
  environments/          staging/production tfvars and backend configs
k8s/
  base/                  Deployment, Service, Ingress, HPA, PDB, NetworkPolicy, ...
  overlays/local/        k3d overlay (image, config, Secret generator)
  demo/rollout-demo.sh   zero-downtime update + rollback demo
helm/pulse/              Helm chart + values-staging.yaml / values-production.yaml
observability/           prometheus/, alertmanager/, loki/, alloy/, grafana/
scripts/                 system_health.sh, its tests, systemd units, cron entry
docs/                    screenshots and evidence transcripts
```

---

## Step 1: Application and container

### The service

[`app/src`](app/src) is a plain `node:http` server (Node.js 24) with one runtime dependency, `prom-client`.

| Endpoint | Behaviour |
|---|---|
| `GET /` | `{"message":"Hello from DevOps Task!","status":"running","version":"<APP_VERSION>"}` |
| `GET /health` | `200 {"status":"ok",...}`. Turns **`503 shutting_down` once SIGTERM arrives**, so load balancers and Kubernetes stop sending traffic while requests drain |
| `GET /metrics` | Prometheus format: `http_requests_total{method,route,status}`, `http_request_errors_total` (5xx), `http_request_duration_seconds` histogram, `http_requests_in_flight`, `app_build_info{version}`, Node.js runtime metrics |
| `POST /chaos` | Token-protected fault injection (`{"errorRate":0.4,"latencyMs":120}`). Returns 404 unless `CHAOS_TOKEN` is set. Used to rehearse the incident runbook and to prove the alerts fire |

- **Configuration from the environment:** `PORT`, `LOG_LEVEL` (debug/info/warn/error), `APP_ENV`, `APP_VERSION`, `SHUTDOWN_TIMEOUT_MS`, `CHAOS_TOKEN`. Values are validated at startup; a bad value exits with code 78 (`EX_CONFIG`) instead of half-working.
- **Structured logs:** one JSON object per line on stdout (`ts, level, msg, service, env, version, method, path, status, duration_ms`). Health and metrics requests log at `debug` so probes do not drown real traffic.
- **Bounded metric labels:** `route` is the matched route or `unmatched`, so a scanner hitting `/wp-admin`, `/.env`, ... cannot create new time series.
- **Graceful shutdown:** on SIGTERM `/health` returns 503, the server stops accepting connections, in-flight requests finish, idle keep-alive sockets close, and the process exits 0 (forced after `SHUTDOWN_TIMEOUT_MS`).

### Tests

```bash
cd app && npm ci
npm run lint
npm test                 # 19 tests with node:test, no extra framework
npm run test:coverage    # fails under 80% line coverage; writes lcov.info
```

They cover each endpoint's contract, metric names and labels, the 404 label collapse, chaos authentication and validation, a slow request that still completes during shutdown, and the real entrypoint exiting 0 on SIGTERM and 78 on bad configuration. Line coverage in CI is **98.9%**.

### The image

[`Dockerfile`](Dockerfile), two stages:

| | Choice | Why |
|---|---|---|
| Build stage | `node:24.24.0-trixie-slim@sha256:…` | Same libc (glibc, Debian 13) as the runtime; `npm ci --omit=dev --ignore-scripts` |
| Runtime | `gcr.io/distroless/nodejs24-debian13:nonroot@sha256:…` | No shell, no package manager, 14 OS packages: little for an attacker to use |
| Pinning | Both by multi-arch **index digest** | Reproducible; a re-pushed upstream tag cannot change what ships. Dependabot proposes digest bumps |
| User | `USER 65532:65532` (numeric) | Kubernetes `runAsNonRoot` can verify it without reading `/etc/passwd` |
| Files | Owned by root, read-only to the app user | The process cannot modify its own code, so a read-only root filesystem costs nothing |
| Health | `HEALTHCHECK CMD ["/nodejs/bin/node","src/healthcheck.js"]` | Distroless has no curl; a 10-line Node script checks `/health` |
| Labels | Full OCI set (`version`, `revision`, `created`, `source`, ...) | A running container can be traced back to its commit |
| Context | Allow-list `.dockerignore` (`*`, then `!app/src/` ...) | `.env`, `.git`, Terraform state and tests can never reach a layer |
| Cross-arch | `deps` stage runs on `$BUILDPLATFORM` | No QEMU emulation for `npm ci`; safe because every dependency is pure JavaScript |

**Final image size: 54 MB compressed (what `docker pull` downloads) and 158 MB uncompressed**, the same on amd64 and arm64. The app's own layers are about 1.2 MB; the rest is the Node.js runtime and the distroless base. Trivy finds **0 vulnerabilities** in its OS packages and dependencies at the time of writing.

### Compose

`docker compose up app` runs only the service on port 8080, with a health check, `restart: unless-stopped`, CPU/memory limits and reservations, a read-only root filesystem, all capabilities dropped, `no-new-privileges` and rotated `json-file` logs. `docker compose up` with no service name also starts the observability stack.

---

## Step 2: CI/CD (GitHub Actions)

### On every pull request: [`ci.yml`](.github/workflows/ci.yml)

| Job | What it enforces |
|---|---|
| App | ESLint, unit tests, a **coverage floor of 80%** (coverage table in the job summary, lcov artifact), `npm audit` of production dependencies |
| Version bump | If the image would change (source, Dockerfile, *production* dependency tree), `app/package.json` must carry a higher semver. Dev-only updates are exempt |
| Lint | **hadolint**, **shellcheck** on every tracked `*.sh`, **actionlint** on the workflows |
| Image | Build with the GitHub Actions layer cache → **Trivy fails the build on any CRITICAL vulnerability** (the full report goes to the Security tab as SARIF) → smoke test: HEALTHCHECK becomes `healthy`, `/` and `/metrics` answer, UID is 65532, exit code is 0 after SIGTERM |
| Terraform | `fmt -check`, `validate` for both stacks, **tflint** with the AWS ruleset, **Trivy IaC scan** (HIGH/CRITICAL) |
| Kubernetes | Kustomize output and both Helm values files validated with **kubeconform -strict**, `helm lint --strict`, Trivy scan of the rendered manifests |
| Observability | `promtool check config`, **`promtool test rules`**, `amtool check-config`, `loki -verify-config`, `alloy fmt`, dashboard JSON checks, `docker compose config` |
| Health script | 20 behaviour tests on Ubuntu |

Two more PR workflows run when their area changes: the [Kubernetes rollout demo](.github/workflows/k8s-demo.yml) and the [observability end-to-end test](.github/workflows/observability-e2e.yml).

### On push to `main`: [`release.yml`](.github/workflows/release.yml)

1. Re-run every gate (it calls `ci.yml`).
2. **Multi-arch build** (`linux/amd64`, `linux/arm64`) with Buildx and the GitHub Actions cache (`type=gha`, shared with PR builds).
3. **Tags:** `sha-<7 chars>` (the exact commit, used by deploys), `X.Y.Z` and `X.Y` from `app/package.json`, and `main` (a moving pointer, never deployed by name). There is **no `latest`**. An existing `X.Y.Z` is never overwritten: the job fails and asks for a version bump.
4. **Push to GHCR** with the job's own `GITHUB_TOKEN` (no personal token).
5. Re-scan the pushed digest, **sign it with Cosign (keyless)**, attach **SBOM (SPDX) and SLSA provenance** attestations, and upload the SBOM as an artifact.
6. **Deploy to staging** with [`deploy.yml`](.github/workflows/deploy.yml), then to **production** behind a GitHub Environment that requires a reviewer.

Releases only trigger when something that ends up in the image changes; documentation and infrastructure commits do not rebuild or redeploy. `deploy.yml` can also be run by hand to redeploy or roll back to any tag.

#### Verify a published image

```bash
cosign verify ghcr.io/fuaadhassaan/pulse:1.0.0 \
  --certificate-identity-regexp '^https://github.com/fuaadhassaan/pulse-devops/' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
docker buildx imagetools inspect ghcr.io/fuaadhassaan/pulse:1.0.0   # amd64 + arm64 + attestations
```

### Secrets and variables

**No repository secrets are needed.** GHCR uses the built-in `GITHUB_TOKEN`, and AWS uses OIDC.

| Name | Type | Where | Purpose |
|---|---|---|---|
| `GITHUB_TOKEN` | automatic | — | Push to GHCR (`packages: write` only in the build job) |
| `AWS_REGION` | repository variable | Settings → Secrets and variables → Actions → Variables | Region of the EC2 hosts (default `ap-southeast-1`) |
| `STAGING_DEPLOY_ROLE_ARN` | repository variable | same | Terraform output `deploy_role_arn` of the staging stack. Not a secret: it is useless without a GitHub OIDC token for this repository and environment |
| `PRODUCTION_DEPLOY_ROLE_ARN` | repository variable | same | The same, for production |
| `staging`, `production` | environments | Settings → Environments | The IAM trust policy only accepts tokens issued for these environments; `production` requires a reviewer |

If the role variables are not set, the deploy jobs are skipped and a release still builds, scans, signs and pushes.

Every third-party action is **pinned to a full commit SHA**, with the version in a comment. In 2026 the tags of a widely used security-scanner action were force-pushed to malicious code; SHA pinning is the defence against exactly that. Workflow tokens are read-only by default and widened per job.

---

## Step 3: Infrastructure as Code (Terraform)

```
infra/terraform/
├── bootstrap/         S3 state bucket + GitHub OIDC provider (once per account, local state)
├── main.tf            module "app_host" + the per-environment GitHub deploy role
├── modules/app_host/  VPC lookup, security group, EC2, IAM, CloudWatch, user data
└── environments/      staging.tfvars, production.tfvars, *.s3.tfbackend
```

| Requirement | How |
|---|---|
| EC2 in a VPC, only required ports | Default VPC. The security group allows **only TCP 80 in**. No port 22: shell access is `aws ssm start-session`. Egress is limited to 80/443 |
| Least-privilege instance profile | `AmazonSSMManagedInstanceCore` plus `logs:CreateLogStream/PutLogEvents/DescribeLogStreams` on **its own log group only**. No registry permissions, because images come from public GHCR. No static keys anywhere |
| Bootstrap | User data installs Docker, writes `/opt/pulse/deploy.sh`, installs `system_health.sh` with its systemd timer, and starts the app |
| Logs to CloudWatch | Docker `awslogs` driver → `/pulse/<env>/app`, retention 7 days (staging) / 30 days (production) |
| Remote state with locking | S3 backend with **`use_lockfile = true`**: S3-native locking (Terraform ≥ 1.10), no DynamoDB table. The bucket is versioned, encrypted, private and TLS-only |
| Staging and production | One codebase; `-var-file=environments/<env>.tfvars` and a separate state key per environment |

Hardening beyond the brief: IMDSv2 required with a **hop limit of 1** (containers cannot reach the instance's credentials), an encrypted gp3 root volume, the AMI taken from AWS's public SSM parameter (no hard-coded IDs), and `user_data_replace_on_change` (a changed bootstrap script gives a new instance, never a half-updated one).

The GitHub deploy role trusts only `repo:fuaadhassaan/pulse-devops:environment:<env>`, and may only `ssm:SendCommand` to that environment's instance with the `AWS-RunShellScript` document.

### Run it

```bash
aws configure                                   # an admin profile for the one-time setup
cd infra/terraform

# 1. once per account: state bucket + OIDC provider
terraform -chdir=bootstrap init && terraform -chdir=bootstrap apply
#    copy the printed bucket name into environments/*.s3.tfbackend

# 2. one environment
terraform init -backend-config=environments/staging.s3.tfbackend
terraform plan  -var-file=environments/staging.tfvars -out=staging.tfplan
terraform apply staging.tfplan
terraform output                                # app_url, deploy_role_arn, ssm_session_command

# 3. connect CI: repository variables STAGING_DEPLOY_ROLE_ARN (= deploy_role_arn) and AWS_REGION

# 4. clean up
terraform destroy -var-file=environments/staging.tfvars
```

For production, run `terraform init -reconfigure -backend-config=environments/production.s3.tfbackend` and use `production.tfvars`.

### Evidence of a real apply and deploy

The `terraform plan`/`apply` output, the deploy workflow run, the CloudWatch log stream and the `destroy` output are collected in [docs/evidence/aws/](docs/evidence/aws/).

---

## Step 4: Kubernetes

Plain YAML with Kustomize: [`k8s/base`](k8s/base) plus the [`k8s/overlays/local`](k8s/overlays/local) overlay for k3d. I chose k3d because it ships an ingress controller (Traefik) and metrics-server (needed by the HPA) out of the box.

| Requirement | Implementation |
|---|---|
| Deployment, ≥ 2 replicas, rolling update | `replicas: 2`, `maxSurge: 1`, **`maxUnavailable: 0`**, `minReadySeconds: 5`, `revisionHistoryLimit: 5`, `progressDeadlineSeconds: 120` |
| Probes on `/health` | Readiness every 5s (2 failures take the pod out of rotation); liveness is more tolerant (10s delay, 3 failures) so a slow moment does not turn into a restart loop |
| Requests and limits | 50m CPU / 64Mi requested, 500m / 256Mi limit |
| Service + Ingress | ClusterIP Service; Ingress for `pulse.localhost` on Traefik. Without an ingress controller: `kubectl -n pulse port-forward svc/pulse 8080:80` |
| ConfigMap + Secret | A ConfigMap for settings. The Secret is generated by Kustomize's `secretGenerator` from **`secret.env`, which is git-ignored**; only `secret.env.example` is committed. The hash suffix on the Secret's name means changing a value rolls the pods |
| securityContext | `runAsNonRoot`, UID/GID 65532, **`readOnlyRootFilesystem: true`** (an in-memory `emptyDir` on `/tmp`), no privilege escalation, all capabilities dropped, `RuntimeDefault` seccomp. The namespace enforces Pod Security **`restricted`** |
| HPA | CPU at 70% of the request, 2–6 pods; scales up by 2 pods/minute, scales down after 5 stable minutes |
| Extras | PodDisruptionBudget (`minAvailable: 1`), NetworkPolicy (only 8080 in, only DNS out), a ServiceAccount with no token, topology spread |

Why there is no downtime: a new pod gets traffic only after its readiness probe passes; no old pod is removed before a new one is available (`maxUnavailable: 0`); a terminating pod keeps serving during a 5-second `preStop` sleep while its endpoint is removed from Traefik; then SIGTERM makes the app drain in-flight requests.

### Run it

```bash
k3d cluster create pulse --agents 2 --port "8081:80@loadbalancer" --wait
docker build --build-arg APP_VERSION=1.0.0 -t pulse:1.0.0 .
k3d image import pulse:1.0.0 -c pulse
cp k8s/overlays/local/secret.env.example k8s/overlays/local/secret.env   # set a real value
kubectl apply -k k8s/overlays/local
kubectl -n pulse rollout status deploy/pulse
curl -H 'Host: pulse.localhost' http://localhost:8081/
```

Or the whole demo in one command: `bash k8s/demo/rollout-demo.sh` (needs Docker, k3d and kubectl).

### Zero-downtime update and rollback: commands and output

[`rollout-demo.sh`](k8s/demo/rollout-demo.sh) sends requests through the ingress **continuously** while the image changes and counts every response that is not 200. From the [CI run transcript](docs/evidence/k8s-rollout-demo.txt) (repeated "Waiting" lines shortened):

```text
==== Rolling update 1.0.0 -> 1.1.0 under load ====
$ kubectl -n pulse set image deployment/pulse pulse=pulse:1.1.0
deployment.apps/pulse image updated
$ kubectl -n pulse rollout status deployment/pulse --timeout=180s
Waiting for deployment "pulse" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "pulse" rollout to finish: 1 old replicas are pending termination...
deployment "pulse" successfully rolled out
requests during rollout: 4281, non-200 responses: 0
ingress serves version: 1.1.0
$ kubectl -n pulse rollout history deployment/pulse
REVISION  CHANGE-CAUSE
1         deploy 1.0.0
2         update to 1.1.0

==== Rollback with kubectl rollout undo under load ====
$ kubectl -n pulse rollout undo deployment/pulse
deployment.apps/pulse rolled back
$ kubectl -n pulse rollout status deployment/pulse --timeout=180s
Waiting for deployment "pulse" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "pulse" rollout to finish: 1 old replicas are pending termination...
deployment "pulse" successfully rolled out
requests during rollout: 4631, non-200 responses: 0
ingress serves version: 1.0.0
$ kubectl -n pulse rollout history deployment/pulse
REVISION  CHANGE-CAUSE
2         update to 1.1.0
3         deploy 1.0.0
```

`rollout undo` re-creates revision 1 as revision 3. kubectl also warns that the Deployment was created with `kubectl apply`: after an undo, the files in Git no longer match the cluster, so in a GitOps setup the rollback is a revert commit instead.

### Helm chart (bonus)

[`helm/pulse`](helm/pulse) renders the same hardened resources with [`values-staging.yaml`](helm/pulse/values-staging.yaml) and [`values-production.yaml`](helm/pulse/values-production.yaml): replicas, resources, HPA bounds, PDB, AWS Load Balancer Controller ingress annotations, an IRSA annotation on the ServiceAccount, `existingSecret` for External Secrets, and the image by tag or digest.

```bash
helm upgrade --install pulse helm/pulse -n pulse --create-namespace \
  -f helm/pulse/values-staging.yaml --set image.tag=sha-abc1234
```

### What changes for production on EKS

| Concern | Local (this repo) | EKS production |
|---|---|---|
| Ingress | Traefik in k3d | **AWS Load Balancer Controller** → ALB with an ACM certificate, HTTPS only, WAF; `target-type: ip` so the ALB health-checks pods directly |
| Secrets | Kustomize generator from a git-ignored file | **External Secrets Operator** syncing from **AWS Secrets Manager** with rotation; etcd envelope encryption with KMS |
| Pod identity | ServiceAccount without a token | **IAM roles for service accounts** (IRSA) or EKS Pod Identity: one IAM role per ServiceAccount, no node-wide credentials |
| Node scaling | Fixed k3d nodes | **Karpenter** (or Cluster Autoscaler) next to the HPA; Spot for stateless pods with on-demand fallback |
| Availability | One machine | Nodes across 3 AZs, topology spread by zone (already in the Helm chart), PDB `minAvailable: 2` |
| Images | `k3d image import` | Pull by digest from ECR or GHCR; an admission policy (Kyverno) requiring a valid Cosign signature |
| Delivery | `kubectl apply` | **Argo CD** (GitOps) applying the Helm chart per environment; Argo Rollouts for canaries |
| Observability | — | kube-prometheus-stack or Amazon Managed Prometheus/Grafana; Loki or CloudWatch Container Insights |
| Network | NetworkPolicy | VPC CNI network policies or Cilium, security groups for pods where needed, private API endpoint |

---

## Step 5: Observability

Everything is in [`observability/`](observability) and [`docker-compose.yml`](docker-compose.yml). Every image is pinned: `prom/prometheus:v3.17.0`, `grafana/grafana:13.3.3`, `grafana/loki:3.7.11`, `grafana/alloy:v1.22.1`, `prom/node-exporter:v1.13.1`, `gcr.io/cadvisor/cadvisor:v0.55.1`, `prom/alertmanager:v0.35.1`.

### Metrics

[`prometheus.yml`](observability/prometheus/prometheus.yml) scrapes the app (`job="pulse"`), Node Exporter (`node`), cAdvisor (`cadvisor`) and the stack itself every 15 seconds. cAdvisor's compose-service label is renamed to `service`, and cgroup-only series are dropped. **Retention: 15 days or 2 GB**, whichever comes first (`--storage.tsdb.retention.time` and `.size`).

### Logs

[Grafana Alloy](observability/alloy/config.alloy) uses Docker service discovery (`discovery.docker`) to find **every container**, tails their logs through the Docker API and pushes them to Loki. For the app it parses the JSON line, uses the app's own timestamp, and places each field according to its cardinality:

| Field | Stored as | Why |
|---|---|---|
| `container`, `service`, `compose_project`, `stream` | label | small, fixed sets; how you choose *which* logs to read |
| `level` | label | 4 values (Alloy lowercases other components' levels so `INFO` and `info` do not split); the most common filter |
| `path`, `method`, `status` | **structured metadata** | filterable (`{service="app"} \| path="/"`) without creating streams. `path` is bounded by the app, but as a label it would still multiply streams by routes × levels |
| `duration_ms`, `user_agent`, `msg`, error stack | log line only | unbounded; parsed at query time with `\| json` |

Loki keeps logs for **7 days** (`retention_period: 168h`, enforced by the compactor) and caps the number of labels per stream as a guard rail. The e2e test asserts that `level` only ever holds `debug`, `info`, `warn` or `error`.

### Dashboards

Data sources (Prometheus, Loki, Alertmanager) and dashboards are **provisioned from files** ([`grafana/provisioning`](observability/grafana/provisioning), [`grafana/dashboards`](observability/grafana/dashboards)) and are read-only in the UI. The screenshots were taken by the [e2e workflow](.github/workflows/observability-e2e.yml) six minutes into an injected incident (`/chaos` failing 40% of requests).

**Application:** request rate, 5xx error rate, p50/p95/p99 latency, and the **Loki logs panel right beside the error rate**.

![Application dashboard](docs/screenshots/dashboard-application.png)

**Host** (Node Exporter): CPU by mode, memory, disk per mount point, disk I/O, network, load.

![Host dashboard](docs/screenshots/dashboard-host.png)

**Containers** (cAdvisor): CPU and memory per container, **memory as a share of the configured limit**, a limits table, container logs.

![Containers dashboard](docs/screenshots/dashboard-containers.png)

`PulseHighErrorRate` firing during the same incident:

![Alert rules](docs/screenshots/alert-rules.png)

### Alerting rules and thresholds

[`alerts.yml`](observability/prometheus/rules/alerts.yml), unit-tested by [`alerts.test.yml`](observability/prometheus/tests/alerts.test.yml) (`make rules-test`). Alertmanager sends them to Discord (bonus). The webhook URL is a Compose secret read from `.env`, and a critical alert inhibits the matching warning.

| Alert | Condition | `for` | Reasoning |
|---|---|---|---|
| **PulseInstanceDown** (critical) | `up{job="pulse"} == 0` | 1m | Four failed scrapes in a row rule out one slow scrape. A minute of total outage is already visible to users, so waiting longer only delays the page |
| **PulseHighErrorRate** (critical) | 5xx ÷ requests > **5%** over 5m, **and** ≥ 0.2 req/s | 5m | 5% means one user in twenty gets an error, well above normal noise for a service that should return no 5xx at all. The traffic floor stops 1 failure out of 2 requests at night from paging anyone (the unit test proves it stays quiet). 5 minutes separates an incident from a blip |
| **PulseHighLatencyP95** (warning) | p95 of `GET /` > **500 ms** | 10m | The endpoint normally answers in milliseconds, so 500 ms is clearly degraded without being an outage. A warning, not a page: slow is not broken. 10 minutes ignores GC pauses and cold starts |
| **HostDiskUsageHigh** (warning) | filesystem > **80%** | 15m | The brief's value; leaves time to act in working hours. Disks fill slowly, so 15 minutes costs nothing and ignores temporary files |
| **HostDiskUsageCritical** (critical) | filesystem > **90%** | 5m | Beyond this, Docker layers, the Prometheus TSDB and logs start failing writes, so page quickly |
| **HostHighCpuUsage** (warning) | CPU busy > **90%** | 15m | Short CPU peaks are normal; sustained saturation slows everything on the host and calls for a capacity decision |
| **ContainerMemoryNearLimit** (warning) | working set > **90%** of the limit | 5m | The kernel OOM-kills when the *working set* reaches the limit; at 90% the next spike may kill the container. 5 minutes filters a garbage-collection cycle. Containers without a limit report 0 and are excluded |

The e2e run shows the whole path: errors injected at 16:43:48, `PulseHighErrorRate` pending at 16:44:08 and **firing at 16:49:08**, exactly when its 5-minute `for` ran out.

### Hygiene and security

- **Grafana credentials** come from `.env` (`GRAFANA_ADMIN_USER`, `GRAFANA_ADMIN_PASSWORD`); compose refuses to start without them (`${VAR:?}`). Sign-up and anonymous access are off, and the e2e test checks that an unauthenticated API call gets 401.
- **Only Grafana is exposed** from the stack (plus the app itself on 8080). The `observability` network is `internal: true`, and the e2e test asserts that only `app` and `grafana` publish ports. Alertmanager also joins the `edge` network, only for outbound webhook traffic.
- **All images pinned**, and every service has CPU/memory limits, rotated logs and `no-new-privileges`.

**Host access given to the exporters, and why:**

| Component | Mount / privilege | Why it is needed |
|---|---|---|
| Node Exporter | `/` → `/host`, **read-only**, `rslave` | Reads the host's `/proc`, `/sys` and filesystem usage instead of the container's (`--path.rootfs=/host`). `rslave` makes mounts added later visible |
| Node Exporter | `pid: host` | Host process and CPU statistics instead of the container's own PID namespace |
| cAdvisor | `/sys` read-only | cgroup files: per-container CPU, memory usage and **memory limits** |
| cAdvisor | `/var/run` read-only | The Docker socket, to map cgroups to container names and compose labels |
| cAdvisor | `/var/lib/docker`, `/` → `/rootfs`, `/dev/disk`, all read-only | Container filesystem usage and disk device names |
| cAdvisor | device `/dev/kmsg` | Kernel messages, to report OOM-kill events |
| Alloy | Docker socket, read-only | Discover containers and read their logs |

Neither exporter runs with `privileged: true`: the e2e run shows every metric the dashboards use is present without it. On Docker Desktop (macOS/Windows), "host" metrics describe Docker's Linux VM.

### Runbook: error spike

> *"An error spike appears on the Application dashboard. How do you find the cause using these tools?"*

1. **Confirm and size it.** On the *Application* dashboard, the *Error rate (5xx)* stat and *Error rate by route* show how bad it is and **which route** is failing. *Requests per second by status* tells "more 5xx" apart from "less traffic". If `PulseHighErrorRate` fired, the Discord message links back to this runbook.
2. **Read the errors next to the graph.** The *App logs* panel beside the error rate is already filtered to `error` and `warn`. Expand a line to see `path`, `status`, `duration_ms` and the error. Drag across the spike to zoom; the logs follow the same time range.
3. **Did something change?** The *Version* stat shows what is running. A new version at the start of the spike points at the release; check the deploy history in GitHub Actions.
4. **App or environment?** On the same dashboard, check latency percentiles, in-flight requests and event-loop lag (a blocked event loop shows here first). On *Containers*: is the app near its memory limit or using all its CPU, and did it restart? On *Host*: is a disk full or the CPU saturated?
5. **Dig deeper in Explore (Loki):**
   ```logql
   {service="app", level="error"} | json                                      # every error, all fields
   sum by (path) (count_over_time({service="app", level="error"} [1m]))       # which route, over time
   {service="app"} | status >= 500 | json | duration_ms > 1000                # slow failures: timeouts?
   ```
6. **Mitigate first, then fix.** If the spike started with a deploy, roll back first and debug second: run `deploy.yml` with the previous `sha-` tag on EC2, or `kubectl rollout undo` on Kubernetes. Otherwise fix forward with the evidence gathered above.

You can rehearse it: with the demo profile running, `curl -X POST localhost:8080/chaos -H "Authorization: Bearer $CHAOS_TOKEN" -d '{"errorRate":0.4}'`, then `-d '{"errorRate":0}'` to recover.

---

## Step 6: System health script

[`scripts/system_health.sh`](scripts/system_health.sh) collects CPU usage (two `/proc/stat` samples), memory usage (based on `MemAvailable`, so page cache does not look like pressure), the usage of **every real mounted filesystem**, the load average, and the top 5 processes by memory.

```bash
bash scripts/system_health.sh --help
bash scripts/system_health.sh                          # defaults: --cpu 90 --mem 85 --disk 80
bash scripts/system_health.sh --disk 80 --cpu 90 --mem 85 --json
HEALTH_WEBHOOK_URL=https://discord.com/api/webhooks/... bash scripts/system_health.sh   # bonus: Slack/Discord alerts
bash scripts/tests/test_system_health.sh               # 20 behaviour tests (Linux)
```

- **Thresholds:** `--cpu`, `--mem` and `--disk` are warning levels. `--cpu-crit`, `--mem-crit` and `--disk-crit` default to halfway to 100% (80 → 90). Breaches print `[WARNING]` or `[CRITICAL]` lines.
- **Exit codes:** `0` OK, `1` WARNING, `2` CRITICAL, `3` UNKNOWN (bad input, missing tool, lock held). This is the Nagios/Icinga plugin convention, so the script drops into existing monitoring unchanged.
- **Log:** one timestamped line per run in `health_log.txt` (a JSON line with `--json`). **Rotation:** past `--max-log-size` (1 MiB) the log becomes `.1.gz`, older files shift up, and only `--keep` (5) are kept. `flock` stops overlapping runs from interleaving lines or rotating twice.
- **Robustness:** `set -euo pipefail` plus `inherit_errexit`, every input validated, no `ps | head` SIGPIPE trap under pipefail, ShellCheck clean.
- **Every 5 minutes:** a [systemd service and timer](scripts/systemd) (runs as a `DynamicUser` with `ProtectSystem=strict`; exit codes 1 and 2 count as success so warnings do not mark the unit failed) or the [cron entry](scripts/system-health.cron). Terraform's user data installs both script and timer on the EC2 host.

Real output from a CI runner:

```text
System health on runnervmdxvd2 at 2026-12-12T16:33:19+0000: OK

  CPU               3.0%   (warn 90%, crit 95%)
  Memory            5.5%   (886 / 15983 MB, warn 85%, crit 92%)
  Load average   0.47 / 0.11 / 0.04   (1m / 5m / 15m, 4 cores)

  Disk usage (warn 80%, crit 90%)
    /                              ext4        42%  of 147718 MB
    /boot                          ext4        11%  of 880 MB
    /boot/efi                      vfat         6%  of 104 MB

  Top 5 processes by memory
    PID      MEM%       RSS_KB  COMMAND
    2212     0.7        127424  Runner.Worker
    2145     0.6        111768  provjobd9533549
    2182     0.5         97300  Runner.Listener
    1553     0.4         71136  dockerd
    1023     0.3         50084  php-fpm8.3
```

---

## Design decisions

**Node.js on `node:http` with one runtime dependency.** Four endpoints do not justify a framework. Fewer dependencies mean a smaller image, fewer CVEs and less to explain.

**Distroless vs Alpine.** For Node both end up a similar size, because the Node runtime is most of the image. Distroless wins on what is *missing*: no shell, no package manager, no BusyBox, so a compromised process has nothing to work with and scanners have less to flag. It is also glibc, like the official Node builds, which avoids musl edge cases. The cost is debugging: there is no `docker exec sh`. Use `kubectl debug` with an ephemeral container, or the `:debug-nonroot` variant locally.

**EC2 vs ECS vs EKS.** The brief asks for EC2, and for one small service it is the cheapest and most transparent option: Docker plus a 100-line deploy script that can be explained completely. **ECS on Fargate** would be my next step for real production of a single service: no hosts to patch, native rolling deploys with a circuit-breaker rollback, ALB integration, at about the same cost. **EKS** pays off with many services and a platform team (shared ingress, GitOps, policy). For one container, its control-plane cost ($73/month) and operating effort are not justified. Step 4 shows the Kubernetes design so the move is ready when needed.

**GHCR instead of ECR.** No extra credentials (the job token pushes), free for public images, and the EC2 role needs **no** registry permissions at all. In a private setup I would use ECR with pull-through cache and image scanning, and give the instance pull-only permissions.

**Tagging.** Deploys use `sha-<commit>`: immutable and traceable to the code. People and Helm values use semver (`1.0.0`, `1.0`); CI keeps it immutable and only lets it move forward. `main` is a convenience pointer. There is no `latest`, because "which version is running?" must always have an exact answer.

**Secrets.** Nothing secret is committed, and CI needs **no stored secrets** (GITHUB_TOKEN + OIDC). Local secrets live in git-ignored `.env` and `secret.env` files with committed `*.example` templates. Alertmanager reads its webhook from a mounted secret file rather than an environment variable or its config. In production: AWS Secrets Manager → External Secrets (EKS) or ECS secret injection; never baked into images.

**Deploy through SSM, not SSH.** No port 22, no SSH keys to rotate or leak, every command audited in CloudTrail and SSM, and IAM decides who may deploy.

**S3-native state locking.** Terraform 1.10+ locks with a lock file in the state bucket, so there is no DynamoDB table to create, pay for and secure.

**Log labels.** Covered [above](#logs): labels only for small fixed sets, structured metadata for filterable fields, everything unbounded in the line.

**Alerts on symptoms.** Paging alerts are user-facing symptoms (down, errors). Causes (CPU, disk, memory) are warnings that leave time to act. Every rule is unit-tested.

---

## Deployment and rollback strategy

**How a release reaches production safely**

1. Every change goes through a pull request; `main` only receives merges that passed every gate (tests, linting, Trivy, IaC and manifest validation).
2. Merging to `main` builds **one** multi-arch image, scans it again, signs it and tags it `sha-<commit>`. That same digest goes to every environment, so what was tested is what runs.
3. **Staging** deploys automatically. SSM runs `deploy.sh sha-…`; the host waits up to 60 seconds for `/health`; then the workflow checks from outside that `/health` answers and that `/` reports the **new version**.
4. **Production** waits until a reviewer approves the GitHub Environment, then runs the same steps.
5. After a deploy, the dashboards and alerts above are the signal to watch (error rate, p95 latency).

**How it rolls back**

| Situation | What happens |
|---|---|
| The new container never becomes healthy on the host | `deploy.sh` restarts the previous image itself and exits 1, so the workflow fails without the bad version serving traffic |
| The host says healthy, but the external smoke test fails | The workflow runs `deploy.sh rollback` through SSM to restore the previous image, then fails the run |
| A problem is found later | Run **Deploy** by hand with the previous `sha-` tag (every released version stays in GHCR), or `deploy.sh rollback` on the host |
| Kubernetes | `kubectl rollout undo deployment/pulse` (shown above) or `helm rollback pulse` |

A known trade-off: on a **single EC2 host**, swapping the container causes a few seconds of downtime. The zero-downtime path is two instances behind an ALB, or ECS rolling updates; the Kubernetes setup above already does it (0 failed requests). A database migration would follow expand-then-contract so the previous version keeps working after a rollback.

---

## Security considerations

**Secrets management.** No secrets in the repository, the images or Terraform. CI stores no secrets: GHCR uses the job token, and AWS uses OIDC role assumption (short-lived credentials scoped to this repository and environment). Runtime secrets come from git-ignored files locally and from Secrets Manager / External Secrets in production. Grafana refuses to start without an admin password. `.gitignore` covers `.env*`, `*.tfstate`, `secret.env` and keys, and the Docker build context is an allow-list.

**Image scanning and supply chain.** Trivy blocks CRITICAL vulnerabilities on every PR and again on the pushed digest; the full report goes to the GitHub Security tab. Base images are pinned by digest and actions by SHA, and Dependabot updates them weekly through the same gates. Images are signed with Cosign (keyless) and carry an SBOM and SLSA provenance. Trivy also scans the Terraform and the rendered Kubernetes manifests.

**IAM.** The EC2 role can run the SSM agent and write to its own log group, nothing else. The deploy role can only be assumed by this repository's `staging`/`production` environment tokens, and can only send a shell command to that one instance. IMDSv2 with a hop limit of 1 keeps instance credentials away from containers. No IAM users or access keys are created.

**Network exposure.** EC2: only port 80 open, no SSH, egress limited to 80/443. Compose: only the app and Grafana are published, and the observability network has no route out. Kubernetes: NetworkPolicy allows only port 8080 in and DNS out, and the ServiceAccount has no API token.

**Runtime hardening.** Non-root UID 65532 everywhere, read-only root filesystem, all Linux capabilities dropped, `no-new-privileges`, seccomp `RuntimeDefault`, Pod Security `restricted`, and CPU/memory/PID limits.

**For real production I would add:** HTTPS (ALB + ACM, HSTS), WAF and rate limiting, GuardDuty and Security Hub, VPC endpoints for SSM and CloudWatch so instances need no internet egress, KMS keys for logs and state, and signature verification at deploy time (`cosign verify` in `deploy.sh`, Kyverno on EKS).

---

## AWS cost estimate

On-demand prices for **ap-southeast-1 (Singapore)**, rounded, as of December 2026. Confirm with the AWS Pricing Calculator before relying on them.

| Item | Production (this design) | Notes |
|---|---:|---|
| EC2 `t3.small` (2 vCPU, 2 GiB), 730 h | ~$19.30 | ~$12 with a 1-year Savings Plan |
| EBS gp3, 30 GB | ~$2.90 | |
| Public IPv4 address | ~$3.65 | $0.005 per hour |
| CloudWatch Logs: ~5 GB ingested, 30-day retention | ~$3.60 | ingestion dominates |
| Data transfer out (first 100 GB/month free) | ~$0 | |
| S3 state, SSM, IAM, OIDC | < $0.10 | SSM Run Command and Session Manager are free |
| **Total, production** | **≈ $30 / month** | |
| Staging (`t3.micro`, 20 GB, 7-day logs) | ≈ $15 / month | free-tier eligible for new accounts |

A highly available version (2 × `t3.small` across AZs behind an ALB) would be about **$70–80 per month**. The same service on EKS starts around **$150 per month** ($73 control plane, plus nodes and an ALB) before observability, a cost that only makes sense when many services share it.

---

## What I would improve with more time

- **High availability on AWS:** two instances in an Auto Scaling group behind an ALB with HTTPS and blue/green deploys, or a move to ECS Fargate with the deployment circuit breaker. This removes the single-host downtime during a container swap.
- **Terraform in CI:** `plan` on every PR as a comment, `apply` after approval, a read-only plan role, and scheduled drift detection.
- **Progressive delivery:** canary analysis driven by the same error-rate and latency signals (Argo Rollouts on Kubernetes).
- **SLOs and error budgets:** recording rules and multi-window burn-rate alerts instead of fixed thresholds.
- **Tracing:** the OpenTelemetry SDK in the app, Tempo in the stack, and trace IDs in the JSON logs so Grafana links a log line to its trace.
- **Kubernetes monitoring:** kube-prometheus-stack on the cluster, with ServiceMonitors instead of scrape annotations.
- **Enforced supply chain:** verify the Cosign signature in `deploy.sh` and with an admission policy before anything runs.
- **Ansible** for host hardening (CIS baseline, unattended upgrades, auditd) and for installing the health script on hosts Terraform does not create.
- **Load and chaos testing in CI:** k6 against the k3d cluster to exercise the HPA, and the error-spike drill as a scheduled game day.

---

## Use of AI tools

I used **Claude Code** (Anthropic's AI coding assistant) throughout this task as a pair programmer: to draft code, configuration and documentation from my instructions, to look up current tool versions and image digests, and to run and debug the CI pipelines. I set the scope and the design choices described above, reviewed the files, and checked the results in the pipeline runs, transcripts and screenshots linked in this README. Several problems were found that way and fixed in their own commits, for example a threshold-validation bug caught by the health-script tests, and Grafana's memory limit, which I raised after reading the dashboard screenshots. I can walk through and justify any part of the repository.

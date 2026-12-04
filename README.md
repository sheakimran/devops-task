# devops-task

A small FastAPI service taken from source code to a monitored deployment: a slim
container image, a CI pipeline with security gates, Terraform on AWS, Kubernetes
manifests with a rolling update and rollback, a Prometheus/Grafana/Loki stack that
runs from files in this repo, and a health script for servers.

The application is deliberately boring. Everything interesting is around it.

- App: three endpoints (`/`, `/health`, `/metrics`), JSON logs, config from env, graceful SIGTERM.
- Image: multi-stage Alpine build, uid 10001, pinned base tag, OCI labels, HEALTHCHECK.
- CI: ruff, pytest with coverage gate, hadolint, shellcheck, Trivy (fails on CRITICAL).
- Release: multi-arch build to GHCR tagged with the commit SHA and `1.0.<run>`, deployed over SSM, smoke tested, rolled back automatically.
- Infra: EC2 in the default VPC, least-privilege instance role, CloudWatch Logs, S3 + DynamoDB state, staging and prod from the same code.
- Observability: Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor. Dashboards and alert rules are provisioned from files.

## 1. Run it

Prerequisites: Docker with the Compose plugin, about 4 GB of free RAM, ports 8080
and 3000 free. Python 3.12 only for tests, Terraform 1.6+ and kubectl plus a local
cluster (minikube or kind) for steps 4 and 5.

    git clone https://github.com/sheakimran/devops-task.git
    cd devops-task
    cp .env.example .env          # set GRAFANA_ADMIN_PASSWORD before the next step

    docker compose --profile monitoring up -d --build
    docker compose ps

Four containers of the stack plus the app come up. Give Prometheus 30 seconds to
scrape once.

    curl -s localhost:8080 | jq .
    # {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}

    curl -s localhost:8080/health
    # {"status":"ok","version":"1.0.0","env":"local"}

    curl -s localhost:8080/boom
    # {"detail":"internal server error"}    deliberate, see section 9

Grafana: http://localhost:3000, user `admin`, password from `.env`. The
Prometheus and Loki data sources and the three dashboards are already there,
because they come from `observability/grafana/provisioning`.

| Dashboard | Folder | What it shows |
|---|---|---|
| Application overview | Assessment | request rate by status, error ratio, p50/p95/p99, requests by route, Loki error logs |
| Host overview | Assessment | CPU, memory, disk by mountpoint, inodes, network, load |
| Containers | Assessment | CPU and working set per container, memory vs limit, CPU limit utilisation |

Generate some traffic before looking at the panels:

    for i in $(seq 1 300); do curl -s -o /dev/null localhost:8080/; done
    for i in $(seq 1 30); do curl -s -o /dev/null localhost:8080/missing; done

Only the app (8080) and Grafana (3000) are published on the host. Prometheus,
Loki, Alloy, Node Exporter and cAdvisor share the internal `monitoring` network.

To run the app alone: `docker compose up -d --build`.

## 2. What is in the repo

    app/            FastAPI service, tests, Dockerfile, .dockerignore
    observability/  prometheus (+ alert rules), loki, alloy, grafana provisioning and dashboards
    k8s/            deployment, service, ingress, configmap, secret example, HPA
    terraform/      root module, env var files, backend configs, state bootstrap
    scripts/        system_health.sh, remote-deploy.sh (runs on EC2 over SSM)
    docs/           kubernetes demo notes, screenshots
    .github/        ci.yml (pull requests), release.yml (push to main)

## 3. Tests, linting, image

    make test          # pytest, 6 tests
    make coverage      # 86% line coverage on app.py
    make lint          # ruff + shellcheck + hadolint
    make build size

The tests cover the three endpoints, the metrics payload and the label choice:
an unknown URL must not create a new label value (a 404 on
`/does-not-exist-123` shows up under `path="unmatched"`, not under the raw URL).

Dockerfile notes: builder stage installs into `/opt/venv`, runtime stage copies
that venv and `app.py` only. No compilers, no pip cache, no shell history. Base
image is pinned to `python:3.12.7-alpine3.20` on both stages.

Image size on this machine: 36.8 MB as reported by `docker image inspect`, and
99 MB once the root filesystem is exported and unpacked. The base tag is close to
50 MB on its own, the venv adds about 12 MB, and the rest is the gap between
compressed layers and a mounted filesystem. `make size` prints the first number.

## 4. system_health.sh

    bash scripts/system_health.sh                 # text, appends to health_log.txt
    bash scripts/system_health.sh --json          # JSON line, same log entry
    bash scripts/system_health.sh --disk 70 --cpu 80 --mem 75 --log /var/log/health.txt -q
    bash scripts/system_health.sh --help

Example output:

    $ bash scripts/system_health.sh
    2026-01-14T09:31:02Z host=web-01 status=ok
      cpu    : 7.4% (threshold 90%)
      memory : 41.8% (threshold 85%)
      load   : 0.14 0.09 0.07
      disk   : /                    31% used (18G free of 26G)
      disk   : /var                 14% used (41G free of 48G)
      top    : pid 812    4.1%  postgres
      top    : pid 1034   2.9%  node
      ...

    $ bash scripts/system_health.sh --json | jq -r .status
    ok

Exit codes: `0` all good, `1` a value is at or past its threshold, `2` a value is
10 points past the threshold or 95% and above. That makes it usable from cron with
a wrapper, or from a monitoring agent that only understands process exit status.

Log rotation: at 1 MiB the file is renamed to `health_log.txt.1` and older files
shift up to `.5`. No logrotate dependency.

Run it every 5 minutes, either way:

    # cron
    */5 * * * * /usr/local/bin/system_health.sh --log /var/log/system_health.txt -q

    # systemd
    sudo cp scripts/systemd/system-health.service scripts/systemd/system-health.timer /etc/systemd/system/
    sudo systemctl enable --now system-health.timer

## 5. Terraform

One root module, two environments. State lives in S3 with a DynamoDB lock table,
which the bootstrap stack creates once:

    make tf-bootstrap        # creates the bucket and the lock table, prints their names
    # put the bucket name into terraform/envs/*.backend.hcl
    make tf-init ENV=staging
    cd terraform && terraform plan -var-file=envs/staging.tfvars
    make tf-apply ENV=staging
    make tf-destroy ENV=staging     # do this when you are done, it costs money

What it creates, per environment:

- security group: TCP 8080 from `allowed_cidr` only, SSH off unless `ssh_cidr` is set, all egress
- EC2 (AL2023, IMDSv2 required, gp3 root, encrypted) in the default VPC
- instance role: write to its own log group only, plus the SSM messaging permissions; no wildcard S3, no ECR pull
- CloudWatch log group with a retention period from the variable
- user data: install Docker, set the awslogs driver, pull the image, run it, wait for `/health`

Outputs: `instance_id`, `public_ip`, `app_url`, `log_group`, `ssm_shell_command`.

The app does not use a key pair. Shell access is
`aws ssm start-session --target <id>`.

## 6. Kubernetes

    minikube start
    docker build --build-arg APP_VERSION=1.0.0 -t ghcr.io/sheakimran/devops-task:1.0.0 ./app
    minikube image load ghcr.io/sheakimran/devops-task:1.0.0
    kubectl apply -f k8s/configmap.yaml -f k8s/deployment.yaml -f k8s/service.yaml -f k8s/hpa.yaml
    kubectl rollout status deployment/app --timeout=120s
    kubectl port-forward service/app 8081:80

With kind it is the same commands with `kind create cluster` and
`kind load docker-image` instead of minikube. The image tags match what the
release workflow pushes, so the manifests apply unchanged.

The deployment runs two replicas with `maxUnavailable: 0`, drops all
capabilities, sets `readOnlyRootFilesystem: true` and gets a writable `/tmp`
emptyDir, uses non-root uid 10001, and has liveness and readiness probes on
`/health`. HPA scales 2 to 6 on 70% CPU with a 5 minute scale-down window.

Zero-downtime update and rollback, with the commands and expected output, are in
[docs/kubernetes-demo.md](docs/kubernetes-demo.md). The short version:

    kubectl set image deployment/app app=devops-task/app:1.1.0
    kubectl rollout status deployment/app
    kubectl rollout undo deployment/app

What changes on real EKS: ingress-nginx or the AWS load balancer controller instead
of port-forward, External Secrets or Secrets Manager via IRSA instead of a committed
Secret, Karpenter or managed node groups with spot for capacity, IRSA roles per
service instead of one instance profile, and the same manifests wrapped in Helm or
Kustomize with per-environment values.

## 7. Architecture

```mermaid
flowchart LR
  dev[Commit / PR] --> ci[GitHub Actions CI]
  ci --> lint[lint: ruff, hadolint, shellcheck]
  ci --> test[pytest + coverage 75% gate]
  ci --> scan[build + Trivy, fail on CRITICAL]
  scan --> reg[(GHCR image<br/>sha + 1.0.N)]
  reg --> rel[Release workflow<br/>linux/amd64 + arm64]
  rel -->|SSM RunCommand| ec2[EC2 t3.micro<br/>default VPC]
  rel -->|smoke test /health| ec2
  ec2 -->|awslogs driver| cw[CloudWatch Logs<br/>14 day retention]
  ec2 --> s3[(S3 state + DynamoDB lock)]

  subgraph local ["docker compose --profile monitoring"]
    app[app:8080] --> prom[Prometheus<br/>7d retention]
    app --> alloy[Alloy]
    alloy --> loki[Loki<br/>7d retention]
    prom --> graf[Grafana :3000]
    loki --> graf
    ne[Node Exporter] --> prom
    cad[cAdvisor] --> prom
  end

  k8s[minikube or kind<br/>2 replicas + HPA] --> app
```

Metrics path: app `/metrics` and the two exporters are scraped by Prometheus every
15s. Log path: Alloy discovers containers through the Docker socket, parses the
JSON body, labels `level` and `env`, and pushes to Loki. Grafana reads both.

## 8. Design decisions

**Alpine instead of distroless.** Distroless would be about 10 MB smaller and has no
shell at all. I kept Alpine because a HEALTHCHECK with `wget` and a shell for
`docker exec` are worth more than 10 MB during a 72 hour exercise. With a real
service I would use distroless and move the health check to a sidecar or rely on the
orchestrator probe.

**One uvicorn worker, scale with replicas.** The container limit is 0.5 CPU. A second
worker buys little at that size and makes the cAdvisor memory panel harder to read.
Locally I run one worker; in Kubernetes the count of pods does the scaling.

**Route templates as metric labels.** Labels come from `request.scope["route"].path`
so `/items/123` and `/items/456` share `path="/items/{id}"`. Anything unmatched is
`path="unmatched"`. Raw URLs as labels are the fastest way to blow up Prometheus memory.

**EC2 over ECS or EKS here.** The task asks for an instance with an instance profile,
and a single t3.micro is the cheapest honest answer. ECS Fargate removes the patching
work; EKS only pays off once there are several services and a platform team. I kept the
Kubernetes manifests in the repo so the same image runs both ways.

**GHCR over ECR.** A public GHCR image needs no registry credential on the instance, so
the instance role stays at logs plus SSM. With private images I would use ECR, keep
`ecr:GetAuthorizationToken` and `BatchGetImage`, and drop the `docker login` from user
data. Nothing on the instance stores a password either way.

**Deploy over SSM, not SSH.** No port 22 in the security group, no key pair in the repo,
no inbound path at all. `AWS-RunShellScript` gives me an audit trail in CloudTrail and
the command output in the workflow log.

**State per environment, module shared.** `backend "s3"` is partial on purpose. The
bucket, key and lock table arrive through `-backend-config`, so staging and prod cannot
overwrite each other's state by accident, and the same variables still describe both.

**Loki labels: `level` and `env` only.** Both have a handful of values. `path` and
`status` change constantly, so they go into structured metadata: queryable with
`| path="/checkout"` but not indexed as stream labels. Cardinality is the thing that
kills a Loki install.

**Retention is explicit everywhere.** Prometheus 7 days or 1 GB, Loki 168 hours with the
compactor doing the deletes, CloudWatch 7 days in staging and 30 in prod. A laptop stack
that never deletes anything is a stack that dies on day four.

## 9. Alerts

Six rules in `observability/prometheus/rules/alerts.yml`. The reasoning matters more
than the numbers:

| Alert | Rule | for | Why that value |
|---|---|---|---|
| AppDown | `up{job="app"} == 0` | 2m | scrape is 15s, so this is 8 missed scrapes: survives a restart, still pages fast for a single instance |
| HighErrorRate | 5xx / total > 5% | 5m | 5% is above the 404 noise from scanners; 5m stops one bad request from paging |
| HighLatencyP95 | p95 > 1s | 10m | 1s is where this service stops feeling instant; 10m covers a cold start |
| HostDiskAlmostFull | any mount > 80% | 15m | 80% leaves room for log growth and compaction; 15m rides out a log rotation |
| ContainerMemoryNearLimit | working set > 90% of limit | 5m | the OOM killer does not warn, and there is no time to act below 5m |
| ContainerCpuSaturated | > 0.9 cores | 10m | informational: a busy container is not an incident unless latency follows |

The error rules are easy to exercise: `for i in $(seq 1 200); do curl -s -o /dev/null localhost:8080/boom; done`
pushes the 5xx ratio well past 5% and the Application dashboard shows it within a
scrape interval. The `/boom` endpoint exists for exactly that and nothing else.

Alertmanager and Slack routing are not included; Prometheus evaluates the rules and the
Grafana alert list shows them firing. That is the bonus item I would do first.

## 10. Deployment and rollback

On a pull request: lint, tests with a coverage gate, image build, Trivy. The pipeline
fails on CRITICAL and ignores unfixed ones, because a CVE with no upstream patch cannot
be fixed by me and should not block every merge.

On merge to main:

1. build `linux/amd64` and `linux/arm64` with GitHub Actions cache, tag with the full
   SHA and `1.0.<run number>`, push to GHCR;
2. assume an AWS role through OIDC (no stored access keys), send `remote-deploy.sh` to
   the instance over SSM with the new tag;
3. the script pulls, swaps the container, waits for `/health` on the box and writes
   `/opt/app/current_tag` and `/opt/app/previous_tag`;
4. the runner calls `/health` from outside for 60 seconds;
5. if any step fails, the rollback step sends `remote-deploy.sh $(cat /opt/app/previous_tag)`.

The instance never defines what "good" means; the smoke test does. Rollback is the same
code path as deploy with an older tag, which is the point.

## 11. Security

- No secret in the repo. `.env` is gitignored, `.env.example` has a placeholder.
  Grafana reads `GRAFANA_ADMIN_PASSWORD` from the environment and Compose refuses to
  start (`:?`) if it is missing.
- CI authenticates to AWS with OIDC. Required configuration: repository variables
  `AWS_DEPLOY_ROLE_ARN`, `AWS_REGION`, `EC2_INSTANCE_ID`, `APP_URL`, plus the
  default `GITHUB_TOKEN` with `packages: write`. No long-lived AWS keys exist.
- Instance role allows writing to its own log group and the SSM channels. Nothing else.
- Security group: 8080 from one CIDR, no SSH by default, all egress.
- IMDSv2 required, hop limit 1, so SSRF inside the app cannot fetch role credentials.
- Image runs as 10001, no shell account, no package manager install at runtime.
- Kubernetes: non-root, read-only root filesystem, all capabilities dropped, seccomp
  RuntimeDefault, Secret created imperatively (or by External Secrets in production).
- Trivy gates CRITICAL in CI; config scanning runs advisory so a misconfigured compose
  file does not block a hotfix.

What is missing on purpose: no WAF, no TLS termination (there is no domain in this task),
no private subnets, no VPC flow logs. Every one of those is a real production gap.

## 12. Cost if this ran in production

Rough monthly, us-east-1, one small environment:

| Item | Estimate |
|---|---|
| EC2 t3.micro on-demand | $7.60 |
| 8 GB gp3 root volume | $0.64 |
| CloudWatch Logs, about 1 GB ingested + storage | $0.60 |
| S3 state bucket + DynamoDB lock table | $0.10 |
| Outbound data transfer, few GB | $1.00 |
| **Total** | **about $10 per month** |

GHCR is free for public images. A prod environment with t3.small, 20 GB disk, 30 day
log retention and an ALB lands closer to $30 to $35 per month, mostly the load balancer.
The free tier covers the first 750 hours of t3.micro, so a short-lived demo is close to
zero.

## 13. What I would improve with more time

1. Alertmanager with Slack routing and an inhibit rule so a disk alert does not page
   during a maintenance window.
2. Helm chart with `values-staging.yaml` and `values-prod.yaml` instead of plain
   manifests, plus the same dashboards as a chart sidecar.
3. Cosign signing and an SBOM in the release workflow, and a Kyverno policy that refuses
   unsigned images.
4. Tests for `system_health.sh` with bats, including the rotation path.
5. Deploy the monitoring stack to the cluster with kube-prometheus-stack, and add Tempo
   so a slow request can be traced instead of guessed.
6. Terraform: private subnets, an ALB with ACM, and a CloudWatch alarm on the p95 metric
   that already exists.

## 14. How I used AI tools

I used an AI assistant for scaffolding and review: drafting the README, the Grafana
dashboard JSON, parts of the workflow YAML, and as a second pair of eyes on the shell
script. I read every line, changed the parts that did not match how I wanted this to
work, and ran everything listed in section 15 myself. The design decisions, the alert
thresholds and the trade-offs above are mine and I can defend them; if something in
here looks wrong to a reviewer, it is because I got it wrong, not because a model did.

Two things were written by the assistant unchanged: the dashboard JSON boilerplate and
the mermaid diagram syntax.

## 15. What I actually ran

| Check | Result |
|---|---|
| `pytest` (6 tests) | pass, 86% line coverage on app.py |
| `ruff check app` | clean |
| `bash -n scripts/*.sh` | both parse; shellcheck runs in CI, it is not installed on this machine |
| YAML parse over compose, k8s, prometheus, loki, provisioning, workflows | ok |
| `jq` over the three dashboard JSON files | ok |
| `docker compose --profile monitoring config` | valid, with `.env` copied from `.env.example` |
| `docker build` | ok, 36.8 MB, runs as uid 10001 |
| `docker compose --profile monitoring up -d` | 7 containers healthy |
| App endpoints through the composed stack | responses in section 1 |
| Prometheus targets | app, node-exporter, cadvisor, prometheus all UP |
| Loki ingestion | `container` and `level` labels present, tracebacks queryable |
| `terraform fmt -check -recursive` | clean |
| `terraform init -backend=false` + `terraform validate` (root and bootstrap) | valid |
| minikube: apply, rollout 1.0.0 to 1.1.0, `rollout undo` back to 1.0.0 | worked, transcript in docs/kubernetes-demo.md |
| HPA | created; `<unknown>` CPU because metrics-server is not enabled |
| `terraform plan` and `apply` | not run: no AWS account attached to this machine |
| GHCR push, SSM deploy, automatic rollback | not run: needs the repository variables and a live instance |
| Trivy scan | not run: the scanner runs inside the CI image |

Two things failed on the first real run and are fixed in the commit history rather than
quietly edited: the runtime stage had `/opt/venv` on `PATH` instead of
`/opt/venv/bin` (uvicorn not found), and cAdvisor 0.49 cannot talk to Docker Engine 29
because its client only speaks API 1.41. Both are the kind of thing that only shows up
when the container actually starts.

## 16. Screenshots

Both are from the stack above, after a few minutes of traffic that included `/boom`
calls on purpose.

![Application overview](docs/screenshots/application.png)

![Host overview](docs/screenshots/host.png)

The Containers dashboard is provisioned from the same folder but is empty on this
machine. cAdvisor gets container names from the Docker layer store, and Docker Engine 29
defaults to the containerd image store, which has no
`/var/lib/docker/image/overlayfs/layerdb` for it to read. On a host with the classic
overlay2 store the per-container panels fill in. I left the queries alone rather than
fake a screenshot.

### An error spike appears on the Application dashboard. How do I find the cause?

1. Error ratio panel jumps. Note the exact minute from the graph.
2. Look at the request rate panel to see which route carried the traffic, and whether
   the spike matches a deploy (the version label is on the log lines).
3. The error logs panel on the same dashboard runs
   `{container="app", level="error"}`. Alloy already promoted `level` to a stream
   label, so the filter is an index lookup and the panel shares the dashboard time range.
4. In Explore, narrow further: `{container="app", level="error"} | json | status >= 500`
   and look at `path` in the expanded log line. The JSON body carries `exception` when a
   handler raised.
5. Check p95 on the same view. Errors without latency usually mean a dependency or a bad
   input; errors with latency usually mean saturation.
6. If it lines up with a deploy, `kubectl rollout undo deployment/app` (or the release
   workflow rollback) puts the previous tag back while the logs are still there to read.

## License

MIT, see [LICENSE](LICENSE).

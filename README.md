# devops-task

A small FastAPI service and the things I wrapped around it: a Docker image, a CI
pipeline, Terraform on AWS, Kubernetes manifests, a Prometheus/Grafana/Loki stack
and a server health script.

I built this for a DevOps take-home. The app is deliberately small. Most of the
effort went into the parts around it.

## Run it

You need Docker with Compose, about 4 GB of RAM free, and ports 8080 and 3000 free.

    git clone https://github.com/sheakimran/devops-task.git
    cd devops-task
    cp .env.example .env      # put a Grafana password in there first
    docker compose --profile monitoring up -d --build
    docker compose ps

Seven containers start. Prometheus needs about 30 seconds before the panels show
anything.

    curl -s localhost:8080 | jq .
    # {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}

    curl -s localhost:8080/health
    # {"status":"ok","version":"1.0.0","env":"local"}

    curl -s localhost:8080/boom
    # {"detail":"internal server error"}   on purpose, see the alerts section

Grafana is on http://localhost:3000, user `admin`, password from `.env`. The two
data sources and the three dashboards are provisioned from
`observability/grafana/provisioning`, so there is nothing to click together.

| Dashboard | What is on it |
|---|---|
| Application | request rate by status, error ratio, p50/p95/p99, rate by route, Loki error logs |
| Host | CPU, memory, disk by mountpoint, network, load, disk I/O |
| Containers | CPU and working set per container, memory against the limit |

Send some traffic before you look, otherwise the graphs are flat:

    for i in $(seq 1 300); do curl -s -o /dev/null localhost:8080/; done
    for i in $(seq 1 30); do curl -s -o /dev/null localhost:8080/missing; done
    for i in $(seq 1 40); do curl -s -o /dev/null localhost:8080/boom; done

Only the app (8080) and Grafana (3000) are published. Everything else talks over
the internal `monitoring` network.

## What is where

    app/            the service, its tests and the Dockerfile
    observability/  prometheus + alert rules, loki, alloy, grafana provisioning and dashboards
    k8s/            deployment, service, configmap, secret example, HPA
    terraform/      root module, per-env tfvars and backend configs
    scripts/        system_health.sh, remote-deploy.sh (runs on the instance over SSM)
    docs/           screenshots
    .github/        ci.yml on pull requests, release.yml on main

## How the pieces connect

    commit/PR --> GitHub Actions (ruff, pytest, hadolint, shellcheck, Trivy)
              --> GHCR image (sha + 1.0.N) --> SSM RunCommand --> EC2 t3.micro
              --> CloudWatch Logs (awslogs driver)

    minikube/kind: image --> Deployment (2 pods + HPA) --> Service --> port-forward

    compose --profile monitoring:
      app /metrics ---------------------> Prometheus --> Grafana
      app stdout  --> Alloy --> Loki -------------------> Grafana
      node-exporter + cAdvisor --------> Prometheus

## App and tests

    cd app && python -m pytest tests -q
    cd app && python -m pytest tests -q --cov=app --cov-report=term-missing
    ruff check app

The app has four routes. `/`, `/health`, `/metrics` and `/boom` (that last one
raises on purpose so I can watch the error counter and the alert move). Config
comes from environment variables, logs are one JSON object per line to stdout,
and uvicorn gets a SIGTERM and 10 seconds to finish what it is doing.

The tests cover the endpoints plus two details I care about: a 404 on a random URL
must land under `path="unmatched"` instead of creating a new label per URL, and
`/boom` must return a JSON 500 and bump `http_errors_total`.

Dockerfile: multi-stage, `python:3.12.7-alpine3.20` in both stages, venv copied
from the builder, runs as uid 10001, HEALTHCHECK on `/health`. The image is
36.8 MB according to `docker image inspect`, or 99 MB if you export and unpack the
rootfs. The base image alone is close to 50 MB, so there is not much left to win.

I picked Alpine over distroless. Distroless is about 10 MB smaller and has no
shell, but I wanted a `wget` health check and the option to `docker exec` into the
container while building this. On a real service I would take distroless and let
Kubernetes do the probing.

## Monitoring

Prometheus, Grafana, Loki, Alloy, Node Exporter and cAdvisor, all in the compose
file behind the `monitoring` profile.

- Prometheus keeps 7 days or 1 GB, whichever comes first.
- Loki keeps 168 hours, compactor cleans up the rest.
- Only Grafana is published on the host.
- Every image is pinned to a version, not `latest`.

Alloy watches the Docker socket, reads the JSON from the app, and turns `level`
and `env` into labels. `path` and `status` go into structured metadata instead,
because they change all the time and stream labels are expensive. Six values are
cheap; a path per URL is not.

Node Exporter and cAdvisor both need host mounts: `/proc`, `/sys`, `/`, and the
Docker socket for cAdvisor. That is read access to the host, which is what the
job needs, and it is why they are not exposed.

### Alerts

Six rules in `observability/prometheus/rules/alerts.yml`:

| Alert | Rule | for | Why |
|---|---|---|---|
| AppDown | `up{job="app"} == 0` | 2m | eight missed scrapes, so a restart does not page |
| HighErrorRate | 5xx / total > 5% | 5m | 5% sits above background 404 noise |
| HighLatencyP95 | p95 > 1s | 10m | 1s is where this service stops feeling instant |
| HostDiskAlmostFull | any mount > 80% | 15m | leaves room for logs before it hurts |
| ContainerMemoryNearLimit | working set > 90% of limit | 5m | the OOM killer gives no warning |
| ContainerCpuSaturated | > 0.9 cores | 10m | a busy container is not an incident by itself |

Firing the error rule is easy: loop `/boom` a couple of hundred times and the
Application dashboard shows the spike within a scrape or two. There is no
Alertmanager here. Prometheus evaluates the rules and Grafana lists them, and
that is the part I would add next.

## Kubernetes

    minikube start
    docker build --build-arg APP_VERSION=1.0.0 -t ghcr.io/sheakimran/devops-task:1.0.0 ./app
    minikube image load ghcr.io/sheakimran/devops-task:1.0.0
    kubectl apply -f k8s/configmap.yaml -f k8s/deployment.yaml -f k8s/service.yaml -f k8s/hpa.yaml
    kubectl rollout status deployment/app --timeout=120s
    kubectl port-forward service/app 8081:80

With kind, swap `minikube image load` for `kind load docker-image`. The image tags
match what the release workflow pushes, so the manifests do not need editing.

Two replicas, `maxUnavailable: 0`, non-root, read-only root filesystem, all
capabilities dropped and a writable `/tmp`. Liveness and readiness both hit
`/health`. The HPA goes from 2 to 6 pods at 70% CPU with a five minute cool-down.

What the rollout looked like on this machine:

    $ curl -s localhost:8081/health
    {"status":"ok","version":"1.0.0","env":"k8s-local"}

    $ kubectl set image deployment/app app=ghcr.io/sheakimran/devops-task:1.1.0
    deployment.apps/app image updated
    $ kubectl rollout status deployment/app --timeout=120s
    Waiting for deployment "app" rollout to finish: 1 out of 2 new replicas have been updated...
    Waiting for deployment "app" rollout to finish: 1 old replicas are pending termination...
    deployment "app" successfully rolled out
    $ curl -s localhost:8081/health
    {"status":"ok","version":"1.1.0","env":"k8s-local"}

And the rollback, which is the same thing backwards:

    $ kubectl rollout undo deployment/app
    deployment.apps/app rolled back
    $ kubectl rollout status deployment/app --timeout=120s
    deployment "app" successfully rolled out
    $ curl -s localhost:8081/health
    {"status":"ok","version":"1.0.0","env":"k8s-local"}

There is no ingress controller in the repo (I used a port forward). On EKS I
would add ingress-nginx or the AWS load balancer controller, External Secrets
instead of the committed Secret example, Karpenter for nodes, and IRSA per
service instead of one instance profile.

## Terraform

    # once per account: state bucket and lock table
    aws s3api create-bucket --bucket devops-task-tfstate-<account> --region us-east-1
    aws s3api put-bucket-versioning --bucket devops-task-tfstate-<account> \
        --versioning-configuration Status=Enabled
    aws dynamodb create-table --table-name devops-task-tfstate-lock \
        --attribute-definitions AttributeName=LockID,AttributeType=S \
        --key-schema AttributeName=LockID,KeyType=HASH --billing-mode PAY_PER_REQUEST

    # the bucket name goes into terraform/envs/staging.backend.hcl
    cd terraform
    terraform init -backend-config=envs/staging.backend.hcl
    terraform plan -var-file=envs/staging.tfvars -out=staging.tfplan
    terraform apply staging.tfplan
    terraform destroy -var-file=envs/staging.tfvars   # this one costs money

Per environment it creates: a security group (8080 from `allowed_cidr`, no SSH
unless you set `ssh_cidr`), a t3.micro in the default VPC with IMDSv2 required and
an encrypted gp3 disk, an instance role that can write to its own log group and
use SSM, and a CloudWatch log group with the retention from the variable. User
data installs Docker, starts the container with the awslogs driver, and waits for
`/health` before it reports success.

State is in S3 with a DynamoDB lock, one state per environment, same code for both.
No key pair and no port 22: shell access is `aws ssm start-session`.

I could not run `terraform plan` here because this machine has no AWS account.
`terraform fmt -check` and `terraform validate` pass for the root module.

## Health script

    bash scripts/system_health.sh                    # text to stdout and health_log.txt
    bash scripts/system_health.sh --json             # same data as one JSON line
    bash scripts/system_health.sh --disk 70 --cpu 80 --mem 75 -q
    bash scripts/system_health.sh --help

It prints CPU, memory, load, every mounted filesystem and the top five processes
by memory. Exit codes: 0 fine, 1 something is at or past its threshold, 2 it is
10 points past it or over 95%. That is enough for cron to mail you, or for a
monitoring agent that only reads exit status.

Log rotation is built in: at 1 MiB the file becomes `health_log.txt.1` and older
ones move up to `.5`.

Run it from cron every five minutes:

    */5 * * * * /usr/local/bin/system_health.sh --log /var/log/system_health.log -q

## CI/CD

On a pull request: ruff, pytest with a 75% coverage gate, hadolint, shellcheck,
then a build and a Trivy scan that fails the job on CRITICAL findings.

On main: build linux/amd64 and linux/arm64 with the GitHub cache, tag with the
commit SHA and `1.0.<run>`, push to GHCR, assume an AWS role through OIDC, send
`remote-deploy.sh` to the instance over SSM, and smoke test `/health` from the
runner. If the smoke test fails the workflow sends the previous tag back down the
same path.

The instance does not decide what good looks like; the smoke test does. Rollback
is the same script with an older tag, which is why it is written that way.

Secrets and variables the workflows expect: `AWS_DEPLOY_ROLE_ARN`, `AWS_REGION`,
`EC2_INSTANCE_ID`, `APP_URL`, and the default `GITHUB_TOKEN` with package write
access. No AWS keys are stored anywhere.

## A few decisions

**Route templates as labels.** `request.scope["route"].path` gives
`/items/{id}`, not `/items/123`, and unmatched URLs share one label. Raw URLs as
labels turn into a label explosion as soon as the app has an id in a path.

**One uvicorn worker.** The container gets 0.5 CPU. A second worker would not buy
much and would make the memory panel harder to read. In Kubernetes I scale pods
instead.

**EC2 and not ECS or EKS.** The task asks for an instance with an instance
profile, and one t3.micro is the cheapest thing that satisfies it. EKS only starts
paying off once there are several services to run.

**GHCR and not ECR.** A public GHCR image needs no credential on the instance, so
the role stays at logs plus SSM. Private images would mean ECR and a token
exchange in user data.

**SSM and not SSH.** Nothing listens on 22. `AWS-RunShellScript` leaves a trail in
CloudTrail and puts the output in the workflow log.

**Retention everywhere.** Prometheus, Loki and CloudWatch all have a limit. A
local stack that never deletes anything dies on day four.

## Security

- No secrets in the repo. `.env` is ignored and `.env.example` only has a
  placeholder. Compose refuses to start without `GRAFANA_ADMIN_PASSWORD`.
- CI authenticates with OIDC, so there are no long-lived AWS keys.
- The instance role can write to its own log group and use SSM, nothing else.
- IMDSv2 with a hop limit of 1, so a request from inside the app cannot grab role
  credentials.
- Trivy fails the build on CRITICAL. Config scanning is advisory so a compose
  quirk does not block a hotfix.
- Kubernetes: non-root, read-only root filesystem, capabilities dropped, seccomp
  default. The Secret is created by hand for the demo; production would use
  External Secrets or Secrets Manager.

Missing on purpose: TLS (no domain in this task), WAF, private subnets, VPC flow
logs. All real production gaps.

## What it would cost

One small environment in us-east-1, roughly:

    t3.micro on-demand          7.60
    8 GB gp3                    0.64
    CloudWatch, 1 GB ingested   0.60
    S3 state + DynamoDB lock    0.10
    a few GB out                1.00
    ---------------------------------
    about 10 USD per month

The free tier covers a t3.micro for 750 hours, so a short demo is close to free.
A prod setup with t3.small, more disk, 30 day retention and an ALB lands nearer
30 to 35 USD, mostly the load balancer.

## If I had more time

1. Alertmanager and a Slack route, plus an inhibit rule so a disk warning does
   not page during a deploy.
2. Helm chart with staging and prod values instead of plain manifests.
3. Cosign signing and an SBOM in the release job, and a Kyverno rule that refuses
   unsigned images.
4. bats tests for the health script, including the rotation path.
5. kube-prometheus-stack on the cluster and Tempo for tracing slow requests.

## Screenshots

Both from the stack above, after a few minutes of traffic that included `/boom`.

![Application overview](docs/screenshots/application.png)

![Host overview](docs/screenshots/host.png)

The Containers dashboard is provisioned but empty on this machine. cAdvisor reads
container names from the Docker layer store, and Docker 29 uses the containerd
image store, which has no `/var/lib/docker/image/overlayfs/layerdb` for it. It
fills in on a host with the classic overlay2 store. I left the queries alone
rather than fake a screenshot.

### An error spike shows up. Where do I look?

1. The error ratio panel tells me when it started. I note the minute.
2. Request rate by route tells me which endpoint carried it, and whether it lines
   up with a deploy (the log lines carry the version).
3. The Loki panel next to the metrics is already filtered to `level="error"` and
   to the dashboard time range. That is usually enough to spot the exception.
4. In Explore I narrow it: `{container="app", level="error"} | json | status >= 500`
   and read `path` and `exception` from the parsed line.
5. p95 on the same screen separates the two usual causes: errors with normal
   latency mean a dependency or bad input, errors with rising latency mean
   saturation.
6. If it started with a deploy, `kubectl rollout undo` or the workflow rollback
   puts the previous tag back while the logs are still there.

## What I ran

Tests, ruff, terraform fmt and validate, the compose stack, the app endpoints, the
Prometheus targets, Loki ingestion, the Linux script, and the Kubernetes rollout
and rollback all ran on this machine. The screenshots and the output above come
from those runs.

Not run: `terraform plan` and `apply` (no AWS account here), the GHCR push and the
SSM deploy (needs the repo variables and a live instance), and Trivy outside CI.
The commit history has the two bugs that only turned up when things actually
started: a `PATH` pointing at `/opt/venv` instead of `/opt/venv/bin`, and cAdvisor
0.49 being too old for Docker Engine 29.

## AI

I used an AI assistant to draft parts of this README and the dashboard JSON, and
to review the shell script. I ran everything above myself and rewrote whatever did
not match how I wanted it to work. The thresholds and the trade-offs are mine and
I can explain each one. If something here is wrong, it is my mistake, not a
model's.

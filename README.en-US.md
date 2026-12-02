**English** · [Português](README.pt-BR.md)

# FIAP Games — Orchestration

The Helm umbrella chart for the distributed system: shared infrastructure (PostgreSQL, RabbitMQ), the Kong API Gateway, and every service subchart.

## Quick start

**Before any `helm install`:** the chart ships no secret. Run `scripts/gen-secrets.sh` (writes `secrets.local.yaml`, git-ignored; `--tls` adds a self-signed certificate) and add `-f secrets.local.yaml` to every `helm install` below. With Compose, `make -C compose up` generates `compose/.env`. See `../documentation/spec/notes.md` 111.

```bash
kind create cluster --config kind/cluster-config.yaml
helm dependency update
helm install fiap-games . -f secrets.local.yaml
```

The full journey (clone, secrets, install, verify, a purchase in the browser, the notification it produces) is in [`GETTING_STARTED.md`](https://github.com/tc2-fiap/documentation/blob/main/getting-started/GETTING_STARTED.md) in the `documentation` repo (`../documentation/getting-started/GETTING_STARTED.md` if cloned as a sibling). It is written in Portuguese.

## Running on a cluster other than kind

`kind` is only the default, not a requirement. The chart runs on any Kubernetes; what is `kind`-specific is how the gateway is exposed (a node labeled `ingress-ready` publishing host port 80) and the Calico step. Pick how Kong is reached with `kong.expose.mode` (and tell Grafana the same address with `monitoring.grafana.rootUrl`). Images come from GHCR, so there is no `kind load` step. Always point at the intended cluster explicitly (`KUBECONFIG=...` / `--kube-context`): do not merge a throwaway cluster into a kubeconfig that also holds real ones.

| Cluster | `kong.expose.mode` | Reached at |
|---|---|---|
| kind (default) | `hostPort` | `http://localhost` |
| k3s, Docker Desktop, cloud | `loadBalancer` | `http://localhost` / the LB address (`kubectl get svc -n fiap-games kong`) |
| minikube, bare clusters | `nodePort` | `http://$(minikube ip):30080` (minikube) or `http://NODE_IP:30080` |
| anything, nothing exposed | `clusterIP` | `kubectl port-forward -n fiap-games svc/kong 8080:80` → `http://localhost:8080` |

**k3s** (a real cluster as a host service, no container-in-container; needs `sudo` for the install):

```bash
curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="--disable traefik --write-kubeconfig-mode 644" sh -
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml          # only for this shell
kubectl get nodes                                      # wait for Ready
helm dependency update
helm install fiap-games . -f secrets.local.yaml --set kong.expose.mode=loadBalancer
kubectl wait --namespace fiap-games --for=condition=ready pod --all --timeout=300s
scripts/smoke.sh http://localhost
# remove it later:  /usr/local/bin/k3s-uninstall.sh
```

(`--disable traefik` frees port 80, which k3s's built-in ServiceLB then publishes for Kong. k3s enforces `NetworkPolicy` itself, so no Calico step.)

> **If `postgres` or `mongo` crash-loop** (logs say `could not signal for checkpoint: Permission denied`, or the pod prints nothing), **or a .NET service restarts by itself with exit code 139**: your host's AppArmor is stacking the container runtime's default profile, and a container there cannot signal its own processes (seen on Ubuntu 26.04, kernel 7.0, with k3s; `kind` pods are not affected). Test: `kubectl run t --image=alpine --rm -it --restart=Never -- sh -c 'sleep 9 & kill $!'` — `Permission denied` means this is you. Add `--set global.appArmorUnconfined=true` to the install: it runs `postgres`, `mongo`, the .NET services, `sqs-bridge` and the local runner without that profile (off by default). Details in `../documentation/spec/notes.md` 103 and 120.

**minikube:**

```bash
minikube start --cni=calico                           # a CNI that enforces NetworkPolicy
helm install fiap-games . -f secrets.local.yaml --set kong.expose.mode=nodePort \
  --set monitoring.grafana.rootUrl=http://$(minikube ip):30080/grafana/
scripts/smoke.sh http://$(minikube ip):30080
```

`scripts/smoke.sh` is the same end-to-end check for every environment: gateway JWT rules, catalog and Redis cache, MongoDB reviews, Prometheus/Grafana, and a purchase that has to cross RabbitMQ and end `Paid`. See `../documentation/spec/notes.md` 103.

## Running without Kubernetes (Docker Compose)

`compose/` runs the whole system on plain Docker Compose when no cluster is at hand: the same published images, the same service names, and the same Kong routes, Prometheus targets and Grafana dashboard. Those three are **generated from this chart's own templates** by `compose/render.sh` (it needs `helm`, or just Docker), so the Compose setup cannot drift from the Kubernetes one.

```bash
cd compose
make up        # render the config, then `docker compose up --wait` → http://localhost  (and /grafana)
make smoke     # the same scripts/smoke.sh used for Kubernetes
make down      # stop, keep the data      |   make clean  # stop and delete the data
```

Everything has a working local default; copy `.env.example` to `.env` only to override (for example `GATEWAY_PORT=8080` if port 80 is taken). Serverless notifications are an add-on: `make local-aws` starts a local SQS, DynamoDB and function runner next to the system (no account), and `docker compose --profile aws up -d` points the bridge and the reader at real AWS (values in `.env.example`). See [Notifications](#notifications-who-processes-them-local-lambda-or-both).

What it does **not** cover, because only Kubernetes can show it: probes, `securityContext`, NetworkPolicies and `platform-api` (the admin System Health page needs the Kubernetes API). Use a cluster for those. RabbitMQ runs as its own `rabbitmq` user here: the image's start-as-root-then-switch-user path fails on hosts where containers cannot signal their own processes (see the AppArmor note above and `../documentation/spec/notes.md` 103).

## Inspect the running system

Everything lives in the `fiap-games` namespace:

```bash
kubectl get pods -n fiap-games -o wide     # every pod: status, node, IP, restarts
kubectl get all -n fiap-games              # + Deployments, Services, ReplicaSets
kubectl get pods -n fiap-games -w          # live, updates as pods start/restart
```

Expect 14 pods once fully up (15 when the Lambda path is on real AWS, `global.notifications.processor=lambda` or `both`; 18 with `global.aws.local.enabled=true`, which also adds `elasticmq`, `dynamodb-local` and `notifications-function-local`; see below): Postgres, RabbitMQ, MongoDB, Redis, Prometheus, Grafana, Kong, the five always-on backend services (users, catalog, orders, payments, notifications) plus platform-api, and the frontend — see `GETTING_STARTED.md` §4 for what a healthy vs. unhealthy result looks like. Each is labeled `app=<service-name>` (`app=orders-api`, `app=frontend`, etc.), which is also the fastest way to tail one service's logs or drop into its shell without typing the full pod name (the trailing hash changes on every restart/redeploy):

```bash
kubectl logs -n fiap-games -l app=orders-api --tail=100 -f
kubectl describe pod -n fiap-games -l app=payments-api    # full detail: image, env, events, restart reason
kubectl exec -n fiap-games -it deploy/orders-api -- sh
```

If you have [`k9s`](https://k9scli.io/) installed, `k9s -n fiap-games` gives a live, updating terminal dashboard over all of the above — pods, logs, and shell access from one screen, no separate commands needed.

## What's here

```
Chart.yaml        # umbrella chart — depends on all six service subcharts
values.yaml        # Postgres roles/schemas, RabbitMQ, JWT keys, admin and player seeds (no values: `scripts/gen-secrets.sh` generates the secrets), Resend key
templates/          # namespace, Postgres, RabbitMQ, Kong (gateway config), admin/resend Secrets
kind/               # local cluster config
charts/             # resolved subchart archives (generated by `helm dependency update`)
```

Each backend and frontend repo owns its own subchart under its own `k8s/` directory; this repo only composes them.

## API Gateway (Kong)

Kong is the system's only entry point (`templates/kong/`), running DB-less: its routes and policies are one declarative file, rendered into the `kong-declarative-config` Secret, versioned here. It validates the JWT (RS256, public key only; reads the token from the `fiap_session` cookie or the `Authorization` header) on every `/api/*` route except `/api/users/{config,register,login}` and `/api/payments/webhooks`, then routes to the right service; the services still validate the token themselves. It also applies a per-IP rate limit and a correlation id. See `../documentation/spec/notes.md` 99.

## Observability — option A (Prometheus + Grafana)

**Chosen stack: open source, Prometheus + Grafana, deployed from Kubernetes manifests** (`templates/monitoring/`), not a managed APM. `users-api` and `catalog-api` expose Prometheus metrics (`prometheus-net`, `/metrics`, reachable only from Prometheus: Kong has no route to it and a NetworkPolicy enforces it). Prometheus scrapes both every 5 s; Grafana ships with the datasource and the **FIAP Games — HTTP** dashboard already provisioned (`files/dashboards/fiap-games-http.json`): request rate (total, per service, per status code), latency p50/p95/p99, and 5xx error rate.

Open it at `http://localhost/grafana` (user `admin`, password `monitoring.grafana.adminPassword` in `values.yaml`). Prometheus itself is not exposed; for ad-hoc queries: `kubectl port-forward -n fiap-games svc/prometheus 9090`. See `../documentation/spec/notes.md` 101.

## Polyglot persistence and cache

`templates/mongo/` (MongoDB, `catalog-api`'s game reviews) and `templates/redis/` (distributed cache for `catalog-api`), each reachable only from `catalog-api`. See `../documentation/spec/notes.md` 100.

## Notifications: who processes them (local, Lambda or both)

One setting, `global.notifications.processor`, decides who handles the welcome and purchase notifications (it becomes the `Notifications__Processor` environment variable of `notifications-api`):

| Value | What happens | Needs |
|---|---|---|
| `local` (default) | `notifications-api` consumes the events from RabbitMQ, "sends" the e-mail (to its log, `Email__Provider=console`) and stores the notification in its own Postgres schema | nothing outside the cluster |
| `lambda` | `sqs-bridge` forwards the events to SQS; [`notifications-function`](https://github.com/tc2-fiap/notifications-function) processes them and writes DynamoDB; `notifications-api` only reads it | SQS, DynamoDB and the function: either the local ones (`global.aws.local.enabled=true`) or real AWS (`global.aws.*` / `aws.*`) |
| `both` | both of the above, so every event shows up twice, once from each processor — for comparing them | the same as `lambda` |

Every notification carries a **`source`**: `local` (`notifications-api` in the cluster), `lambda` (the function on AWS) or `lambda-local` (the same function on the local stand-in). The admin screens show it as a badge ("Local (cluster)", "AWS Lambda", "Lambda local") and a filter, so you can see exactly where each one was processed.

For `lambda` and `both` the AWS side runs in one of two places. Both give the same result in the admin screens; switching is another `helm upgrade`.

### `lambda` with a local AWS side (no account)

```bash
helm upgrade --install fiap-games . -f secrets.local.yaml --reset-then-reuse-values \
  --set global.notifications.processor=lambda \
  --set global.aws.local.enabled=true
```

The chart then starts three more pods (`templates/aws/local.yaml`): `elasticmq` (SQS), `dynamodb-local` (DynamoDB, data on a volume) and `notifications-function-local`, the runner of [`notifications-function`](https://github.com/tc2-fiap/notifications-function), which creates the queue, the dead-letter queue and the two tables on start and feeds the queue to the real function code. `sqs-bridge` and `notifications-api` get the emulators' URLs through their ConfigMaps (`Sqs__ServiceUrl`, `DynamoLocal__ServiceUrl`); the AWS Secret holds a placeholder `local` key pair. NetworkPolicies for the three pods are part of the template.

| Value | Default | Meaning |
|---|---|---|
| `global.aws.local.enabled` | `false` | run the AWS side inside the cluster |
| `global.aws.local.queueName` | `fiap-notifications` | work queue (the dead-letter queue is `<queueName>-dlq`) |
| `global.aws.local.notificationsTable` | `fiap-notifications` | table `notifications-api` reads |
| `global.aws.local.userProjectionsTable` | `fiap-user-projections` | the function's user projections |
| `global.aws.local.sqsUrl` | `http://elasticmq:9324` | local SQS endpoint |
| `global.aws.local.dynamoUrl` | `http://dynamodb-local:8000` | local DynamoDB endpoint |
| `awsLocal.elasticmqImage` | `softwaremill/elasticmq-native:latest` | |
| `awsLocal.dynamodbImage` | `amazon/dynamodb-local:latest` | |
| `awsLocal.runnerImage` | `ghcr.io/tc2-fiap/notifications-function-local:latest` | |

The local stack starts whenever `global.aws.local.enabled=true`, whatever the processor, and may coexist with the real AWS settings (`global.aws.queueUrl`, `global.aws.notificationsTable`, `aws.*`). Docker Compose has the same thing as `make -C compose local-aws`.

### Where new notifications go, and what the admin screen lists

Two separate settings. `global.notifications.processor` (`local`, `lambda` or `both`) says who processes, and `global.notifications.lambdaTarget` says which Lambda variant receives the new notifications:

| `global.notifications.lambdaTarget` | The `sqs-bridge` sends to |
|---|---|
| `auto` (default) | the local queue when `global.aws.local.enabled=true` and no `global.aws.queueUrl` is set; otherwise the real queue |
| `aws` | the real queue (`global.aws.queueUrl`, `aws.bridge.*`) |
| `local` | ElasticMQ (needs `global.aws.local.enabled=true`; the chart refuses otherwise) |

What the admin screen can **list** does not depend on either setting. `notifications-api` reads every source that is configured, and each has its own tab: PostgreSQL (`local`, always), DynamoDB Local (`lambda-local`, with `global.aws.local.enabled=true`) and DynamoDB on AWS (`lambda`, with `global.aws.notificationsTable` and `aws.reader.*`). A source that is not configured or cannot be read says why on its tab; one that no longer receives new notifications keeps its history.

### `lambda` on real AWS

Deploy `notifications-function` first (step by step in [`AWS_DEPLOY_WALKTHROUGH.md`](https://github.com/tc2-fiap/documentation/blob/main/technical-assessment/AWS_DEPLOY_WALKTHROUGH.md)), then:

```bash
helm upgrade --install fiap-games . -f secrets.local.yaml -f ~/aws-real.values.yaml --reset-then-reuse-values \
  --set global.notifications.processor=lambda \
  --set global.aws.region=us-east-2 \
  --set global.aws.queueUrl=$QUEUE_URL \
  --set global.aws.notificationsTable=$TABLE
kubectl -n fiap-games rollout restart deploy/sqs-bridge deploy/notifications-api
```

The two key pairs belong to two different IAM users with one permission each (the bridge can only send to the queue; `notifications-api` can only read the table). Keep them out of git and out of the shell history: use a values file outside the repo (`~/aws-real.values.yaml`); the walkthrough shows how to create it without printing the keys, and how to get `$QUEUE_URL` and `$TABLE`. A missing value fails at render time with a message saying which one. Use your AWS account's assigned region (`global.aws.region`, default `us-east-2`). The whole AWS sequence, in order, is in [`AWS_DEPLOY_WALKTHROUGH`](https://github.com/tc2-fiap/documentation/blob/main/technical-assessment/AWS_DEPLOY_WALKTHROUGH.md).

### Switching and checking

`local` is the default: `helm install fiap-games . -f secrets.local.yaml` with nothing else set. Switching is just another `helm upgrade` with a different value: `sqs-bridge` only exists in `lambda`/`both`, and `notifications-api` reads Postgres in every mode (it writes to it only in `local`/`both`). After a `helm upgrade` that changes ConfigMaps or Secrets, restart the pods that read them (`kubectl -n fiap-games rollout restart deploy/sqs-bridge deploy/notifications-api`): Kubernetes does not. Use `--reset-then-reuse-values` (not `--reuse-values`) so new chart defaults are merged in; the plain flag ignores a value the chart gained since the last install. A cluster created before the local flow came back needs the `notifications` role in Postgres (its init script only runs on the first start of the database): either recreate the Postgres volume or create the role by hand with the same statements as `templates/postgres/configmap-init.yaml`.

`scripts/smoke.sh` checks the processor you expect: `EXPECT_NOTIFICATIONS=local|lambda|lambda-local|both|both-local scripts/smoke.sh http://localhost:30080` (the k3s gateway; on Compose, `http://localhost`) looks for the purchase and welcome notifications with that `source` (`lambda` is real AWS, `lambda-local` the local stand-in, `both` is `local` + `lambda`, `both-local` is `local` + `lambda-local`; `1` means `lambda`). Without it the script runs 50 checks; with `EXPECT_NOTIFICATIONS=lambda-local` it runs 52 (the two notification checks are added). The *Notification sources* step lists the three sources and, with `EXPECT_NOTIFICATIONS`, also checks that the expected one is available, receiving new notifications and carrying the right `origin`. See `../documentation/spec/notes.md` 102 and 106.

## Renaming the namespace

Every manifest — `templates/namespace.yaml` and every service's `Deployment`/`Service`/`ConfigMap` across all six subcharts, plus Kong — templates its `namespace:` from one place, `values.yaml`'s `global.namespace` (default `fiap-games`). Change that one value and reinstall:

```yaml
# values.yaml
global:
  namespace: my-new-namespace
```

```bash
helm uninstall fiap-games -n fiap-games   # the old namespace isn't renamed or deleted automatically
helm install fiap-games . -n my-new-namespace --create-namespace
```

No other file needs editing — every subchart already reads `{{ .Values.global.namespace }}` rather than hardcoding it. Two other things are also named `fiap-games` but are independent of this value and unaffected by changing it: the **kind cluster** name (`kind/cluster-config.yaml`) and the **Helm release/chart** name (`Chart.yaml`, the `fiap-games` in `helm install fiap-games .` above) — rename those too, separately, only if you want full naming consistency.

## Documentation

The full project documentation — specification, decision record, architecture, and this getting-started guide — lives in the `documentation` repo, a repo of its own: [`github.com/tc2-fiap/documentation`](https://github.com/tc2-fiap/documentation) (or `../documentation/` if you have it cloned as a sibling) — not in this repo (`notes.md` 34, 44, 49).

## Context

Academic project (FIAP). See [`README.md`](https://github.com/tc2-fiap/documentation/blob/main/README.md) in the `documentation` repo for the full picture of the repositories.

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

See `../documentation/getting-started/GETTING_STARTED.en-US.md` if you already have the `documentation` repo cloned as a sibling, or [github.com/tc2-fiap/documentation](https://github.com/tc2-fiap/documentation/blob/main/getting-started/GETTING_STARTED.en-US.md) ([pt-BR](https://github.com/tc2-fiap/documentation/blob/main/getting-started/GETTING_STARTED.pt-BR.md)) otherwise, for the full prerequisite list, verification steps, and a complete demo walkthrough (register, buy a game, watch `Pending → Paid`, admin audit trail).

## Running on a cluster other than kind

`kind` is only the default, not a requirement. The chart runs on any Kubernetes; what is `kind`-specific is how the gateway is exposed (a node labeled `ingress-ready` publishing host port 80) and the Calico step. Pick how Kong is reached with `kong.expose.mode` (and tell Grafana the same address with `monitoring.grafana.rootUrl`). Images come from GHCR, so there is no `kind load` step. Always point at the intended cluster explicitly (`KUBECONFIG=...` / `--kube-context`): do not merge a throwaway cluster into a kubeconfig that also holds real ones.

| Cluster | `kong.expose.mode` | Reached at |
|---|---|---|
| kind (default) | `hostPort` | `http://localhost` |
| k3s, Docker Desktop, cloud | `loadBalancer` | `http://localhost` / the LB address (`kubectl get svc -n fiap-games kong`) |
| minikube, bare clusters | `nodePort` | `http://<node-ip>:30080` |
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

> **If `postgres` or `mongo` crash-loop** (logs say `could not signal for checkpoint: Permission denied`, or the pod prints nothing): your host's AppArmor is stacking the container runtime's default profile, and a container there cannot signal its own processes (seen on Ubuntu 26.04, kernel 7.0, with k3s; `kind` pods are not affected). Test: `kubectl run t --image=alpine --rm -it --restart=Never -- sh -c 'sleep 9 & kill $!'` — `Permission denied` means this is you. Add `--set global.appArmorUnconfined=true` to the install. Details in `../documentation/spec/notes.md` 103.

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

Everything has a working local default; copy `.env.example` to `.env` only to override (for example `GATEWAY_PORT=8080` if port 80 is taken). `docker compose --profile aws up -d` adds the serverless notifications (see `.env.example`).

What it does **not** cover, because only Kubernetes can show it: probes, `securityContext`, NetworkPolicies and `platform-api` (the admin System Health page needs the Kubernetes API). Use a cluster for those. RabbitMQ runs as its own `rabbitmq` user here: the image's start-as-root-then-switch-user path fails on hosts where containers cannot signal their own processes (see the AppArmor note above and `../documentation/spec/notes.md` 103).

## Inspect the running system

Everything lives in the `fiap-games` namespace:

```bash
kubectl get pods -n fiap-games -o wide     # every pod: status, node, IP, restarts
kubectl get all -n fiap-games              # + Deployments, Services, ReplicaSets
kubectl get pods -n fiap-games -w          # live, updates as pods start/restart
```

Expect 14 pods once fully up (15 when the Lambda path is on, `global.notifications.processor=lambda` or `both`, see below): Postgres, RabbitMQ, MongoDB, Redis, Prometheus, Grafana, Kong, the five always-on backend services (users, catalog, orders, payments, notifications) plus platform-api, and the frontend — see `GETTING_STARTED.md` §4 for what a healthy vs. unhealthy result looks like. Each is labeled `app=<service-name>` (`app=orders-api`, `app=frontend`, etc.), which is also the fastest way to tail one service's logs or drop into its shell without typing the full pod name (the trailing hash changes on every restart/redeploy):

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
| `lambda` | `sqs-bridge` forwards the events to SQS; the [`notifications-function`](https://github.com/tc2-fiap/notifications-function) Lambda processes them and writes DynamoDB; `notifications-api` only reads it | an AWS account and the `global.aws.*` / `aws.*` values below |
| `both` | both of the above, so every event shows up twice, once from each processor — for comparing them | the same as `lambda` |

Every notification carries a **`source`** (`local` or `lambda`), which the admin screens show as a badge and a filter, so you can see exactly where each one was processed.

```bash
# local: the default, nothing to set
helm install fiap-games . -f secrets.local.yaml

# lambda (or both): deploy notifications-function first (its README is the step-by-step), then
helm upgrade --install fiap-games . --reset-then-reuse-values \
  --set global.notifications.processor=lambda \
  --set global.aws.queueUrl=<QueueUrl output> \
  --set global.aws.notificationsTable=<NotificationsTableName output> \
  --set aws.bridge.accessKeyId=... --set aws.bridge.secretAccessKey=... \
  --set aws.reader.accessKeyId=... --set aws.reader.secretAccessKey=...
```

Switching is just another `helm upgrade` with a different value: `sqs-bridge` and the AWS Secret only exist in `lambda`/`both`, and `notifications-api` connects to Postgres only in `local`/`both`. Use `--reset-then-reuse-values` (not `--reuse-values`) so new chart defaults are merged in; the plain flag ignores a value the chart gained since the last install. A cluster created before the local flow came back needs the `notifications` role in Postgres (its init script only runs on the first start of the database): either recreate the Postgres volume or create the role by hand with the same statements as `templates/postgres/configmap-init.yaml`.

The whole AWS sequence, in order, is in [`AWS_DEPLOY_WALKTHROUGH`](https://github.com/tc2-fiap/documentation/blob/main/technical-assessment/AWS_DEPLOY_WALKTHROUGH.en-US.md); use your AWS account's assigned region (`global.aws.region`, default `us-east-2`). The two key pairs belong to two different IAM users with one permission each (the bridge can only send to the queue; `notifications-api` can only read the table). Keep them out of git — use `--set` or a values file outside the repo. A missing value fails at render time with a message saying which one.

`scripts/smoke.sh` checks the processor you expect: `EXPECT_NOTIFICATIONS=local|lambda|both scripts/smoke.sh <url>` (`1` means `lambda`) looks for the purchase and welcome notifications with that `source`. See `../documentation/spec/notes.md` 102 and 106.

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

Academic project (FIAP). See [`README.en-US.md`](https://github.com/tc2-fiap/documentation/blob/main/README.en-US.md) in the `documentation` repo for the full eight-repo picture.

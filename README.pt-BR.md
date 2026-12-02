[English](README.en-US.md) · **Português**

# FIAP Games — Orchestration

O chart Helm guarda-chuva do sistema distribuído: infraestrutura compartilhada (PostgreSQL, RabbitMQ), o API Gateway Kong e todos os subcharts de serviço.

## Início rápido

**Antes de qualquer `helm install`:** o chart não traz nenhum segredo. Rode `scripts/gen-secrets.sh` (escreve `secrets.local.yaml`, fora do git; `--tls` junta um certificado autoassinado) e some `-f secrets.local.yaml` a cada `helm install` abaixo. No Compose, `make -C compose up` gera o `compose/.env`. Ver `../documentation/spec/notes.md` 111.

```bash
kind create cluster --config kind/cluster-config.yaml
helm dependency update
helm install fiap-games . -f secrets.local.yaml
```

Veja `../documentation/getting-started/GETTING_STARTED.pt-BR.md` se você já tem o repositório `documentation` clonado como irmão, ou [github.com/tc2-fiap/documentation](https://github.com/tc2-fiap/documentation/blob/main/getting-started/GETTING_STARTED.pt-BR.md) ([English](https://github.com/tc2-fiap/documentation/blob/main/getting-started/GETTING_STARTED.en-US.md)) caso contrário, para a lista completa de pré-requisitos, os passos de verificação e um passo a passo completo de demonstração (cadastro, compra de um jogo, observar `Pending → Paid`, trilha de auditoria de admin).

## Rodando em um cluster que não seja o kind

O `kind` é só o padrão, não uma exigência. O chart roda em qualquer Kubernetes; o que é específico do `kind` é a forma de expor o gateway (um nó com o label `ingress-ready` publicando a porta 80 do host) e o passo do Calico. Escolha como o Kong é alcançado com `kong.expose.mode` (e informe o mesmo endereço ao Grafana com `monitoring.grafana.rootUrl`). As imagens vêm do GHCR, então não há passo de `kind load`. Aponte sempre explicitamente para o cluster pretendido (`KUBECONFIG=...` / `--kube-context`): não misture um cluster descartável num kubeconfig que também guarda clusters reais.

| Cluster | `kong.expose.mode` | Acessado em |
|---|---|---|
| kind (padrão) | `hostPort` | `http://localhost` |
| k3s, Docker Desktop, nuvem | `loadBalancer` | `http://localhost` / o endereço do LB (`kubectl get svc -n fiap-games kong`) |
| minikube, clusters simples | `nodePort` | `http://<ip-do-nó>:30080` |
| qualquer um, nada exposto | `clusterIP` | `kubectl port-forward -n fiap-games svc/kong 8080:80` → `http://localhost:8080` |

**k3s** (um cluster de verdade como serviço do host, sem contêiner dentro de contêiner; precisa de `sudo` na instalação):

```bash
curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="--disable traefik --write-kubeconfig-mode 644" sh -
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml          # só neste shell
kubectl get nodes                                      # espere Ready
helm dependency update
helm install fiap-games . -f secrets.local.yaml --set kong.expose.mode=loadBalancer
kubectl wait --namespace fiap-games --for=condition=ready pod --all --timeout=300s
scripts/smoke.sh http://localhost
# para remover depois:  /usr/local/bin/k3s-uninstall.sh
```

(`--disable traefik` libera a porta 80, que o ServiceLB embutido do k3s então publica para o Kong. O k3s aplica `NetworkPolicy` por conta própria, então não há passo de Calico.)

> **Se `postgres` ou `mongo` ficarem em crash-loop** (o log diz `could not signal for checkpoint: Permission denied`, ou o pod não imprime nada): o AppArmor do seu host está empilhando o perfil padrão do runtime de contêineres, e um contêiner ali não consegue sinalizar os próprios processos (visto no Ubuntu 26.04, kernel 7.0, com k3s; os pods do `kind` não são afetados). Teste: `kubectl run t --image=alpine --rm -it --restart=Never -- sh -c 'sleep 9 & kill $!'` — `Permission denied` significa que é o seu caso. Acrescente `--set global.appArmorUnconfined=true` na instalação. Detalhes em `../documentation/spec/notes.md` 103.

**minikube:**

```bash
minikube start --cni=calico                           # um CNI que aplica NetworkPolicy
helm install fiap-games . -f secrets.local.yaml --set kong.expose.mode=nodePort \
  --set monitoring.grafana.rootUrl=http://$(minikube ip):30080/grafana/
scripts/smoke.sh http://$(minikube ip):30080
```

O `scripts/smoke.sh` é a mesma verificação ponta a ponta para todo ambiente: regras de JWT do gateway, catálogo e cache Redis, avaliações no MongoDB, Prometheus/Grafana, e uma compra que precisa atravessar o RabbitMQ e terminar `Paid`. Ver `../documentation/spec/notes.md` 103.

## Rodando sem Kubernetes (Docker Compose)

O `compose/` roda o sistema inteiro em Docker Compose puro quando não há um cluster à mão: as mesmas imagens publicadas, os mesmos nomes de serviço e as mesmas rotas do Kong, alvos do Prometheus e dashboard do Grafana. Esses três são **gerados a partir dos próprios templates deste chart** pelo `compose/render.sh` (precisa de `helm`, ou só de Docker), então o Compose não consegue divergir do Kubernetes.

```bash
cd compose
make up        # gera a configuração e faz `docker compose up --wait` → http://localhost  (e /grafana)
make smoke     # o mesmo scripts/smoke.sh usado no Kubernetes
make down      # para, mantém os dados      |   make clean  # para e apaga os dados
```

Tudo tem um padrão local que funciona; copie `.env.example` para `.env` só para sobrescrever (por exemplo `GATEWAY_PORT=8080` se a porta 80 estiver ocupada). `docker compose --profile aws up -d` acrescenta as notificações serverless (veja o `.env.example`).

O que ele **não** cobre, porque só o Kubernetes mostra: probes, `securityContext`, NetworkPolicies e o `platform-api` (a página System Health do admin precisa da API do Kubernetes). Use um cluster para isso. O RabbitMQ roda aqui como o próprio usuário `rabbitmq`: o caminho da imagem "começar como root e trocar de usuário" falha em hosts onde contêineres não conseguem sinalizar os próprios processos (veja a nota de AppArmor acima e `../documentation/spec/notes.md` 103).

## Inspecionar o sistema em execução

Tudo vive no namespace `fiap-games`:

```bash
kubectl get pods -n fiap-games -o wide     # todo pod: status, node, IP, reinícios
kubectl get all -n fiap-games              # + Deployments, Services, ReplicaSets
kubectl get pods -n fiap-games -w          # ao vivo, atualiza conforme os pods sobem/reiniciam
```

Espere 14 pods quando tudo estiver de pé (15 quando o caminho da Lambda está ligado, `global.notifications.processor=lambda` ou `both`, veja abaixo): Postgres, RabbitMQ, MongoDB, Redis, Prometheus, Grafana, Kong, os cinco serviços de backend sempre ligados (users, catalog, orders, payments, notifications) mais o platform-api, e os serviços de backend e o frontend — veja `GETTING_STARTED.md` §4 para o que é um resultado saudável vs. não saudável. Cada um tem o label `app=<nome-do-serviço>` (`app=orders-api`, `app=frontend`, etc.), que também é a forma mais rápida de seguir os logs de um serviço ou entrar no shell dele sem digitar o nome completo do pod (o hash no final muda a cada reinício/redeploy):

```bash
kubectl logs -n fiap-games -l app=orders-api --tail=100 -f
kubectl describe pod -n fiap-games -l app=payments-api    # detalhe completo: imagem, env, eventos, motivo do reinício
kubectl exec -n fiap-games -it deploy/orders-api -- sh
```

Se tiver o [`k9s`](https://k9scli.io/) instalado, `k9s -n fiap-games` dá um dashboard de terminal ao vivo sobre tudo isso — pods, logs e acesso a shell em uma única tela, sem comandos separados.

## O que tem aqui

```
Chart.yaml        # chart guarda-chuva — depende dos seis subcharts de serviço
values.yaml        # roles/schemas do Postgres, RabbitMQ, chaves JWT, seed de admin e player (sem valores: `scripts/gen-secrets.sh` gera os segredos), chave do Resend
templates/          # namespace, Postgres, RabbitMQ, Kong (config do gateway), Secrets de admin/resend
kind/               # configuração do cluster local
charts/             # arquivos de subchart resolvidos (gerados por `helm dependency update`)
```

Cada repositório de backend e o frontend possuem seu próprio subchart sob seu próprio diretório `k8s/`; este repositório apenas os compõe.

## API Gateway (Kong)

O Kong é o único ponto de entrada do sistema (`templates/kong/`), em modo sem banco: rotas e políticas são um arquivo declarativo, renderizado no Secret `kong-declarative-config`, versionado aqui. Ele valida o JWT (RS256, só com a chave pública; lê o token do cookie `fiap_session` ou do cabeçalho `Authorization`) em toda rota `/api/*`, exceto `/api/users/{config,register,login}` e `/api/payments/webhooks`, e então roteia ao serviço certo; os serviços continuam validando o token por conta própria. Também aplica limite de requisições por IP e um id de correlação. Ver `../documentation/spec/notes.md` 99.

## Observabilidade — opção A (Prometheus + Grafana)

**Stack escolhida: código aberto, Prometheus + Grafana, implantada por manifestos Kubernetes** (`templates/monitoring/`), e não um APM gerenciado. O `users-api` e o `catalog-api` expõem métricas Prometheus (`prometheus-net`, `/metrics`, acessível só pelo Prometheus: o Kong não tem rota para ele e uma NetworkPolicy garante isso). O Prometheus coleta ambos a cada 5 s; o Grafana já vem com o datasource e o dashboard **FIAP Games — HTTP** provisionados (`files/dashboards/fiap-games-http.json`): taxa de requisições (total, por serviço, por status code), latência p50/p95/p99 e taxa de erros 5xx.

Abra em `http://localhost/grafana` (usuário `admin`, senha `monitoring.grafana.adminPassword` no `values.yaml`). O Prometheus em si não é exposto; para consultas avulsas: `kubectl port-forward -n fiap-games svc/prometheus 9090`. Ver `../documentation/spec/notes.md` 101.

## Persistência poliglota e cache

`templates/mongo/` (MongoDB, avaliações de jogos do `catalog-api`) e `templates/redis/` (cache distribuído do `catalog-api`), cada um acessível só pelo `catalog-api`. Ver `../documentation/spec/notes.md` 100.

## Notificações: quem processa (local, Lambda ou os dois)

Uma única configuração, `global.notifications.processor`, decide quem trata as notificações de boas-vindas e de compra (ela vira a variável de ambiente `Notifications__Processor` do `notifications-api`):

| Valor | O que acontece | Precisa de |
|---|---|---|
| `local` (padrão) | o `notifications-api` consome os eventos do RabbitMQ, "envia" o e-mail (para o log dele, `Email__Provider=console`) e guarda a notificação no próprio schema do Postgres | nada fora do cluster |
| `lambda` | o `sqs-bridge` encaminha os eventos para a SQS; a Lambda [`notifications-function`](https://github.com/tc2-fiap/notifications-function) os processa e escreve no DynamoDB; o `notifications-api` só lê | uma conta AWS e os valores `global.aws.*` / `aws.*` abaixo |
| `both` | os dois acima, então cada evento aparece duas vezes, uma de cada processador — para compará-los | o mesmo que `lambda` |

Toda notificação carrega um **`source`** (`local` ou `lambda`), que as telas do admin mostram como selo e como filtro, para você ver exatamente onde cada uma foi processada.

```bash
# local: o padrão, nada a configurar
helm install fiap-games . -f secrets.local.yaml

# lambda (ou both): implante a notifications-function antes (o README dela é o passo a passo), depois
helm upgrade --install fiap-games . --reset-then-reuse-values \
  --set global.notifications.processor=lambda \
  --set global.aws.queueUrl=<saída QueueUrl> \
  --set global.aws.notificationsTable=<saída NotificationsTableName> \
  --set aws.bridge.accessKeyId=... --set aws.bridge.secretAccessKey=... \
  --set aws.reader.accessKeyId=... --set aws.reader.secretAccessKey=...
```

Trocar de modo é só outro `helm upgrade` com outro valor: o `sqs-bridge` e o Secret da AWS só existem em `lambda`/`both`, e o `notifications-api` só conecta no Postgres em `local`/`both`. Use `--reset-then-reuse-values` (não `--reuse-values`) para que os novos padrões do chart sejam incorporados; a opção simples ignora um valor que o chart ganhou depois da última instalação. Um cluster criado antes de o fluxo local voltar precisa da role `notifications` no Postgres (o script de init só roda na primeira subida do banco): recrie o volume do Postgres ou crie a role à mão com os mesmos comandos de `templates/postgres/configmap-init.yaml`.

A sequência completa da AWS, em ordem, está em [`AWS_DEPLOY_WALKTHROUGH`](https://github.com/tc2-fiap/documentation/blob/main/technical-assessment/AWS_DEPLOY_WALKTHROUGH.pt-BR.md); use a região atribuída à sua conta AWS (`global.aws.region`, padrão `us-east-2`). Os dois pares de chaves pertencem a dois usuários IAM diferentes, com uma permissão cada (o bridge só envia para a fila; o `notifications-api` só lê a tabela). Mantenha-os fora do git — use `--set` ou um arquivo de valores fora do repositório. Um valor ausente falha na renderização com uma mensagem dizendo qual.

O `scripts/smoke.sh` confere o processador esperado: `EXPECT_NOTIFICATIONS=local|lambda|both scripts/smoke.sh <url>` (`1` significa `lambda`) procura as notificações de compra e de boas-vindas com aquele `source`. Veja `../documentation/spec/notes.md` 102 e 106.

## Renomeando o namespace

Todo manifest — `templates/namespace.yaml` e o `Deployment`/`Service`/`ConfigMap` de cada serviço nos seis subcharts, além do Kong — monta seu `namespace:` a partir de um único lugar, o `global.namespace` do `values.yaml` (padrão `fiap-games`). Basta mudar esse valor e reinstalar:

```yaml
# values.yaml
global:
  namespace: meu-novo-namespace
```

```bash
helm uninstall fiap-games -n fiap-games   # o namespace antigo não é renomeado nem apagado automaticamente
helm install fiap-games . -n meu-novo-namespace --create-namespace
```

Nenhum outro arquivo precisa ser editado — todo subchart já lê `{{ .Values.global.namespace }}` em vez de deixar o valor fixo. Duas outras coisas também se chamam `fiap-games`, mas são independentes desse valor e não são afetadas ao alterá-lo: o nome do **cluster kind** (`kind/cluster-config.yaml`) e o nome do **release/chart Helm** (`Chart.yaml`, o `fiap-games` em `helm install fiap-games .` acima) — renomeie essas duas também, separadamente, só se quiser consistência total de nomes.

## Documentação

A documentação completa do projeto — especificação, registro de decisões, arquitetura e este guia de primeiros passos — vive no repositório `documentation`, um repositório próprio: [`github.com/tc2-fiap/documentation`](https://github.com/tc2-fiap/documentation) (ou `../documentation/` se você o tiver clonado como irmão) — não neste repositório (`notes.md` 34, 44, 49).

## Contexto

Projeto acadêmico (FIAP). Veja [`README.pt-BR.md`](https://github.com/tc2-fiap/documentation/blob/main/README.pt-BR.md) no repositório `documentation` para a visão completa dos oito repositórios.

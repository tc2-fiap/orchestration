[English](README.en-US.md) · **Português**

# FIAP Games — Orchestration

O chart Helm guarda-chuva do sistema distribuído: infraestrutura compartilhada (PostgreSQL, RabbitMQ), o API Gateway Kong e todos os subcharts de serviço.

## Início rápido

```bash
kind create cluster --config kind/cluster-config.yaml
helm dependency update
helm install fiap-games .
```

Veja `../documentation/getting-started/GETTING_STARTED.pt-BR.md` se você já tem o repositório `documentation` clonado como irmão, ou [github.com/tc2-fiap/documentation](https://github.com/tc2-fiap/documentation/blob/main/getting-started/GETTING_STARTED.pt-BR.md) ([English](https://github.com/tc2-fiap/documentation/blob/main/getting-started/GETTING_STARTED.en-US.md)) caso contrário, para a lista completa de pré-requisitos, os passos de verificação e um passo a passo completo de demonstração (cadastro, compra de um jogo, observar `Pending → Paid`, trilha de auditoria de admin).

## Inspecionar o sistema em execução

Tudo vive no namespace `fiap-games`:

```bash
kubectl get pods -n fiap-games -o wide     # todo pod: status, node, IP, reinícios
kubectl get all -n fiap-games              # + Deployments, Services, ReplicaSets
kubectl get pods -n fiap-games -w          # ao vivo, atualiza conforme os pods sobem/reiniciam
```

Espere 13 pods quando tudo estiver de pé (15 com as notificações AWS opcionais abaixo): Postgres, RabbitMQ, MongoDB, Redis, Prometheus, Grafana, Kong, os quatro serviços de backend sempre ligados (users, catalog, orders, payments) mais o platform-api, e os serviços de backend e o frontend — veja `GETTING_STARTED.md` §4 para o que é um resultado saudável vs. não saudável. Cada um tem o label `app=<nome-do-serviço>` (`app=orders-api`, `app=frontend`, etc.), que também é a forma mais rápida de seguir os logs de um serviço ou entrar no shell dele sem digitar o nome completo do pod (o hash no final muda a cada reinício/redeploy):

```bash
kubectl logs -n fiap-games -l app=orders-api --tail=100 -f
kubectl describe pod -n fiap-games -l app=payments-api    # detalhe completo: imagem, env, eventos, motivo do reinício
kubectl exec -n fiap-games -it deploy/orders-api -- sh
```

Se tiver o [`k9s`](https://k9scli.io/) instalado, `k9s -n fiap-games` dá um dashboard de terminal ao vivo sobre tudo isso — pods, logs e acesso a shell em uma única tela, sem comandos separados.

## O que tem aqui

```
Chart.yaml        # chart guarda-chuva — depende dos seis subcharts de serviço
values.yaml        # roles/schemas do Postgres, RabbitMQ, segredo JWT, seed de admin, chave do Resend
templates/          # namespace, Postgres, RabbitMQ, Kong (config do gateway), Secrets de admin/resend
kind/               # configuração do cluster local
charts/             # arquivos de subchart resolvidos (gerados por `helm dependency update`)
```

Cada repositório de backend e o frontend possuem seu próprio subchart sob seu próprio diretório `k8s/`; este repositório apenas os compõe.

## API Gateway (Kong)

O Kong é o único ponto de entrada do sistema (`templates/kong/`), em modo sem banco: rotas e políticas são um arquivo declarativo, renderizado no Secret `kong-declarative-config`, versionado aqui. Ele valida o JWT (HS256, mesmo segredo de assinatura do `users-api`) em toda rota `/api/*`, exceto `/api/users/{config,register,login}` e `/api/payments/webhooks`, e então roteia ao serviço certo; os serviços continuam validando o token por conta própria. Também aplica limite de requisições por IP e um id de correlação. Ver `../documentation/spec/notes.md` 99.

## Observabilidade — opção A (Prometheus + Grafana)

**Stack escolhida: código aberto, Prometheus + Grafana, implantada por manifestos Kubernetes** (`templates/monitoring/`), e não um APM gerenciado. O `users-api` e o `catalog-api` expõem métricas Prometheus (`prometheus-net`, `/metrics`, acessível só pelo Prometheus: o Kong não tem rota para ele e uma NetworkPolicy garante isso). O Prometheus coleta ambos a cada 5 s; o Grafana já vem com o datasource e o dashboard **FIAP Games — HTTP** provisionados (`files/dashboards/fiap-games-http.json`): taxa de requisições (total, por serviço, por status code), latência p50/p95/p99 e taxa de erros 5xx.

Abra em `http://localhost/grafana` (usuário `admin`, senha `monitoring.grafana.adminPassword` no `values.yaml`). O Prometheus em si não é exposto; para consultas avulsas: `kubectl port-forward -n fiap-games svc/prometheus 9090`. Ver `../documentation/spec/notes.md` 101.

## Persistência poliglota e cache

`templates/mongo/` (MongoDB, avaliações de jogos do `catalog-api`) e `templates/redis/` (cache distribuído do `catalog-api`), cada um acessível só pelo `catalog-api`. Ver `../documentation/spec/notes.md` 100.

## Notificações serverless (opcional, AWS)

Os e-mails de boas-vindas e de compra são enviados por uma AWS Lambda, a [`notifications-function`](https://github.com/tc2-fiap/notifications-function), alimentada a partir do RabbitMQ pelo `sqs-bridge`. Ela exige uma conta AWS, então vem **desligada por padrão**: um `helm install` simples funciona sem conta na nuvem, não envia e-mails e apenas não tem notificações na tela de auditoria do admin. Para ligar, implante primeiro a stack SAM daquele repositório (o README dele é o passo a passo) e então:

```bash
helm install fiap-games . \
  --set global.aws.enabled=true \
  --set global.aws.queueUrl=<saída QueueUrl> \
  --set global.aws.notificationsTable=<saída NotificationsTableName> \
  --set aws.bridge.accessKeyId=... --set aws.bridge.secretAccessKey=... \
  --set aws.reader.accessKeyId=... --set aws.reader.secretAccessKey=...
```

Os dois pares de chaves pertencem a dois usuários IAM diferentes, com uma permissão cada (o bridge só envia para a fila; o `notifications-api` só lê a tabela). Mantenha-os fora do git — use `--set` ou um arquivo de valores fora do repositório. Um valor ausente falha na renderização com uma mensagem dizendo qual. Isso acrescenta dois pods (`sqs-bridge`, `notifications-api`). Ver `../documentation/spec/notes.md` 102.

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

#!/usr/bin/env bash
# End-to-end smoke test against a running FIAP Games gateway — the SAME script for every way of
# running the system (docker compose, kind, k3s, minikube, any cluster), so "works in compose" and "works in
# Kubernetes" mean the same checks passed.
#
#   scripts/smoke.sh [base_url]          default http://localhost
#
# It goes through Kong only (the single entry point), exactly like a browser would, and covers:
# the gateway's JWT rules, the catalog (Postgres + Redis), reviews (MongoDB), observability
# (Prometheus scraping, Grafana dashboard) and the event-driven purchase flow (RabbitMQ): a fresh
# user registers, buys a game, and the order must reach Paid on its own. Needs only bash and curl.
set -uo pipefail

BASE="${1:-http://localhost}"
BASE="${BASE%/}"
WAIT_SECONDS="${WAIT_SECONDS:-240}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@fiapgames.local}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-Admin-Dev-2026!}"
GRAFANA_USER="${GRAFANA_USER:-admin}"
GRAFANA_PASSWORD="${GRAFANA_PASSWORD:-grafana-dev-password}"

pass=0; fail=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; fail=$((fail+1)); }
step() { printf '\n%s\n' "$1"; }
check(){ # description, expected, actual
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected $2, got $3)"; fi
}
code() { curl -s -o /dev/null -m 20 -w '%{http_code}' "$@"; }
body() { curl -s -m 20 "$@"; }
json_str() { sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p" | head -1; }   # first "key":"value"

step "Gateway up at $BASE (waiting up to ${WAIT_SECONDS}s for the whole system to come up)"
deadline=$((SECONDS + WAIT_SECONDS))
until [ "$(code "$BASE/api/users/config")" = "200" ]; do
  [ $SECONDS -ge $deadline ] && { bad "gateway/users-api did not answer 200 on /api/users/config in ${WAIT_SECONDS}s"; echo; echo "RESULT: $pass passed, $fail failed"; exit 1; }
  sleep 3
done
ok "Kong → users-api answers on a public route"
check "Kong → frontend serves /" 200 "$(code "$BASE/")"

step "Gateway JWT rules"
check "no token on a protected route → 401" 401 "$(code "$BASE/api/catalog")"
check "garbage token → 401" 401 "$(code -H 'Authorization: Bearer not.a.jwt' "$BASE/api/catalog")"
check "admin route without token → 401" 401 "$(code "$BASE/api/platform/admin/pods")"

step "Login (users-api via Kong)"
ADMIN_TOKEN="$(body -X POST -H 'Content-Type: application/json' -d "{\"email\":\"$ADMIN_EMAIL\",\"password\":\"$ADMIN_PASSWORD\"}" "$BASE/api/users/login" | json_str accessToken)"
[ -n "$ADMIN_TOKEN" ] && ok "seeded admin logs in and receives a JWT" || { bad "seeded admin login returned no token"; }
AUTH=(-H "Authorization: Bearer $ADMIN_TOKEN")

step "Catalog (Postgres + Redis cache)"
CATALOG="$(body "${AUTH[@]}" "$BASE/api/catalog?pageSize=5")"
GAME_ID="$(printf '%s' "$CATALOG" | json_str id)"
[ -n "$GAME_ID" ] && ok "catalog list returns seeded games (first: $GAME_ID)" || bad "catalog list returned no games"
check "same list a second time (served from the cache) → 200" 200 "$(code "${AUTH[@]}" "$BASE/api/catalog?pageSize=5")"
check "unknown game → 404" 404 "$(code "${AUTH[@]}" "$BASE/api/catalog/00000000-0000-0000-0000-000000000000")"

step "Reviews (MongoDB)"
if [ -n "$GAME_ID" ]; then
  R="$BASE/api/catalog/$GAME_ID/reviews"
  check "PUT my review → 200" 200 "$(code -X PUT "${AUTH[@]}" -H 'Content-Type: application/json' -d '{"rating":5,"comment":"smoke test"}' "$R/mine")"
  check "rating 9 is rejected → 400" 400 "$(code -X PUT "${AUTH[@]}" -H 'Content-Type: application/json' -d '{"rating":9}' "$R/mine")"
  SUMMARY="$(body "${AUTH[@]}" "$R/summary")"
  case "$SUMMARY" in *'"reviewCount":'*) ok "summary reports a review count and average ($SUMMARY)";; *) bad "summary malformed: $SUMMARY";; esac
  check "review on an unknown game → 404" 404 "$(code -X PUT "${AUTH[@]}" -H 'Content-Type: application/json' -d '{"rating":4}' "$BASE/api/catalog/00000000-0000-0000-0000-000000000000/reviews/mine")"
fi

step "Observability"
METRICS="$(body "$BASE/metrics")"
case "$METRICS" in *http_request_duration_seconds*) bad "/metrics is reachable through the gateway (it must not be)";; *) ok "/metrics is not exposed through the gateway";; esac
check "Grafana answers under /grafana" 200 "$(code "$BASE/grafana/api/health")"
GAUTH=(-u "$GRAFANA_USER:$GRAFANA_PASSWORD")
case "$(body "${GAUTH[@]}" "$BASE/grafana/api/search?query=FIAP")" in *"FIAP Games"*) ok "dashboard 'FIAP Games — HTTP' is provisioned";; *) bad "dashboard not found in Grafana";; esac
up=0
for _ in $(seq 1 12); do   # Prometheus scrapes every 5s; give it a moment after startup
  up="$(body "${GAUTH[@]}" "$BASE/grafana/api/datasources/proxy/uid/prometheus/api/v1/targets" | grep -o '"health":"up"' | wc -l)"
  [ "$up" -ge 2 ] && break; sleep 5
done
[ "$up" -ge 2 ] && ok "Prometheus is scraping users-api and catalog-api ($up targets up)" || bad "Prometheus targets up: $up (expected 2)"

step "Event-driven purchase flow (RabbitMQ): register → order → payment → Paid"
EMAIL="smoke-$(date +%s)-$RANDOM@example.com"; PASSWORD='Smoke-Test-2026!xyz'
check "register a fresh user → 201" 201 "$(code -X POST -H 'Content-Type: application/json' -d "{\"name\":\"Smoke Test\",\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" "$BASE/api/users/register")"
TOKEN="$(body -X POST -H 'Content-Type: application/json' -d "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" "$BASE/api/users/login" | json_str accessToken)"
if [ -n "$TOKEN" ] && [ -n "$GAME_ID" ]; then
  UA=(-H "Authorization: Bearer $TOKEN")
  ORDER="$(body -X POST "${UA[@]}" -H 'Content-Type: application/json' -d "{\"gameIds\":[\"$GAME_ID\"]}" "$BASE/api/orders")"
  ORDER_ID="$(printf '%s' "$ORDER" | json_str id)"
  if [ -n "$ORDER_ID" ]; then
    ok "order placed ($ORDER_ID), starts Pending"
    status=""
    for _ in $(seq 1 30); do   # payments-api simulates a few seconds; the result returns over RabbitMQ
      status="$(body "${UA[@]}" "$BASE/api/orders/$ORDER_ID" | json_str status)"
      [ "$status" = "Paid" ] || [ "$status" = "Failed" ] && break; sleep 2
    done
    check "order settles on its own and is Paid (payment event crossed RabbitMQ)" Paid "$status"
    case "$(body "${UA[@]}" "$BASE/api/library")" in *"$GAME_ID"*) ok "the game appears in the user's library";; *) bad "game missing from the library";; esac

    # Optional: the notifications chain. EXPECT_NOTIFICATIONS says which processor must have handled the
    # purchase and the registration: local (notifications-api itself, stored in Postgres), lambda
    # (sqs-bridge -> SQS -> Lambda -> DynamoDB) or both; "1" is kept as an alias for lambda. Each
    # notification carries a "source" ("local" | "lambda"), which is what is checked here, together with
    # the order id (purchase) or the fresh user's e-mail (welcome). With EmailProvider=console the e-mail
    # itself only goes to the logs; what is proven is that it was processed, recorded and readable.
    case "${EXPECT_NOTIFICATIONS:-0}" in
      1|lambda) SOURCES="lambda" ;;
      local)    SOURCES="local" ;;
      both)     SOURCES="local lambda" ;;
      *)        SOURCES="" ;;
    esac
    if [ -n "$SOURCES" ]; then
      step "Notifications (processed by: ${SOURCES// / + })"
      for src in $SOURCES; do
        for kind in PurchaseConfirmation Welcome; do
          found=""
          for _ in $(seq 1 40); do   # up to ~2 min: the Lambda path has an SQS batching window and a cold start
            if [ "$kind" = PurchaseConfirmation ]; then
              out="$(body "${AUTH[@]}" "$BASE/api/notifications?orderId=$ORDER_ID")"
            else
              out="$(body "${AUTH[@]}" "$BASE/api/notifications/admin?type=Welcome&pageSize=100")"
            fi
            # One object per line, then the row must be this kind, this user/order and this source.
            if printf '%s' "$out" | sed 's/},{/}\n{/g' | grep -F "\"type\":\"$kind\"" | grep -F "\"source\":\"$src\"" | grep -qE "$EMAIL|$ORDER_ID"; then found=1; break; fi
            sleep 3
          done
          [ -n "$found" ] && ok "$kind notification processed by '$src' and read back through notifications-api" || bad "no $kind notification from '$src' appeared within ~2 min (local: notifications-api logs; lambda: the DLQ and the Lambda's CloudWatch logs)"
        done
      done
    fi
  else
    bad "order was not created: $ORDER"
  fi
else
  bad "could not log the fresh user in (or no game to buy); skipping the purchase flow"
fi

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

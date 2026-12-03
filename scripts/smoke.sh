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
# user registers, buys a game, and the order must reach Paid on its own. Then, as the web app uses reviews: the
# "bought it" tag, masked author names, the async rating average, sort/filter by rating and admin moderation.
# Needs only bash and curl.
set -uo pipefail

BASE="${1:-http://localhost}"
BASE="${BASE%/}"
WAIT_SECONDS="${WAIT_SECONDS:-240}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@fiapgames.local}"
GRAFANA_USER="${GRAFANA_USER:-admin}"
# No default secret exists: the generated ones are read from secrets.local.yaml / compose/.env (notes.md 111)
. "$(dirname "${BASH_SOURCE[0]}")/lib-credentials.sh"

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
ADMIN_TOKEN="$(body -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d "{\"email\":\"$ADMIN_EMAIL\",\"password\":\"$ADMIN_PASSWORD\"}" "$BASE/api/users/login" | json_str accessToken)"
[ -n "$ADMIN_TOKEN" ] && ok "seeded admin logs in and receives a JWT" || { bad "seeded admin login returned no token"; }
AUTH=(-H "Authorization: Bearer $ADMIN_TOKEN")

step "Browser session (HttpOnly cookie, notes.md 111)"
JAR="$(mktemp)"
LOGIN_HEADERS="$(curl -s -D - -o "$JAR.body" -m 20 -c "$JAR" -X POST -H 'Content-Type: application/json' -d "{\"email\":\"$ADMIN_EMAIL\",\"password\":\"$ADMIN_PASSWORD\"}" "$BASE/api/users/login")"
printf '%s' "$LOGIN_HEADERS" | grep -qi '^set-cookie: fiap_session=.*httponly' && ok "login sets the fiap_session cookie as HttpOnly" || bad "login did not set an HttpOnly fiap_session cookie"
printf '%s' "$LOGIN_HEADERS" | grep -qi '^set-cookie: fiap_session=.*samesite=strict' && ok "the cookie is SameSite=Strict" || bad "the cookie is not SameSite=Strict"
grep -q '"accessToken":"' "$JAR.body" && bad "the login body hands the token to scripts" || ok "the login body does not carry the token"
check "the cookie alone authenticates GET /api/users/me → 200" 200 "$(code -b "$JAR" "$BASE/api/users/me")"
check "a cookie write without X-Requested-With (CSRF) → 403" 403 "$(code -b "$JAR" -X POST "$BASE/api/users/logout")"
check "a cookie write flagged cross-site → 403" 403 "$(code -b "$JAR" -X POST -H 'X-Requested-With: fiap-web' -H 'Sec-Fetch-Site: cross-site' "$BASE/api/users/logout")"
check "logout from the app (with X-Requested-With) → 204" 204 "$(code -b "$JAR" -c "$JAR" -X POST -H 'X-Requested-With: fiap-web' "$BASE/api/users/logout")"
check "the revoked/cleared session is refused → 401" 401 "$(code -b "$JAR" "$BASE/api/users/me")"
rm -f "$JAR" "$JAR.body"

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
# Prometheus scrapes the gateway and the five instrumented services (users, catalog, orders, payments, notifications).
EXPECT_SCRAPE_TARGETS="${EXPECT_SCRAPE_TARGETS:-6}"
up=0; down=0
for _ in $(seq 1 12); do   # Prometheus scrapes every 5s; give it a moment after startup
  targets="$(body "${GAUTH[@]}" "$BASE/grafana/api/datasources/proxy/uid/prometheus/api/v1/targets")"
  up="$(printf '%s' "$targets" | grep -o '"health":"up"' | wc -l)"; down="$(printf '%s' "$targets" | grep -o '"health":"down"' | wc -l)"
  [ "$up" -ge "$EXPECT_SCRAPE_TARGETS" ] && [ "$down" -eq 0 ] && break; sleep 5
done
[ "$up" -ge "$EXPECT_SCRAPE_TARGETS" ] && [ "$down" -eq 0 ] && ok "Prometheus is scraping the gateway and the services ($up targets up, none down)" || bad "Prometheus targets: $up up, $down down (expected $EXPECT_SCRAPE_TARGETS up)"
leak=""
for svc in users catalog orders payments notifications; do
  case "$(body "$BASE/api/$svc/metrics")" in *http_request_duration_seconds*|*fiapgames_*) leak="$leak $svc";; esac
done
[ -z "$leak" ] && ok "no service's /metrics is reachable through the gateway" || bad "/metrics reachable through the gateway for:$leak"
for uid in fiap-games-http fiap-games-gateway fiap-games-runtime fiap-games-business; do
  case "$(body "${GAUTH[@]}" "$BASE/grafana/api/dashboards/uid/$uid")" in *'"uid":"'$uid'"'*) ok "dashboard '$uid' is provisioned";; *) bad "dashboard '$uid' is missing";; esac
done
prom() { # PromQL -> first sample value ("" when there is none)
  body "${GAUTH[@]}" -G "$BASE/grafana/api/datasources/proxy/uid/prometheus/api/v1/query" --data-urlencode "query=$1" | sed -n 's/.*"value":\[[0-9.]*,"\([0-9.eE+-]*\)"\].*/\1/p' | head -1
}

step "Event-driven purchase flow (RabbitMQ): register → order → payment → Paid"
EMAIL="smoke-$(date +%s)-$RANDOM@example.com"; PASSWORD='Smoke-Test-2026!xyz'
check "register a fresh user → 201" 201 "$(code -X POST -H 'Content-Type: application/json' -d "{\"name\":\"Smoke Test\",\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" "$BASE/api/users/register")"
TOKEN="$(body -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" "$BASE/api/users/login" | json_str accessToken)"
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

    # Reviews as the web app uses them: the "bought it" tag, reviewers' names from users-api, the average that is
    # recomputed by an event, sorting/filtering the catalog by rating, and admin moderation (notes.md 108).
    step "Reviews: purchase tag, author names, async average, rating sort and filter, moderation"
    R="$BASE/api/catalog/$GAME_ID/reviews"
    # There is no GET /mine: the list leads with the viewer's own review, so "mine" is the first object of the list.
    ADMIN_AUTH_HEADER="Authorization: Bearer $ADMIN_TOKEN"; USER_AUTH_HEADER="Authorization: Bearer $TOKEN"
    first_review_of() { body -H "$1" "$2?pageSize=100" | sed 's/},{/}\n{/g' | head -1; }
    # A second, uninvolved player: what everyone else sees (the author, unlike them, still sees their own removed review).
    EMAIL_B="smoke-b-$(date +%s)-$RANDOM@example.com"
    code -X POST -H 'Content-Type: application/json' -d "{\"name\":\"Other Player\",\"email\":\"$EMAIL_B\",\"password\":\"$PASSWORD\"}" "$BASE/api/users/register" >/dev/null
    TOKEN_B="$(body -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d "{\"email\":\"$EMAIL_B\",\"password\":\"$PASSWORD\"}" "$BASE/api/users/login" | json_str accessToken)"
    UB=(-H "Authorization: Bearer $TOKEN_B")
    MINE="$(body -X PUT "${UA[@]}" -H 'Content-Type: application/json' -d '{"rating":3,"comment":"bought it, it is fine"}' "$R/mine")"
    REVIEW_ID="$(printf '%s' "$MINE" | json_str id)"
    case "$MINE" in *'"purchased":true'*) ok "the buyer's review is tagged as bought (orders-api confirmed the Paid order)";; *) bad "buyer's review not tagged bought: $MINE";; esac
    # Whether the admin bought this game depends on what was done by hand on the cluster, so only require that orders-api
    # answered (true or false, not unknown). The "not bought" case is proven below with a fresh user.
    case "$(first_review_of "$ADMIN_AUTH_HEADER" "$R")" in *'"purchased":false'*|*'"purchased":true'*) ok "the admin's review (first in their own list) carries a definite bought / not bought tag";; *) bad "admin review has no definite purchase tag (orders-api did not answer?)";; esac
    LIST="$(body "${UA[@]}" "$R?pageSize=100")"
    case "$LIST" in *'"authorName":"Smoke T."'*) ok "the author's name comes from users-api, masked (first name + initial)";; *) bad "no masked author name in the list";; esac
    case "$LIST" in *"$EMAIL"*|*'@example.com'*) bad "an e-mail leaked into the reviews list";; *) ok "no e-mail appears in the reviews list";; esac
    summary_count() { body "${UA[@]}" "$R/summary" | sed -n 's/.*"reviewCount":\([0-9]*\).*/\1/p'; }
    game_count()    { body "${UA[@]}" "$BASE/api/catalog/$GAME_ID" | sed -n 's/.*"ratingCount":\([0-9]*\).*/\1/p'; }
    caught_up=""
    for _ in $(seq 1 15); do   # the event is asynchronous: the game's own count must catch up with the reviews
      [ -n "$(summary_count)" ] && [ "$(summary_count)" = "$(game_count)" ] && { caught_up=1; break; }; sleep 2
    done
    [ -n "$caught_up" ] && ok "the game's rating count caught up with the reviews (the review event recomputed it)" || bad "game ratingCount ($(game_count)) never matched the summary ($(summary_count))"
    # (the list is one JSON line: take the FIRST ratingCount, i.e. the top item, not the greedy last one)
    FIRST_COUNT="$(body "${UA[@]}" "$BASE/api/catalog?sortBy=rating&sortDir=desc&pageSize=100" | grep -o '"ratingCount":[0-9]*' | head -1 | grep -o '[0-9]*$')"
    [ "${FIRST_COUNT:-0}" -gt 0 ] && ok "sorting by rating (best first) puts a rated game on top" || bad "rating sort did not put a rated game first (ratingCount=$FIRST_COUNT)"
    case "$(body "${UA[@]}" "$BASE/api/catalog?minRating=1&pageSize=100")" in *'"ratingCount":0'*) bad "minRating=1 still lists an unrated game";; *'"id":'*) ok "minRating=1 lists only rated games";; *) bad "minRating=1 returned nothing";; esac
    case "$(body "${UA[@]}" "$BASE/api/catalog?minRating=6&pageSize=100")" in *'"totalCount":0'*) ok "minRating=6 (above any possible average) lists nothing";; *) bad "minRating=6 returned games";; esac
    check "a player cannot moderate a review → 403" 403 "$(code -X DELETE "${UA[@]}" -H 'Content-Type: application/json' -d '{"reasonCode":"Spam","note":"x"}' "$R/$REVIEW_ID")"
    check "an admin needs a reason to remove a review → 400" 400 "$(code -X DELETE "${AUTH[@]}" -H 'Content-Type: application/json' -d '{"reasonCode":"Spam"}' "$R/$REVIEW_ID")"
    BEFORE="$(summary_count)"
    check "an admin removes the review with a criterion and a reason → 200" 200 "$(code -X DELETE "${AUTH[@]}" -H 'Content-Type: application/json' -d '{"reasonCode":"Spam","note":"smoke test moderation"}' "$R/$REVIEW_ID")"
    MOD="$(first_review_of "$USER_AUTH_HEADER" "$R")"
    case "$MOD" in *'"status":"Removed"'*'"reasonCode":"Spam"'*) ok "the author still sees their review first in the list, removed, with the criterion";; *) bad "author does not see the moderation: $MOD";; esac
    check "the author cannot edit a removed review → 409" 409 "$(code -X PUT "${UA[@]}" -H 'Content-Type: application/json' -d '{"rating":5,"comment":"trying again"}' "$R/mine")"
    check "the author cannot delete a removed review → 409" 409 "$(code -X DELETE "${UA[@]}" "$R/mine")"
    case "$(body "${UB[@]}" "$R?pageSize=100")" in *"$REVIEW_ID"*) bad "a removed review is still in the public list";; *) ok "a removed review is gone from everyone else's list";; esac
    [ "$(summary_count)" = "$((BEFORE - 1))" ] && ok "and it no longer counts in the summary" || bad "summary count did not drop ($BEFORE -> $(summary_count))"
    check "an admin restores it → 200" 200 "$(code -X POST "${AUTH[@]}" "$R/$REVIEW_ID/restore")"
    check "after the restore the author can edit again → 200" 200 "$(code -X PUT "${UA[@]}" -H 'Content-Type: application/json' -d '{"rating":4,"comment":"edited after the restore"}' "$R/mine")"

    # Reviewing BEFORE buying, then buying: the tag on that review must flip from "not bought" to "bought" (notes.md 109).
    GAME2_ID="$(printf '%s' "$CATALOG" | grep -o '"id":"[^"]*"' | sed -n 2p | sed 's/"id":"\([^"]*\)"/\1/')"
    if [ -n "$GAME2_ID" ] && [ "$GAME2_ID" != "$GAME_ID" ]; then
      R2="$BASE/api/catalog/$GAME2_ID/reviews"
      case "$(body -X PUT "${UA[@]}" -H 'Content-Type: application/json' -d '{"rating":2,"comment":"reviewed before buying"}' "$R2/mine")" in
        *'"purchased":false'*) ok "a review written before buying is tagged not bought";; *) bad "review before buying was not tagged false";; esac
      ORDER2="$(body -X POST "${UA[@]}" -H 'Content-Type: application/json' -d "{\"gameIds\":[\"$GAME2_ID\"]}" "$BASE/api/orders")"
      ORDER2_ID="$(printf '%s' "$ORDER2" | json_str id)"
      status2=""
      for _ in $(seq 1 30); do status2="$(body "${UA[@]}" "$BASE/api/orders/$ORDER2_ID" | json_str status)"; [ "$status2" = "Paid" ] || [ "$status2" = "Failed" ] && break; sleep 2; done
      check "the second order settles as Paid" Paid "$status2"
      flipped=""
      for _ in $(seq 1 15); do   # OrderPaidEvent is asynchronous too
        case "$(first_review_of "$USER_AUTH_HEADER" "$R2")" in *'"purchased":true'*) flipped=1; break;; esac; sleep 2
      done
      [ -n "$flipped" ] && ok "after buying, the existing review turned from not bought to bought (OrderPaidEvent)" || bad "the review is still not tagged bought after the purchase"
    fi

    # The notification sources (the three tabs of the admin screen): the endpoint answers for all three, each with a state, and
    # an unavailable one carries the reason code the screen turns into advice.
    step "Notification sources (admin tabs)"
    SRC_JSON="$(body "${AUTH[@]}" "$BASE/api/notifications/admin/sources")"
    SRC_LINES="$(printf '%s' "$SRC_JSON" | sed 's/},{/}\n{/g')"
    [ "$(printf '%s\n' "$SRC_LINES" | grep -c '"source":"')" = 3 ] && ok "/api/notifications/admin/sources lists local, lambda-local and lambda" || bad "the sources endpoint did not list three sources: $SRC_JSON"
    if printf '%s\n' "$SRC_LINES" | grep -F '"state":"disabled"' | grep -vq '"reason":"[a-z-]*"'; then bad "a source that is not available has no reason code"; else ok "every source that is not available carries a reason code"; fi

    # Optional: the notifications chain. EXPECT_NOTIFICATIONS says which processor must have handled the
    # purchase and the registration: local (notifications-api itself, stored in Postgres), lambda (sqs-bridge ->
    # SQS -> Lambda -> DynamoDB, all on AWS), lambda-local (the same chain on the local ElasticMQ / runner / DynamoDB
    # Local), or both (local + lambda) / both-local (local + lambda-local); "1" is kept as an alias for lambda. Each
    # notification carries a "source" ("local" | "lambda" | "lambda-local"), which is what is checked here, together with
    # the order id (purchase) or the fresh user's e-mail (welcome). With EmailProvider=console the e-mail
    # itself only goes to the logs; what is proven is that it was processed, recorded and readable.
    case "${EXPECT_NOTIFICATIONS:-0}" in
      1|lambda) SOURCES="lambda" ;;
      local)    SOURCES="local" ;;
      lambda-local) SOURCES="lambda-local" ;;
      both)     SOURCES="local lambda" ;;
      both-local) SOURCES="local lambda-local" ;;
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
        # The source that processed them must be listable on its own tab, and flagged as the one receiving new notifications.
        line="$(printf '%s\n' "$SRC_LINES" | grep -F "\"source\":\"$src\"" | head -1)"
        if printf '%s' "$line" | grep -qF '"state":"available"' && printf '%s' "$line" | grep -qF '"processing":true'; then ok "source '$src' is available and receiving notifications"; else bad "source '$src' should be available and processing, but: $line"; fi
        rows="$(body "${AUTH[@]}" "$BASE/api/notifications/admin?source=$src&pageSize=100")"
        if [ "$src" = local ]; then want_origin=notifications-api; else want_origin=notifications-function; fi
        printf '%s' "$rows" | grep -qF "\"origin\":\"$want_origin\"" && ok "rows of '$src' carry origin '$want_origin'" || bad "no row of '$src' with origin '$want_origin'"
      done
    fi

    # What the purchase above did must show up in Prometheus (the services count it; Prometheus scrapes every 5 s).
    step "Business metrics (the purchase above, as Prometheus sees it)"
    expect_metric() { # description, PromQL, minimum
      local v=""
      for _ in $(seq 1 12); do
        v="$(prom "$2")"
        [ -n "$v" ] && awk -v a="$v" -v m="$3" 'BEGIN{exit !(a+0>=m+0)}' && { ok "$1 (= $v)"; return; }
        sleep 5
      done
      bad "$1: got '${v:-no series}', expected at least $3"
    }
    expect_metric "users-api counted the registrations" 'sum(fiapgames_users_registrations_total{result="success"})' 1
    expect_metric "users-api counted the logins" 'sum(fiapgames_users_logins_total{result="success"})' 1
    expect_metric "orders-api counted the order" 'sum(fiapgames_orders_created_total)' 1
    expect_metric "orders-api counted it as paid" 'sum(fiapgames_orders_settled_total{status="paid"})' 1
    expect_metric "orders-api summed the revenue" 'sum(fiapgames_orders_revenue_brl_total)' 0.01
    expect_metric "payments-api counted the finalized payment" 'sum(fiapgames_payments_finalized_total)' 1
    expect_metric "catalog-api counted its cache lookups" 'sum(fiapgames_catalog_cache_requests_total)' 1
    case " $SOURCES " in *" local "*) expect_metric "notifications-api counted what it processed locally" 'sum(fiapgames_notifications_total)' 1;; esac
  else
    bad "order was not created: $ORDER"
  fi
else
  bad "could not log the fresh user in (or no game to buy); skipping the purchase flow"
fi

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

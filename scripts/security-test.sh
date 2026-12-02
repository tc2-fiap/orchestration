#!/usr/bin/env bash
# Dynamic security checks against a running FIAP Games gateway (notes.md 110). Same style as smoke.sh: only bash, curl and
# openssl, goes through the gateway like any client, and uses throwaway users. Run it ONLY against a system you own
# (the local cluster): it sends hostile requests on purpose.
#
#   scripts/security-test.sh [base_url]            default http://localhost
#   Credentials are read from secrets.local.yaml / compose/.env (scripts/lib-credentials.sh). With the public key it also
#   tries the RS256-to-HS256 "alg confusion" forgery; with the private key (a dev machine has it) it signs tokens with wrong
#   issuer/audience/expiry to prove the services reject them. Without the keys those checks are skipped.
#
# ✓ = the system behaved safely.  ✗ = FINDING (a vulnerability or a missing protection).  ~ = informational.
# Exit status is non-zero when there is at least one finding.
set -uo pipefail

BASE="${1:-http://localhost}"; BASE="${BASE%/}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@fiapgames.local}"
. "$(dirname "${BASH_SOURCE[0]}")/lib-credentials.sh"
# the old committed dev password: burned, must never work again (notes.md 111)
GRAFANA_DEV_PASSWORD="grafana-dev-password"
JWT_ISSUER="${JWT_ISSUER:-FiapGames}"
JWT_AUDIENCE="${JWT_AUDIENCE:-FiapGames.Client}"

pass=0; fail=0; info=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31m✗ FINDING\033[0m %s\n' "$1"; fail=$((fail+1)); }
note() { printf '  \033[33m~\033[0m %s\n' "$1"; info=$((info+1)); }
step() { printf '\n%s\n' "$1"; }
code() { curl -s -o /dev/null -m 20 -w '%{http_code}' "$@"; }
body() { curl -s -m 20 "$@"; }
hdrs() { curl -s -D - -o /dev/null -m 20 "$@"; }
json_str() { sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p" | head -1; }
# a status is "refused" when it is any 4xx: the point is that the request did not succeed and did not crash (5xx)
refused()  { case "$1" in 401|403|404|405|400|409|413|415|422|429) return 0;; *) return 1;; esac; }
expect_refused() { if refused "$2"; then ok "$1 → $2"; else bad "$1 → $2 (expected a 4xx refusal)"; fi; }
no_5xx()   { case "$2" in 5*) bad "$1 → $2 (a server error: unhandled input)";; *) ok "$1 → $2";; esac; }

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
mint() { # secret, header-json, payload-json  -> signed HS256 token (or an unsigned one when secret is empty)
  local h p s; h="$(printf '%s' "$2" | b64url)"; p="$(printf '%s' "$3" | b64url)"
  if [ -z "$1" ]; then printf '%s.%s.' "$h" "$p"; return; fi
  s="$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -hmac "$1" -binary | b64url)"; printf '%s.%s.%s' "$h" "$p" "$s"
}
mint_rs256() { # key.pem, header-json, payload-json -> RS256 token
  local h p s; h="$(printf '%s' "$2" | b64url)"; p="$(printf '%s' "$3" | b64url)"
  s="$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "$1" -binary | b64url)"; printf '%s.%s.%s' "$h" "$p" "$s"
}
payload_of() { local p; p="$(printf '%s' "$1" | cut -d. -f2 | tr '_-' '/+')"; while [ $((${#p} % 4)) -ne 0 ]; do p="$p="; done; printf '%s' "$p" | base64 -d 2>/dev/null; }

register_and_login() { # name -> sets USER_EMAIL, USER_TOKEN
  USER_EMAIL="sec-$1-$(date +%s)-$RANDOM@example.com"
  code -X POST -H 'Content-Type: application/json' -d "{\"name\":\"Sec $1\",\"email\":\"$USER_EMAIL\",\"password\":\"Sec-Test-2026!xyz\"}" "$BASE/api/users/register" >/dev/null
  USER_TOKEN="$(body -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d "{\"email\":\"$USER_EMAIL\",\"password\":\"Sec-Test-2026!xyz\"}" "$BASE/api/users/login" | json_str accessToken)"
}

step "Setup: an admin and two throwaway players (A and B)"
ADMIN_TOKEN="$(body -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d "{\"email\":\"$ADMIN_EMAIL\",\"password\":\"$ADMIN_PASSWORD\"}" "$BASE/api/users/login" | json_str accessToken)"
register_and_login A; A_TOKEN="$USER_TOKEN"; A_EMAIL="$USER_EMAIL"
register_and_login B; B_TOKEN="$USER_TOKEN"
if [ -z "$ADMIN_TOKEN" ] || [ -z "$A_TOKEN" ] || [ -z "$B_TOKEN" ]; then bad "could not log in the admin and two players: cannot run the checks"; echo; echo "RESULT: $pass ok, $fail findings"; exit 1; fi
ok "admin, player A and player B are logged in"
AH=(-H "Authorization: Bearer $A_TOKEN"); BH=(-H "Authorization: Bearer $B_TOKEN"); ADH=(-H "Authorization: Bearer $ADMIN_TOKEN")
A_ID="$(body "${AH[@]}" "$BASE/api/users/me" | json_str id)"; B_ID="$(body "${BH[@]}" "$BASE/api/users/me" | json_str id)"
GAME_ID="$(body "${AH[@]}" "$BASE/api/catalog?pageSize=1" | grep -o '"id":"[^"]*"' | head -1 | sed 's/"id":"\([^"]*\)"/\1/')"
ORDER_A="$(body -X POST "${AH[@]}" -H 'Content-Type: application/json' -d "{\"gameIds\":[\"$GAME_ID\"]}" "$BASE/api/orders" | json_str id)"
[ -n "$ORDER_A" ] && ok "player A placed an order ($ORDER_A) to attack from player B" || bad "player A could not place an order"

# ------------------------------------------------------------------------------------------------ authentication
step "Authentication: forged, tampered and replayed tokens"
expect_refused "no token on a protected route" "$(code "$BASE/api/catalog")"
expect_refused "a garbage token" "$(code -H 'Authorization: Bearer not.a.jwt' "$BASE/api/catalog")"
expect_refused "a non-Bearer scheme with a valid token" "$(code -H "Authorization: Basic $A_TOKEN" "$BASE/api/catalog")"
expect_refused "a token in the query string instead of the header" "$(code "$BASE/api/catalog?access_token=$A_TOKEN")"
TAMPER="$(printf '%s' "$A_TOKEN" | cut -d. -f1).$(payload_of "$A_TOKEN" | sed 's/"Player"/"Admin"/' | b64url).$(printf '%s' "$A_TOKEN" | cut -d. -f3)"
expect_refused "a Player token whose role was edited to Admin (signature kept)" "$(code -H "Authorization: Bearer $TAMPER" "$BASE/api/orders/admin")"
NONE="$(mint '' '{"alg":"none","typ":"JWT"}' "{\"sub\":\"$A_ID\",\"iss\":\"$JWT_ISSUER\",\"aud\":\"$JWT_AUDIENCE\",\"role\":\"Admin\",\"exp\":4102444800}")"
expect_refused "alg=none, unsigned, claiming Admin" "$(code -H "Authorization: Bearer $NONE" "$BASE/api/orders/admin")"
GUESS="$(mint 'secret' '{"alg":"HS256","typ":"JWT"}' "{\"sub\":\"$A_ID\",\"iss\":\"$JWT_ISSUER\",\"aud\":\"$JWT_AUDIENCE\",\"role\":\"Admin\",\"exp\":4102444800}")"
expect_refused "HS256 signed with a guessed secret, claiming Admin" "$(code -H "Authorization: Bearer $GUESS" "$BASE/api/orders/admin")"
ATTACKER_KEY="$(mktemp)"; openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$ATTACKER_KEY" 2>/dev/null
NOW=$(date +%s); FAR=$((NOW+3600)); PAST=$((NOW-3600))
claims() { printf '{"sub":"%s","iss":"%s","aud":"%s","role":"%s","jti":"%s%s","exp":%s}' "$A_ID" "$1" "$2" "$3" "$4" "$RANDOM" "$5"; }
RS='{"alg":"RS256","typ":"JWT"}'
expect_refused "RS256 signed with the attacker's own key, claiming Admin" "$(code -H "Authorization: Bearer $(mint_rs256 "$ATTACKER_KEY" "$RS" "$(claims "$JWT_ISSUER" "$JWT_AUDIENCE" Admin a $FAR)")" "$BASE/api/orders/admin")"
if [ -n "$JWT_PUBLIC_KEY_FILE" ]; then
  # alg confusion: HS256 keyed with the public key's PEM text, the classic attack on RS256 verifiers
  CONF="$(mint "$(cat "$JWT_PUBLIC_KEY_FILE")" '{"alg":"HS256","typ":"JWT"}' "$(claims "$JWT_ISSUER" "$JWT_AUDIENCE" Admin b $FAR)")"
  expect_refused "HS256 keyed with the public key (alg confusion), claiming Admin" "$(code -H "Authorization: Bearer $CONF" "$BASE/api/orders/admin")"
else
  note "public key not found: skipped the alg-confusion check"
fi
if [ -n "$JWT_PRIVATE_KEY_FILE" ]; then
  forge() { mint_rs256 "$JWT_PRIVATE_KEY_FILE" "$RS" "$1"; }
  [ "$(code -H "Authorization: Bearer $(forge "$(claims "$JWT_ISSUER" "$JWT_AUDIENCE" Player c $FAR)")" "$BASE/api/catalog")" = 200 ] && ok "control: a well-formed token signed with the real private key is accepted" || note "control token was not accepted: the claim checks below are not conclusive"
  expect_refused "a validly signed token with the wrong issuer" "$(code -H "Authorization: Bearer $(forge "$(claims evil "$JWT_AUDIENCE" Player d $FAR)")" "$BASE/api/catalog")"
  expect_refused "a validly signed token with the wrong audience" "$(code -H "Authorization: Bearer $(forge "$(claims "$JWT_ISSUER" evil Player e $FAR)")" "$BASE/api/catalog")"
  expect_refused "a validly signed but expired token" "$(code -H "Authorization: Bearer $(forge "$(claims "$JWT_ISSUER" "$JWT_AUDIENCE" Player f $PAST)")" "$BASE/api/catalog")"
else
  note "private key not found: skipped the claim checks (wrong issuer, wrong audience, expired); only users-api holds that key in the cluster, by design"
fi
rm -f "$ATTACKER_KEY"
# the cookie is the browser's credential: it must not be accepted for a write without the CSRF header, nor for a tampered value
expect_refused "a garbage value in the session cookie" "$(code -H 'Cookie: fiap_session=not.a.jwt' "$BASE/api/catalog")"
expect_refused "a cookie-authenticated write without X-Requested-With (CSRF)" "$(code -X POST -H "Cookie: fiap_session=$A_TOKEN" -H 'Content-Type: application/json' -d '{}' "$BASE/api/orders")"
LOGOUT_TOKEN="$(body -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d "{\"email\":\"$A_EMAIL\",\"password\":\"Sec-Test-2026!xyz\"}" "$BASE/api/users/login" | json_str accessToken)"
code -X POST -H "Authorization: Bearer $LOGOUT_TOKEN" "$BASE/api/users/logout" >/dev/null
expect_refused "a token reused after logout (revocation)" "$(code -H "Authorization: Bearer $LOGOUT_TOKEN" "$BASE/api/catalog")"

# ------------------------------------------------------------------------------------------------ authorization / IDOR
step "Authorization: player B against player A's data and the admin surface"
expect_refused "B reads A's order" "$(code "${BH[@]}" "$BASE/api/orders/$ORDER_A")"
expect_refused "B reads A's order events" "$(code "${BH[@]}" "$BASE/api/orders/$ORDER_A/events")"
expect_refused "B opens A's order status stream" "$(code -m 5 "${BH[@]}" "$BASE/api/orders/$ORDER_A/stream")"
expect_refused "B reads A's payment (checkout view)" "$(code "${BH[@]}" "$BASE/api/payments/checkout/$ORDER_A")"
expect_refused "B reads A's payment (admin view)" "$(code "${BH[@]}" "$BASE/api/payments/$ORDER_A")"
expect_refused "B removes a game A owns from B's library" "$(code -X DELETE "${BH[@]}" "$BASE/api/library/$GAME_ID")"
for p in /api/orders/admin /api/orders/admin/events /api/payments/admin /api/notifications/admin "/api/notifications?orderId=$ORDER_A" /api/users /api/users/admin/events "/api/users/admin/search?name=a" "/api/users/$A_ID" /api/platform/admin/pods /api/orders/version /api/users/version /api/catalog/version; do
  expect_refused "a Player reaches the admin route $p" "$(code "${BH[@]}" "$BASE$p")"
done
expect_refused "B promotes B to Admin" "$(code -X PUT "${BH[@]}" -H 'Content-Type: application/json' -d '{"role":"Admin"}' "$BASE/api/users/$B_ID/role")"
expect_refused "B deletes A's account" "$(code -X DELETE "${BH[@]}" "$BASE/api/users/$A_ID")"
expect_refused "a Player creates a game" "$(code -X POST "${BH[@]}" -H 'Content-Type: application/json' -d '{"title":"x","genre":"x","platform":"x","price":1,"releaseDate":"2020-01-01"}' "$BASE/api/catalog")"
expect_refused "a Player deletes a game" "$(code -X DELETE "${BH[@]}" "$BASE/api/catalog/$GAME_ID")"
expect_refused "a Player moderates a review" "$(code -X DELETE "${BH[@]}" -H 'Content-Type: application/json' -d '{"reasonCode":"Spam","note":"x"}' "$BASE/api/catalog/$GAME_ID/reviews/00000000-0000-0000-0000-000000000001")"
EMAIL_M="sec-mass-$(date +%s)-$RANDOM@example.com"
body -X POST -H 'Content-Type: application/json' -d "{\"name\":\"Mass\",\"email\":\"$EMAIL_M\",\"password\":\"Sec-Test-2026!xyz\",\"role\":\"Admin\",\"isAdmin\":true}" "$BASE/api/users/register" >/dev/null
MT="$(body -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d "{\"email\":\"$EMAIL_M\",\"password\":\"Sec-Test-2026!xyz\"}" "$BASE/api/users/login" | json_str accessToken)"
case "$(payload_of "$MT")" in *'"Admin"'*) bad "mass assignment: registering with role=Admin produced an Admin";; *) ok "mass assignment: registering with role=Admin still produced a Player";; esac
case "$(body "${BH[@]}" "$BASE/api/users/names?ids=$A_ID")" in *"@"*|*mail*) bad "the names route leaks an e-mail";; *) ok "the names route returns no e-mail";; esac

# ------------------------------------------------------------------------------------------------ injection / validation
step "Input handling: injection, malformed and oversized input"
no_5xx "SQL metacharacters in the catalog search" "$(code "${AH[@]}" --get --data-urlencode "title=' OR 1=1; --" "$BASE/api/catalog")"
TOTAL_ALL="$(body "${AH[@]}" "$BASE/api/catalog?pageSize=100" | grep -o '"totalCount":[0-9]*' | head -1)"
TOTAL_PCT="$(body "${AH[@]}" --get --data-urlencode 'title=%' "$BASE/api/catalog?pageSize=100" | grep -o '"totalCount":[0-9]*' | head -1)"
if [ "$TOTAL_PCT" = "$TOTAL_ALL" ] && [ -n "$TOTAL_ALL" ]; then bad "LIKE wildcard injection: title=% matches every game ($TOTAL_PCT): the search text is not escaped"; else ok "title=% is taken literally (no wildcard injection)"; fi
no_5xx "a Mongo operator object where a number is expected" "$(code -X PUT "${AH[@]}" -H 'Content-Type: application/json' -d '{"rating":{"$gt":0},"comment":{"$ne":null}}' "$BASE/api/catalog/$GAME_ID/reviews/mine")"
expect_refused "a rating of 9" "$(code -X PUT "${AH[@]}" -H 'Content-Type: application/json' -d '{"rating":9}' "$BASE/api/catalog/$GAME_ID/reviews/mine")"
expect_refused "a 1001-character review comment" "$(code -X PUT "${AH[@]}" -H 'Content-Type: application/json' -d "{\"rating\":3,\"comment\":\"$(printf 'x%.0s' $(seq 1 1001))\"}" "$BASE/api/catalog/$GAME_ID/reviews/mine")"
no_5xx "malformed JSON" "$(code -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d '{"email":' "$BASE/api/users/login")"
no_5xx "a body that is not JSON" "$(code -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d 'hello' "$BASE/api/users/login")"
no_5xx "an invalid GUID in the path" "$(code "${AH[@]}" "$BASE/api/catalog/not-a-guid")"
no_5xx "a negative page" "$(code "${AH[@]}" "$BASE/api/catalog?page=-5&pageSize=-1")"
N="$(body "${AH[@]}" "$BASE/api/catalog?pageSize=100000" | grep -o '"id":"' | wc -l)"
[ "$N" -le 100 ] && ok "pageSize=100000 is capped (got $N items)" || bad "pageSize=100000 returned $N items: no cap"
IDS="$(for _ in $(seq 1 300); do printf '"%s",' "$GAME_ID"; done)"; IDS="[${IDS%,}]"
no_5xx "an order with 300 repeated game ids" "$(code -X POST "${AH[@]}" -H 'Content-Type: application/json' -d "{\"gameIds\":$IDS}" "$BASE/api/orders")"
PRICE_ORDER="$(body -X POST "${BH[@]}" -H 'Content-Type: application/json' -d "{\"gameIds\":[\"$GAME_ID\"],\"price\":0.01,\"totalPrice\":0.01}" "$BASE/api/orders")"
case "$PRICE_ORDER" in *'"totalPrice":0.01'*) bad "the client chose the price of an order";; *) ok "a client-supplied price is ignored (the server reads it from the catalog)";; esac
no_5xx "a password that is too weak" "$(code -X POST -H 'Content-Type: application/json' -d '{"name":"x","email":"weak@example.com","password":"123"}' "$BASE/api/users/register")"
BIGFILE="$(mktemp)"; { printf '{"name":"'; head -c 2000000 /dev/zero | tr '\0' 'a'; printf '"}'; } > "$BIGFILE"
expect_refused "a 2 MB request body" "$(code -X POST -H 'Content-Type: application/json' --data-binary @"$BIGFILE" "$BASE/api/users/register")"
rm -f "$BIGFILE"

# ------------------------------------------------------------------------------------------------ abuse
step "Abuse: brute force, rate limit, methods, CORS"
register_and_login L; L_EMAIL="$USER_EMAIL"
for _ in 1 2 3 4 5 6; do code -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d "{\"email\":\"$L_EMAIL\",\"password\":\"wrong-password-1\"}" "$BASE/api/users/login" >/dev/null; done
expect_refused "the right password after 6 wrong ones (account lockout)" "$(code -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d "{\"email\":\"$L_EMAIL\",\"password\":\"Sec-Test-2026!xyz\"}" "$BASE/api/users/login")"
expect_refused "the TRACE method" "$(code -X TRACE "$BASE/api/catalog")"
case "$(hdrs -H 'Origin: https://evil.example' "${AH[@]}" "$BASE/api/catalog" | tr 'A-Z' 'a-z')" in *"access-control-allow-origin"*) bad "CORS: an arbitrary Origin is allowed";; *) ok "CORS: no Access-Control-Allow-Origin for an arbitrary Origin";; esac
OPT="$(hdrs -X OPTIONS -H 'Origin: https://evil.example' -H 'Access-Control-Request-Method: DELETE' "$BASE/api/catalog" | tr 'A-Z' 'a-z')"
case "$OPT" in *"access-control-allow-origin: https://evil"*|*"access-control-allow-origin: *"*) bad "CORS preflight accepts an arbitrary origin";; *) ok "CORS preflight does not accept an arbitrary origin";; esac

# ------------------------------------------------------------------------------------------------ exposure
step "Exposure: headers, error pages, static files, internal tools"
H="$(hdrs "$BASE/")"; HL="$(printf '%s' "$H" | tr 'A-Z' 'a-z')"
for hname in content-security-policy x-content-type-options x-frame-options referrer-policy permissions-policy; do
  case "$HL" in *"$hname:"*) ok "the front page sends $hname";; *) bad "the front page does not send $hname";; esac
done
case "$H" in *"nginx/"*) bad "the front page announces the nginx version ($(printf '%s' "$H" | grep -i '^server:' | tr -d '\r'))";; *) ok "the front page does not announce a server version";; esac
API_H="$(hdrs "${AH[@]}" "$BASE/api/catalog")"
case "$(printf '%s' "$API_H" | tr 'A-Z' 'a-z')" in *"server: kestrel"*|*"x-powered-by"*|*"server: kong"*|*"via: kong"*) bad "an API response announces its stack ($(printf '%s' "$API_H" | grep -iE '^(server|x-powered-by|via):' | tr -d '\r' | tr '\n' ' '))";; *) ok "an API response does not announce its stack";; esac
ERR="$(body -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d '{"email":' "$BASE/api/users/login")"
case "$ERR" in *"Microsoft."*|*" at "*|*"StackTrace"*|*"Exception"*) bad "an error body leaks a stack trace or exception type";; *) ok "an error body leaks no stack trace";; esac
case "$(body "$BASE/swagger/index.html")" in *swagger-ui*|*"Swagger UI"*) bad "Swagger UI is reachable through the gateway";; *) ok "Swagger UI is not reachable through the gateway";; esac
expect_refused "a service's swagger.json with a valid token" "$(code "${AH[@]}" "$BASE/api/users/swagger/v1/swagger.json")"
case "$(body "$BASE/metrics")" in *http_request_duration_seconds*) bad "/metrics is reachable through the gateway";; *) ok "/metrics is not reachable through the gateway";; esac
case "$(curl -s -m 10 --path-as-is "$BASE/../../../../etc/passwd")" in *root:*:0:0*) bad "path traversal read /etc/passwd";; *) ok "path traversal does not read /etc/passwd";; esac
case "$(curl -s -m 10 --path-as-is "$BASE/%2e%2e/%2e%2e/etc/passwd")" in *root:*:0:0*) bad "encoded path traversal read /etc/passwd";; *) ok "encoded path traversal does not read /etc/passwd";; esac
case "$(body "$BASE/assets/")" in *"Index of"*) bad "directory listing is on for /assets/";; *) ok "no directory listing for /assets/";; esac
expect_refused "Grafana without credentials" "$(code "$BASE/grafana/api/dashboards/home")"
basic() { printf 'Authorization: Basic %s' "$(printf '%s' "$1" | openssl base64 -A)"; }   # a probe, not a stored credential
if [ "$(code -H "$(basic "admin:$GRAFANA_DEV_PASSWORD")" "$BASE/grafana/api/user")" = 200 ]; then bad "Grafana (public at /grafana) accepts the well-known dev password for admin"; else ok "Grafana does not accept the well-known dev password"; fi
if [ "$(code -H "$(basic "admin:admin")" "$BASE/grafana/api/user")" = 200 ]; then bad "Grafana accepts admin/admin"; else ok "Grafana does not accept admin/admin"; fi

# ------------------------------------------------------------------------------------------------ misc
step "Webhooks, enumeration"
for prov in abacatepay mercadopago; do
  c="$(code -X POST -H 'Content-Type: application/json' -d '{"event":"billing.paid","data":{"id":"fake"}}' "$BASE/api/payments/webhooks/$prov")"
  case "$c" in 2*) bad "the $prov webhook (public) accepted an unsigned payload → $c";; 5*) bad "the $prov webhook crashed on an unsigned payload → $c";; *) ok "the $prov webhook refuses an unsigned payload → $c";; esac
done
KNOWN="$(body -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d "{\"email\":\"$A_EMAIL\",\"password\":\"definitely-wrong-1A!\"}" "$BASE/api/users/login")"
UNKNOWN="$(body -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d '{"email":"no-such-user-xyz@example.com","password":"definitely-wrong-1A!"}' "$BASE/api/users/login")"
[ "$(printf '%s' "$KNOWN" | sed 's/"traceId":"[^"]*"//')" = "$(printf '%s' "$UNKNOWN" | sed 's/"traceId":"[^"]*"//')" ] \
  && ok "login says the same thing for a known and an unknown e-mail" || note "login answers differ between a known and an unknown e-mail (user enumeration)"
DUP="$(code -X POST -H 'Content-Type: application/json' -d "{\"name\":\"d\",\"email\":\"$A_EMAIL\",\"password\":\"Sec-Test-2026!xyz\"}" "$BASE/api/users/register")"
[ "$DUP" = 409 ] && note "registering an existing e-mail answers 409: it reveals that the e-mail is taken (a usual, accepted trade-off)" || ok "registering an existing e-mail does not reveal it ($DUP)"

step "Rate limiting (last, because it makes the auth routes answer 429 for a while)"
got429=0
for _ in $(seq 1 45); do [ "$(code -X POST -H 'X-Return-Token: true' -H 'Content-Type: application/json' -d '{"email":"nobody@example.com","password":"x"}' "$BASE/api/users/login")" = 429 ] && got429=1 && break; done
[ "$got429" = 1 ] && ok "the login route is rate limited (429 within 45 attempts)" || bad "45 rapid login attempts were never rate limited"

echo
echo "RESULT: $pass ok, $fail findings, $info notes"
[ "$fail" -eq 0 ]

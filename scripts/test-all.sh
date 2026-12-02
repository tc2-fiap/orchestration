#!/usr/bin/env bash
# Runs the test suites of the eight .NET projects: the six backend services, notifications-function and sqs-bridge (unit AND integration: Testcontainers starts a real Postgres, MongoDB,
# Redis and DynamoDB Local), collects line coverage and prints one table plus the aggregate.
#
#   scripts/test-all.sh                 all eight (users catalog orders payments notifications platform function bridge)
#   scripts/test-all.sh orders catalog  only these
#   MIN_SERVICE=40 MIN_TOTAL=50 scripts/test-all.sh     thresholds (defaults shown); exit 1 when under
#
# Needs only Docker (the .NET SDK runs in a container: this works on machines without dotnet). The Docker socket is
# mounted so Testcontainers can start sibling containers, and the container uses the host network to reach them. Images
# are pulled on first use (postgres, mongo, dynamodb-local, elasticmq), so turn Cloudflare WARP off first.
# Coverage excludes generated code (see each tests/*/coverlet.runsettings) and nothing else.
set -uo pipefail
cd "$(dirname "$0")/../.."   # the folder that holds the service repos

MIN_SERVICE="${MIN_SERVICE:-40}"; MIN_TOTAL="${MIN_TOTAL:-50}"
SERVICES=("$@"); [ ${#SERVICES[@]} -eq 0 ] && SERVICES=(users catalog orders payments notifications platform function bridge)
OUT="$(mktemp -d)"
# the SDK container runs as root, so the coverage files it wrote cannot be removed by us: remove them from a container too
trap 'docker run --rm -v "$OUT":/cov alpine sh -c "rm -rf /cov/*" >/dev/null 2>&1; rmdir "$OUT" 2>/dev/null' EXIT
command -v docker >/dev/null || { echo "Docker is required." >&2; exit 2; }

printf '%-22s %8s %8s %9s %8s %8s\n' service passed skipped failed covered/valid "line%"
status=0; tc=0; tv=0
for s in "${SERVICES[@]}"; do
  case "$s" in function) repo=notifications-function;; bridge) repo=sqs-bridge;; *) repo="$s-api";; esac
  proj="$(basename "$(ls -d "$repo"/tests/FiapGames.*.Tests 2>/dev/null | head -1)")"
  [ -n "$proj" ] || { echo "no test project for $s" >&2; status=1; continue; }
  log="$OUT/$s.log"
  docker run --rm --network host -v /var/run/docker.sock:/var/run/docker.sock \
    -e TESTCONTAINERS_HOST_OVERRIDE=localhost -e TESTCONTAINERS_RYUK_DISABLED=true \
    -v "$PWD/$repo":/src -v "$OUT":/cov -w "/src/tests/$proj" mcr.microsoft.com/dotnet/sdk:10.0 \
    dotnet test --collect:"XPlat Code Coverage" --settings coverlet.runsettings --results-directory "/cov/$s" >"$log" 2>&1
  summary="$(grep -E "^(Passed|Failed)!" "$log" | tail -1)"
  passed="$(sed -n 's/.*Passed: *\([0-9]*\).*/\1/p' <<<"$summary")"; skipped="$(sed -n 's/.*Skipped: *\([0-9]*\).*/\1/p' <<<"$summary")"
  failed="$(sed -n 's/.*Failed: *\([0-9]*\).*/\1/p' <<<"$summary")"
  xml="$(ls "$OUT/$s"/*/coverage.cobertura.xml 2>/dev/null | head -1)"
  if [ -z "$summary" ] || [ -z "$xml" ]; then echo "$s: the run produced no result, see below" >&2; tail -15 "$log" >&2; status=1; continue; fi
  head="$(grep -o '<coverage [^>]*' "$xml" | head -1)"
  valid="$(sed -n 's/.*lines-valid="\([0-9]*\)".*/\1/p' <<<"$head")"; cov="$(sed -n 's/.*lines-covered="\([0-9]*\)".*/\1/p' <<<"$head")"
  pct="$(awk -v c="$cov" -v v="$valid" 'BEGIN{printf "%.1f", 100*c/v}')"
  printf '%-22s %8s %8s %9s %8s %7s%%\n' "$repo" "${passed:-0}" "${skipped:-0}" "${failed:-0}" "$cov/$valid" "$pct"
  tc=$((tc+cov)); tv=$((tv+valid))
  [ "${failed:-0}" != 0 ] && status=1
  awk -v p="$pct" -v m="$MIN_SERVICE" 'BEGIN{exit !(p<m)}' && { echo "  ^ below the per-service floor of ${MIN_SERVICE}%" >&2; status=1; }
done
[ "$tv" -gt 0 ] || exit 1
total="$(awk -v c="$tc" -v v="$tv" 'BEGIN{printf "%.1f", 100*c/v}')"
printf '%-22s %8s %8s %9s %8s %7s%%\n' TOTAL "" "" "" "$tc/$tv" "$total"
awk -v p="$total" -v m="$MIN_TOTAL" 'BEGIN{exit !(p<m)}' && { echo "Aggregate coverage ${total}% is below ${MIN_TOTAL}%." >&2; status=1; }
exit $status

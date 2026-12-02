#!/usr/bin/env bash
set -Eeuo pipefail

root_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
compose=(docker compose --env-file "${HOSTING_ENV_FILE:-$root_dir/deploy/.env}" \
    -p oliveconnect-hosting -f "$root_dir/deploy/docker-compose.yml")
evidence_dir="$root_dir/report/evidence/hosting"
mkdir -p "$evidence_dir"
scratch=$(mktemp -d "$evidence_dir/.validation.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

header() {
    awk -v name="$1" 'tolower($1) == tolower(name ":") {
        sub(/^[^:]+:[ \t]*/, ""); sub(/\r$/, ""); print
    }' "$2"
}

expect() {
    if [[ "$2" != "$3" ]]; then
        printf '%s — expected %s, got %s\n' "$1" "$3" "$2" >&2
        exit 1
    fi
    printf '%s — %s\n' "$1" "${2:-<absent>}"
}

"${compose[@]}" exec -T web nginx -t
"${compose[@]}" exec -T web cat /etc/nginx/tls/fullchain.pem > "$scratch/localhost.pem"
request=(curl --fail --silent --show-error --max-time 10 --noproxy '*' --resolve localhost:443:127.0.0.1
    --cacert "$scratch/localhost.pem")
https=https://localhost
headers="$scratch/headers"
body="$scratch/body"

revision=$(git -C "$root_dir" rev-parse HEAD)
allowed_ip=$("${compose[@]}" exec -T web printenv INTRANET_ALLOWED_IP)
git -C "$root_dir" show "$revision:frontend/nginx.conf" |
    sed "s|allow 192.0.2.1/32;|allow $allowed_ip;|g" > "$scratch/expected.conf"
if ! "${compose[@]}" exec -T web cat /etc/nginx/conf.d/default.conf | cmp -s "$scratch/expected.conf" -; then
    echo 'The running Nginx configuration differs from HEAD. Rebuild the local HTTPS demo.' >&2
    exit 1
fi

printf 'OliveConnect hosting validation — %s UTC\n' "$(date -u '+%Y-%m-%d %H:%M:%S')"
printf '%s\n' "$revision"

printf '\nHTTPS redirection and HTTP/2\n'
expect 'Local HTTP listener' "$("${compose[@]}" port web 80)" '127.0.0.1:80'
expect 'Local HTTPS listener' "$("${compose[@]}" port web 443)" '127.0.0.1:443'
redirect=$(curl --silent --show-error --max-time 10 --noproxy '*' --resolve localhost:80:127.0.0.1 \
    -o /dev/null -w '%{http_code} %{redirect_url}' 'http://localhost/?demo=hosting')
expect 'HTTP redirect' "$redirect" '301 https://localhost/?demo=hosting'
expect 'HTTPS status / certificate verification result / HTTP version' \
    "$("${request[@]}" --http2 -D "$headers" -o "$body" -w '%{http_code} %{ssl_verify_result} %{http_version}' "$https/")" \
    '200 0 2'
expect 'SPA shell Cache-Control' "$(header Cache-Control "$headers")" 'no-cache'
asset=$(python3 - "$body" <<'PY'
from pathlib import Path
import re
import sys

html = Path(sys.argv[1]).read_text()
match = re.search(r'src="(/assets/[^"]+\.js)"', html)
if not match:
    sys.exit("No fingerprinted JavaScript asset found in the SPA shell")
print(match[1])
PY
)
services=$("${request[@]}" "$https/api/system/status" | python3 -c '
import json, sys
status = json.load(sys.stdin)
print(" / ".join(status[key] for key in ("api", "mongo", "redis")))
')
expect 'API / MongoDB / Redis' "$services" 'UP / UP / UP'

printf '\nVersion masking\n'
"${request[@]}" -D "$headers" -o /dev/null "$https/"
expect 'SPA Server header' "$(header Server "$headers")" 'nginx'
expect 'Missing asset HTTP status' \
    "$("${request[@]}" --no-fail -D "$headers" -o "$body" -w '%{http_code}' "$https/assets/hosting-missing.js")" '404'
expect 'Error Server header' "$(header Server "$headers")" 'nginx'
grep -q '<center>nginx</center>' "$body"
! grep -Eq 'nginx/[[:digit:]]' "$body" || exit 1
printf 'Native 404 page displays nginx without a version.\n'

printf '\nGzip compression and browser caching\n'
identity_bytes=$("${request[@]}" -H 'Accept-Encoding: identity' -D "$headers" -o /dev/null \
    -w '%{size_download}' "$https$asset")
expect 'Identity Content-Encoding' "$(header Content-Encoding "$headers")" ''
gzip_bytes=$("${request[@]}" -H 'Accept-Encoding: gzip' -D "$headers" -o /dev/null \
    -w '%{size_download}' "$https$asset")
expect 'Gzip Content-Encoding' "$(header Content-Encoding "$headers")" 'gzip'
expect 'Vary' "$(header Vary "$headers")" 'Accept-Encoding'
expect 'Asset Cache-Control' "$(header Cache-Control "$headers")" 'public, max-age=31536000, immutable'
(( gzip_bytes > 0 && gzip_bytes < identity_bytes ))
printf 'Transferred JavaScript body — %s bytes identity, %s bytes gzip\n' "$identity_bytes" "$gzip_bytes"

printf '\nAnonymous public-map proxy cache\n'
map_url="$https/api/map/public?bbox=10.70,34.70,10.90,34.90&hostingCheck=$(date +%s%N)"
"${request[@]}" -D "$headers" -o "$body" "$map_url&zoom=15"
expect 'First anonymous request' "$(header X-Cache-Status "$headers")" 'MISS'
expect 'Map Cache-Control' "$(header Cache-Control "$headers")" 'max-age=60, public'
"${request[@]}" -D "$headers" -o "$scratch/map-hit" "$map_url&zoom=15"
expect 'Repeat anonymous request' "$(header X-Cache-Status "$headers")" 'HIT'
cmp "$body" "$scratch/map-hit"
# A present non-Bearer header lets this public route respond 200 without using a real credential.
"${request[@]}" -H 'Authorization: 0' -D "$headers" -o /dev/null "$map_url&zoom=15"
expect 'Authorization present, warm cache key' "$(header X-Cache-Status "$headers")" 'BYPASS'
"${request[@]}" -H 'Authorization: 0' -D "$headers" -o /dev/null "$map_url&zoom=16"
expect 'Authorization present, new query' "$(header X-Cache-Status "$headers")" 'BYPASS'
"${request[@]}" -D "$headers" -o /dev/null "$map_url&zoom=16"
expect 'Anonymous request with new query' "$(header X-Cache-Status "$headers")" 'MISS'

printf '\nEvent stream routing\n'
expect 'Missing SSE ticket is rejected by Spring Boot' \
    "$("${request[@]}" --no-fail -D "$headers" -o "$body" -w '%{http_code}' "$https/api/events")" '401'
"${compose[@]}" exec -T api printenv ADMIN_EMAIL ADMIN_PASSWORD |
    python3 "$root_dir/deploy/tests/validate-hosting-sse.py" "$scratch/localhost.pem"

printf '\nPer-IP login rate limit\n'
request_id=$(date +%s%N)
for attempt in {1..8}; do
    status=$("${request[@]}" --no-fail -H 'Content-Type: application/json' -d '{}' \
        -D "$headers" -o "$body" -w '%{http_code}' "$https/api/auth/login?hostingCheck=$request_id")
    case "$status" in
        400) ;;
        429) break ;;
        *) printf 'Unexpected login HTTP status %s.\n' "$status" >&2; exit 1 ;;
    esac
done
expect 'Nginx login response' "$status" '429'
expect 'Rate limit Content-Type' "$(header Content-Type "$headers")" 'application/problem+json'
expect 'Rate limit response code' \
    "$(python3 -c 'import json, sys; print(json.load(sys.stdin)["code"])' < "$body")" 'RATE_LIMITED'
python3 -c 'import json, sys; print("Response detail —", json.load(sys.stdin)["detail"])' < "$body"
"${compose[@]}" exec -T web tail -n 100 /var/log/nginx/access.log | python3 -c '
import json, sys
request = "POST /api/auth/login?hostingCheck=" + sys.argv[1] + " "
for line in sys.stdin:
    if not line.startswith("{") or request not in line:
        continue
    entry = json.loads(line)
    if entry["request"].startswith(request) and entry["status"] == 429 and entry["limit_req_status"] == "REJECTED":
        print("Nginx access log — HTTP 429, limit_req_status=REJECTED")
        break
else:
    sys.exit("No matching Nginx rate-limit log entry")
' "$request_id"

printf '\nAll hosting configuration checks passed.\n'

#!/usr/bin/env bash
# Browser check: the frontend renders under the client's real Content-Security-Policy.
#
# Runs the client image (its nginx and CSP, docker/client/nginx.conf) on a private Docker network
# with a deterministic stand-in for the API (csp-mock-api.py, hostname "server"), and opens every
# route in headless Chromium. Fails when:
#   - the positive control (a page with an inline style attribute and a <style> element, served
#     with the same CSP) shows no violation: then violation detection itself is broken;
#   - any application page reports a Content-Security-Policy violation;
#   - a page does not render its expected content (it would be blank if a script was blocked);
#   - the rendered DOM contains a style attribute (the app must not need inline styles).
# Nothing is published on the host and no files are mounted.
#
#   bash scripts/tests/check-client-csp.sh <client-image>
set -euo pipefail

CLIENT_IMAGE="${1:?usage: $0 <client-image>}"
CHROME_IMAGE="${CHROME_IMAGE:-zenika/alpine-chrome:124}"
PYTHON_IMAGE="${PYTHON_IMAGE:-python:3.13-alpine}"
cd "$(dirname "${BASH_SOURCE[0]}")"

suffix="$$-$RANDOM"
net="sitepulse-csp-check-$suffix"
server="sitepulse-csp-check-api-$suffix"
client="sitepulse-csp-check-client-$suffix"

cleanup() {
  docker rm -f "$server" "$client" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker network create "$net" >/dev/null
docker run -d --name "$server" --network "$net" --network-alias server \
  "$PYTHON_IMAGE" python -u -c "$(cat csp-mock-api.py)" >/dev/null
docker run -d --name "$client" --network "$net" --network-alias client "$CLIENT_IMAGE" >/dev/null

# The positive control, served by the same nginx (so with the same CSP header).
docker exec -i "$client" sh -c 'cat > /usr/share/nginx/html/csp-control.html' <<'HTML'
<!doctype html>
<html lang="en"><head><meta charset="UTF-8"><title>CSP control</title><style>body { color: red; }</style></head>
<body><p style="color: blue">CSP positive control</p></body></html>
HTML

echo "== waiting for the client and the API stand-in"
for _ in $(seq 1 30); do
  if docker run --rm --network "$net" --entrypoint wget "$CHROME_IMAGE" -q -O /dev/null http://client/api/ready >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

echo "== browsing with headless Chromium"
# route|text that proves the page rendered
docker run --rm -i --network "$net" --entrypoint sh "$CHROME_IMAGE" -s <<'SH'
failures=0
check() { if [ "$1" = ok ]; then echo "ok   - $2"; else echo "FAIL - $2"; failures=$((failures + 1)); fi; }
browse() {
  # A hard limit per page: a hung browser must fail the check, not block CI.
  : >/tmp/dom.html
  timeout -s KILL 60 chromium-browser --headless=new --no-sandbox --disable-gpu --window-size=1440,1000 \
    --virtual-time-budget=6000 --enable-logging=stderr --v=0 --dump-dom "http://client$1" \
    </dev/null >/tmp/dom.html 2>/tmp/console.log || true
  # (stdin is /dev/null: this script itself arrives on stdin, and Chromium must not read it.)
}

browse /csp-control.html
control=$(grep -c "Content Security Policy" /tmp/console.log || true)
[ "$control" -ge 2 ] && r=ok || r=fail
check "$r" "positive control: the inline style attribute and <style> element are refused ($control violations reported)"

while IFS='|' read -r route expected; do
  browse "$route"
  violations=$(grep -c "Content Security Policy" /tmp/console.log || true)
  [ "$violations" -eq 0 ] && r=ok || r=fail
  check "$r" "$route: no CSP violations ($violations)"
  [ "$r" = ok ] || grep "Content Security Policy" /tmp/console.log | cut -c1-200 | head -3
  grep -q "$expected" /tmp/dom.html && r=ok || r=fail
  check "$r" "$route: rendered (\"$expected\")"
  grep -qi ' style="' /tmp/dom.html && r=fail || r=ok
  check "$r" "$route: no inline style attributes in the rendered DOM"
done <<'ROUTES'
/|Monitored websites
/monitors|up.example.com
/monitors/2|Check history
/monitors/3|Monitoring is paused
/incidents|Current outages
/settings|API connection
/monitors?new=1|Website URL
/no/such/page|Page not found
ROUTES

if [ "$failures" -eq 0 ]; then echo; echo "All client CSP checks passed."; else echo; echo "$failures check(s) failed."; exit 1; fi
SH

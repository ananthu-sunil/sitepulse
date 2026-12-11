#!/usr/bin/env bash
# Behavioural tests for deploy-production.sh, restore-database-secret.sh and
# lib/sitepulse-secret.sh. Run inside a throwaway Debian container as root, with
# fake aws/docker/curl binaries. Nothing real is contacted.
#
#   docker run --rm --tmpfs /run:rw,mode=755 -v "$PWD:/repo:ro" debian:12-slim \
#     bash /repo/scripts/tests/run-script-tests.sh
#   docker run --rm -v "$PWD:/repo:ro" debian:12-slim \
#     bash /repo/scripts/tests/run-script-tests.sh notmpfs
# Variables such as RC, existed, elapsed and UNIT are read inside eval'd expressions.
# shellcheck disable=SC2034
set -u

REPO="${REPO:-/repo}"
cp -R "$REPO/scripts/tests/stubs" /stubs
chmod +x /stubs/*
export PATH="/stubs:$PATH"

PW_A='p@ss/w0rd:Secret-A!'
PW_B='n3w/Passw0rd:Secret-B!'
export URL_A="postgresql://sitepulse:${PW_A}@db.example.internal:5432/sitepulse?sslmode=require"
export URL_B="postgresql://sitepulse:${PW_B}@db.example.internal:5432/sitepulse?sslmode=require"
export FAKE_DB_URL="$URL_A"
export FAKE_PW="$PW_A"
SHA=$(printf 'a%.0s' {1..40})
REG="123456789012.dkr.ecr.ap-south-2.amazonaws.com"
DEPLOY="$REPO/scripts/deploy-production.sh"
RESTORE="$REPO/scripts/restore-database-secret.sh"
LIB="$REPO/scripts/lib/sitepulse-secret.sh"
ROOT=/run/sitepulse
STABLE=$ROOT/database-url

mkdir -p /run/lock /opt/sitepulse /etc/sitepulse
echo "services: {}" > /opt/sitepulse/compose.prod.yml
rm -f /etc/sitepulse/production.env

pass=0; fail=0
ok() { # name, command...
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "PASS  $name"; pass=$((pass+1)); else echo "FAIL  $name"; fail=$((fail+1)); fi
}
okeval() { # name, expression
  if eval "$2" >/dev/null 2>&1; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1"; fail=$((fail+1)); fi
}

reset_host() { rm -rf "$ROOT" /var/lib/sitepulse; }
reset_logs() { : > /tmp/calls.log; : > /tmp/argv.log; : > /tmp/ssm-calls.log; : > /tmp/sleeps.log; }
go()      { reset_logs; MODE="$1" bash "$DEPLOY" "$SHA" ap-south-2 "$REG" >/tmp/out 2>&1; RC=$?; }
restore() { reset_logs; MODE="${1:-ok}" bash "$RESTORE" >/tmp/out 2>&1; RC=$?; }

noleak()      { ! grep -qF -e "$URL_A" -e "$URL_B" -e "$PW_A" -e "$PW_B" /tmp/out; }
noargv()      { ! grep -qF -e "$URL_A" -e "$URL_B" -e "$PW_A" -e "$PW_B" /tmp/argv.log; }
label_of()    { local c; c="$(cat "$1" 2>/dev/null)"; if [[ "$c" == "$URL_A" ]]; then echo A; elif [[ "$c" == "$URL_B" ]]; then echo B; else echo other; fi; }
stable_label(){ label_of "$STABLE"; }
meta()        { stat -c '%u:%g:%a' "$1"; }
cands()       { find "$ROOT" -maxdepth 1 -name '.database-url.*' 2>/dev/null | wc -l; }
call_block()  { grep -A2 "docker compose $1 " /tmp/calls.log | head -3; }
order() { local prev=0 n; for pat in "$@"; do n=$(grep -n -m1 -F -- "$pat" /tmp/calls.log | cut -d: -f1); [[ -n "$n" && "$n" -gt "$prev" ]] || return 1; prev=$n; done; }

if [[ "${1:-}" == "notmpfs" ]]; then
  echo "== /run/sitepulse is not memory backed"
  go ok
  okeval "deploy refused (non-zero)" '[[ $RC -ne 0 ]]'
  okeval "deploy explains the tmpfs requirement" 'grep -q "not memory backed" /tmp/out'
  okeval "deploy fetched no secret" '! grep -q "aws ssm" /tmp/calls.log'
  okeval "no docker mutation" '! grep -qE "docker login|compose (config|pull|run|up)" /tmp/calls.log'
  rm -rf "$ROOT"; mkdir -p /var/lib/sitepulse; echo 100:101 > /var/lib/sitepulse/secret-owner; echo ap-south-2 > /var/lib/sitepulse/aws-region
  restore
  okeval "restore refused (non-zero)" '[[ $RC -ne 0 ]]'
  okeval "restore explains the tmpfs requirement" 'grep -q "not memory backed" /tmp/out'
  okeval "restore fetched no secret" '! grep -q "aws ssm" /tmp/calls.log'
  okeval "no secret file written to disk" '[[ ! -e $STABLE ]]'
  echo; echo "RESULT: pass=$pass fail=$fail"; [[ $fail -eq 0 ]]; exit $?
fi

echo "== precondition: /run is tmpfs in this test container"
okeval "stat -f reports tmpfs" '[[ "$(stat -f -c %T /run)" == tmpfs ]]'

# ---------------------------------------------------------------------------
echo "== 1. first deployment on a fresh host"
reset_host
mkdir -p "$ROOT"; chmod 700 "$ROOT"
echo keep > "$ROOT/unrelated-file"
echo stale > "$ROOT/.database-url.STALE1"
export FAKE_DB_URL="$URL_A"
go ok
okeval "exit 0" '[[ $RC -eq 0 ]]'
okeval "stable secret file exists after a successful deployment" '[[ -f $STABLE ]]'
okeval "owned by the image user, mode 0400 (100:101:400)" '[[ "$(meta $STABLE)" == "100:101:400" ]]'
okeval "content is the SSM value" '[[ "$(stable_label)" == A ]]'
okeval "secret directory is root:root 0700" '[[ "$(meta $ROOT)" == "0:0:700" ]]'
okeval "non-secret state recorded (owner)" '[[ "$(cat /var/lib/sitepulse/secret-owner)" == "100:101" ]]'
okeval "non-secret state recorded (region)" '[[ "$(cat /var/lib/sitepulse/aws-region)" == "ap-south-2" ]]'
okeval "state files contain no secret" '! grep -rqF -e "$PW_A" /var/lib/sitepulse'
okeval "no candidate files left" '[[ "$(cands)" -eq 0 ]]'
okeval "stale candidate from a killed run removed" '[[ ! -e $ROOT/.database-url.STALE1 ]]'
okeval "unrelated file untouched" '[[ "$(cat $ROOT/unrelated-file)" == keep ]]'
okeval "logs say the file is kept" 'grep -q "secret file is kept" /tmp/out'
okeval "call order: ssm, config, ecr, pull, id, migrate, up, curl" 'order "aws ssm" "compose config" "aws ecr" "compose pull" "docker run" "compose run" "compose up" "curl"'
okeval "migration used the CANDIDATE file (stable did not exist yet)" 'call_block run | grep -q "path=candidate" && call_block run | grep -q "stable: missing"'
okeval "candidate was owned by the image user with correct content during migration" 'call_block run | grep -q "meta=100:101:400 content=A"'
okeval "rollout used the STABLE file" 'call_block up | grep -q "path=stable"'
okeval "first deployment forces recreation" 'grep -E "^docker compose .* up " /tmp/argv.log | grep -q -- "--force-recreate"'
okeval "DATABASE_URL never in any compose process environment" '! grep -q "db_url_in_env=YES" /tmp/calls.log'
okeval "no secret in output" noleak
okeval "no secret in any command argument" noargv

# ---------------------------------------------------------------------------
echo "== 1b. regression: first deployment when no stable secret file exists"
# Real Compose (v2.20.3 .. v5.8.1) accepts a missing secret source for `config`
# and `pull` but the Docker daemon rejects it for `run` and `up`. The stub docker
# enforces the same rule, so this fails if the script ever creates a container
# before the referenced secret file exists.
okeval "stub enforces the rule (self-test: run with a missing source fails)" \
  '! DATABASE_URL_SECRET_FILE=/nonexistent/database-url /stubs/docker compose --profile ops run migration 2>/tmp/stub-err && grep -q "bind source path does not exist" /tmp/stub-err'
reset_host
okeval "precondition: no stable secret file, no secret directory" '[[ ! -e $STABLE && ! -e $ROOT ]]'
export FAKE_DB_URL="$URL_A"
go ok
okeval "first deployment succeeds with no pre-existing secret file" '[[ $RC -eq 0 ]]'
okeval "no 'bind source path does not exist' error anywhere" '! grep -q "does not exist" /tmp/out'
okeval "config ran while the stable file did not exist (valid: Compose accepts it)" 'call_block config | grep -q "stable: missing"'
okeval "pull ran while the stable file did not exist (valid: Compose accepts it)" 'call_block pull | grep -q "stable: missing"'
okeval "migration ran against an EXISTING candidate with the final owner and mode" 'call_block run | grep -q "path=candidate" && call_block run | grep -q "referenced: meta=100:101:400 content=A"'
okeval "stable file still absent while the migration ran" 'call_block run | grep -q "stable: missing"'
okeval "rollout ran against an EXISTING promoted stable file" 'call_block up | grep -q "path=stable" && call_block up | grep -q "referenced: meta=100:101:400 content=A"'
okeval "stable file exists afterwards with correct owner, mode and content" '[[ "$(meta $STABLE)" == "100:101:400" && "$(stable_label)" == A ]]'
okeval "no candidate left" '[[ "$(cands)" -eq 0 ]]'
okeval "no secret in output or arguments" 'noleak && noargv'
okeval "fresh-host migration failure leaves nothing behind and never reaches rollout" 'reset_host; go migfail; [[ $RC -ne 0 && ! -e $STABLE && "$(cands)" -eq 0 ]] && ! grep -q "compose up" /tmp/calls.log'

# ---------------------------------------------------------------------------
echo "== 2. redeploy with an unchanged secret"
reset_host; go ok
go ok
okeval "exit 0" '[[ $RC -eq 0 ]]'
okeval "secret still present, unchanged, correct owner and mode" '[[ "$(stable_label)" == A && "$(meta $STABLE)" == "100:101:400" ]]'
okeval "no unnecessary container recreation" '! grep -E "^docker compose .* up " /tmp/argv.log | grep -q -- "--force-recreate"'
okeval "secret source never missing at any compose call" '! grep -q "stable: missing" /tmp/calls.log'

# ---------------------------------------------------------------------------
echo "== 3. secret rotation (SSM value changed)"
exec 8< "$STABLE"                       # models a running container's open mount
export FAKE_DB_URL="$URL_B"
go ok
okeval "exit 0" '[[ $RC -eq 0 ]]'
okeval "new value installed" '[[ "$(stable_label)" == B && "$(meta $STABLE)" == "100:101:400" ]]'
okeval "old file stayed in place during migration (stable = A while candidate = B)" 'call_block run | grep -q "path=candidate" && call_block run | grep -q "content=B" && call_block run | grep -q "stable: meta=100:101:400 content=A"'
okeval "secret source never missing at any compose call" '! grep -q "stable: missing" /tmp/calls.log'
okeval "an already-mounted (open) old file still reads the old value" '[[ "$(cat <&8)" == "$URL_A" ]]'
exec 8<&-
okeval "rotation forces container recreation" 'grep -E "^docker compose .* up " /tmp/argv.log | grep -q -- "--force-recreate"'
okeval "rollout used the stable file with the new value" 'call_block up | grep -q "path=stable" && call_block up | grep -q "content=B"'
okeval "no candidate files left" '[[ "$(cands)" -eq 0 ]]'
okeval "no secret in output" noleak
okeval "no secret in any command argument" noargv

# ---------------------------------------------------------------------------
echo "== 4. failures BEFORE promotion keep the existing secret and owner"
export FAKE_DB_URL="$URL_A"    # a different value is on offer; it must not be installed
for m in ssmfail ssmempty ssmbad pullfail rootimage uidmismatch migfail; do
  go $m
  okeval "$m: non-zero" '[[ $RC -ne 0 ]]'
  okeval "$m: existing secret untouched (still B, 100:101:400)" '[[ "$(stable_label)" == B && "$(meta $STABLE)" == "100:101:400" ]]'
  okeval "$m: no candidate left" '[[ "$(cands)" -eq 0 ]]'
  okeval "$m: no rollout" '! grep -q "compose up" /tmp/calls.log'
  okeval "$m: no secret in output" noleak
  okeval "$m: no secret in any command argument" noargv
done
okeval "migfail: output redacted but marker present" 'go migfail; noleak && grep -q REDACTED /tmp/out'
okeval "migfail: no post-rollout banner" '! grep -q "AFTER APPLICATION ROLLOUT" /tmp/out'

echo "== 4b. failures AFTER promotion keep the (new) secret in place"
for m in upfail notready envleak; do
  go $m
  okeval "$m: non-zero" '[[ $RC -ne 0 ]]'
  okeval "$m: secret still present with new value, correct owner/mode" '[[ "$(stable_label)" == A && "$(meta $STABLE)" == "100:101:400" ]]'
  okeval "$m: no candidate left" '[[ "$(cands)" -eq 0 ]]'
  okeval "$m: rollout banner printed" 'grep -q "AFTER APPLICATION ROLLOUT" /tmp/out'
  okeval "$m: no secret in output (incl. diagnostics)" noleak
  okeval "$m: no secret in any command argument" noargv
done
okeval "notready: diagnostics and 24 readiness attempts" 'go notready; grep -q "Last 50 log lines" /tmp/out && [[ "$(grep -c "^curl" /tmp/calls.log)" -eq 24 ]]'
okeval "envleak: detected DATABASE_URL in container environment" 'go envleak; grep -q "has DATABASE_URL in its container environment" /tmp/out'

echo "== 4c. failed first deployment on a fresh host"
reset_host
go migfail
okeval "non-zero" '[[ $RC -ne 0 ]]'
okeval "no secret file created" '[[ ! -e $STABLE ]]'
okeval "no state recorded" '[[ ! -e /var/lib/sitepulse/secret-owner ]]'
okeval "no candidate left" '[[ "$(cands)" -eq 0 ]]'
okeval "no secret in output" noleak

# ---------------------------------------------------------------------------
echo "== 5. signals during migration remove only the candidate"
reset_host; export FAKE_DB_URL="$URL_A"; go ok
export FAKE_DB_URL="$URL_B"
for sig in TERM HUP; do
  reset_logs
  MODE=hangmig bash "$DEPLOY" "$SHA" ap-south-2 "$REG" >/tmp/out 2>&1 &
  pid=$!
  for _ in $(seq 1 50); do [[ "$(cands)" -ge 1 ]] && break; /bin/sleep 0.1; done
  existed="$(cands)"
  kill -$sig $pid; wait $pid; rc=$?
  okeval "SIG$sig: candidate existed mid-migration" '[[ "$existed" -eq 1 ]]'
  okeval "SIG$sig: non-zero exit ($rc)" '[[ $rc -ne 0 ]]'
  okeval "SIG$sig: candidate removed" '[[ "$(cands)" -eq 0 ]]'
  okeval "SIG$sig: existing secret untouched (A)" '[[ "$(stable_label)" == A && "$(meta $STABLE)" == "100:101:400" ]]'
done
# SIGINT is not testable here: background jobs of a non-interactive shell start
# with SIGINT ignored, and an ignored-at-entry signal cannot be trapped.

# ---------------------------------------------------------------------------
echo "== 6. boot-time recovery (restore-database-secret.sh)"
reset_host; export FAKE_DB_URL="$URL_A"; go ok
okeval "deployment succeeded" '[[ $RC -eq 0 ]]'
rm -rf "$ROOT"            # a reboot empties tmpfs
okeval "after simulated reboot the secret is gone" '[[ ! -e $STABLE ]]'
restore
okeval "restore exit 0" '[[ $RC -eq 0 ]]'
okeval "secret recreated" '[[ -f $STABLE && "$(stable_label)" == A ]]'
okeval "correct owner and mode (100:101:400)" '[[ "$(meta $STABLE)" == "100:101:400" ]]'
okeval "secret directory is root:root 0700" '[[ "$(meta $ROOT)" == "0:0:700" ]]'
okeval "no candidate left" '[[ "$(cands)" -eq 0 ]]'
okeval "used the recorded region" 'grep -q -- "--region ap-south-2" /tmp/argv.log'
okeval "restore did not call docker at all" '! grep -q "^docker" /tmp/argv.log'
okeval "no secret in output" noleak
okeval "no secret in any command argument" noargv

echo "-- recovery picks up a rotated value"
export FAKE_DB_URL="$URL_B"; restore
okeval "restore exit 0 and file now holds B" '[[ $RC -eq 0 && "$(stable_label)" == B && "$(meta $STABLE)" == "100:101:400" ]]'

echo "-- recovery uses the recorded owner"
echo "200:201" > /var/lib/sitepulse/secret-owner; restore
okeval "file owned by recorded uid:gid" '[[ "$(meta $STABLE)" == "200:201:400" ]]'
echo "100:101" > /var/lib/sitepulse/secret-owner

echo "-- recovery on a host with no recorded deployment"
reset_host; restore
okeval "exit 0, nothing to restore" '[[ $RC -eq 0 ]] && grep -q "nothing to restore" /tmp/out'
okeval "no AWS call and no files created" '! grep -q "aws" /tmp/calls.log && [[ ! -e $ROOT ]]'

echo "-- SSM unavailable at boot"
reset_host; export FAKE_DB_URL="$URL_A"; go ok; rm -rf "$ROOT"
restore ssmfail
okeval "non-zero after exhausting retries" '[[ $RC -ne 0 ]]'
okeval "12 attempts made" '[[ "$(wc -l < /tmp/ssm-calls.log)" -eq 12 ]]'
okeval "waited between attempts (11 sleeps of 10s)" '[[ "$(grep -c "^sleep 10" /tmp/sleeps.log)" -eq 11 ]]'
okeval "no secret file and no candidate left" '[[ ! -e $STABLE && "$(cands)" -eq 0 ]]'
okeval "failure message says containers will not start" 'grep -q "will not start until it is restored" /tmp/out'
okeval "no secret in output" noleak

echo "-- transient SSM failure at boot"
rm -rf "$ROOT"; FLAKY_FAILURES=3 restore ssmflaky
okeval "succeeds after retries (4 SSM calls)" '[[ $RC -eq 0 && "$(wc -l < /tmp/ssm-calls.log)" -eq 4 && "$(stable_label)" == A ]]'

echo "-- corrupt recorded state is rejected"
for bad in "0:0|ap-south-2" "100:101|not a region" "abc|ap-south-2"; do
  rm -rf "$ROOT"; echo "${bad%%|*}" > /var/lib/sitepulse/secret-owner; echo "${bad##*|}" > /var/lib/sitepulse/aws-region
  restore
  okeval "rejects state [$bad]" '[[ $RC -ne 0 ]] && ! grep -q "aws" /tmp/calls.log && [[ ! -e $STABLE ]]'
done
echo 100:101 > /var/lib/sitepulse/secret-owner; echo ap-south-2 > /var/lib/sitepulse/aws-region

echo "-- recovery waits for a running deployment instead of racing it"
rm -rf "$ROOT"; reset_logs
( exec 9>/var/lock/sitepulse-deploy.lock; flock -n 9; /bin/sleep 2 ) &
HOLDER=$!; /bin/sleep 0.5
start=$(date +%s)
MODE=ok bash "$RESTORE" >/tmp/out 2>&1; RC=$?
elapsed=$(( $(date +%s) - start ))
wait $HOLDER
okeval "restore waited (>=1s) then succeeded" '[[ $RC -eq 0 && $elapsed -ge 1 && "$(stable_label)" == A ]]'

# ---------------------------------------------------------------------------
echo "== 7. atomic replacement: the secret path never disappears or tears"
rm -f /tmp/stop /tmp/reader.out
mkdir -p "$ROOT"; chmod 700 "$ROOT"; printf '%s' "$URL_A" > "$STABLE"; chmod 400 "$STABLE"
(
  misses=0; torn=0; reads=0
  while [[ ! -e /tmp/stop ]]; do
    if c="$(<"$STABLE")"; then
      reads=$((reads+1))
      [[ "$c" == "$URL_A" || "$c" == "$URL_B" ]] || torn=$((torn+1))
    else
      misses=$((misses+1))
    fi
  done
  echo "$reads $misses $torn" > /tmp/reader.out
) &
READER=$!
bash -c '
  set -Eeuo pipefail
  source '"$LIB"'
  for i in $(seq 1 300); do
    if (( i % 2 )); then v="$URL_B"; else v="$URL_A"; fi
    secret_stage 100:101 "$v"
    secret_promote 100:101
  done
' >/tmp/out 2>&1; RC=$?
touch /tmp/stop; wait $READER
read -r reads misses torn < /tmp/reader.out
echo "     (reader performed $reads reads during 300 replacements)"
okeval "300 replacements succeeded" '[[ $RC -eq 0 ]]'
okeval "reader overlapped the replacements (>=300 reads)" '[[ $reads -ge 300 ]]'
okeval "path never missing" '[[ $misses -eq 0 ]]'
okeval "no torn or partial reads" '[[ $torn -eq 0 ]]'
rm -f /tmp/stop

# ---------------------------------------------------------------------------
echo "== 8. input validation and env-file rules (no mutation)"
reset_host
for args in "short ap-south-2 $REG" "$SHA 'bad region' $REG" "$SHA ap-south-2 evil.example.com" ""; do
  : > /tmp/calls.log
  eval "MODE=ok bash $DEPLOY $args" >/tmp/out 2>&1; rc=$?
  okeval "rejects: [${args:0:46}]" '[[ $rc -ne 0 && ! -s /tmp/calls.log && ! -e $ROOT ]]'
done
printf 'SCAN_INTERVAL_MS=9000\n' > /etc/sitepulse/production.env; chmod 644 /etc/sitepulse/production.env
go ok; okeval "env file mode 644 rejected" '[[ $RC -ne 0 ]]'
chmod 600 /etc/sitepulse/production.env
go ok; okeval "env file mode 600 (non-secret) accepted" '[[ $RC -eq 0 ]]'
for key in DATABASE_URL DATABASE_URL_FILE; do
  printf 'SCAN_INTERVAL_MS=9000\n%s=postgres://x:y@h/db\n' "$key" > /etc/sitepulse/production.env
  go ok
  okeval "$key in env file rejected before any AWS call" '[[ $RC -ne 0 ]] && ! grep -q "aws " /tmp/calls.log'
  okeval "$key rejection does not echo the value" '! grep -q "postgres://x:y" /tmp/out'
done
rm -f /etc/sitepulse/production.env

echo "== 9. deployment lock"
reset_host; reset_logs
( exec 9>/var/lock/sitepulse-deploy.lock; flock -n 9; /bin/sleep 6 ) &
HOLDER=$!; /bin/sleep 1
MODE=ok bash "$DEPLOY" "$SHA" ap-south-2 "$REG" >/tmp/out 2>&1; rc=$?
okeval "second deployment refused" '[[ $rc -ne 0 ]] && grep -q "Another deployment is already running" /tmp/out'
okeval "nothing mutated while locked" '! grep -qE "aws |docker login|compose (config|pull|run|up|ps)" /tmp/calls.log && [[ ! -e $ROOT ]]'
wait $HOLDER
go ok; okeval "deploy succeeds after the lock holder exits" '[[ $RC -eq 0 ]]'

# ---------------------------------------------------------------------------
echo "== 10. systemd unit"
UNIT="$REPO/deploy/systemd/sitepulse-database-secret.service"
okeval "runs before docker.service" 'grep -qx "Before=docker.service" "$UNIT"'
okeval "waits for the network" 'grep -qx "After=network-online.target" "$UNIT"'
okeval "is a oneshot that stays active" 'grep -qx "Type=oneshot" "$UNIT" && grep -qx "RemainAfterExit=yes" "$UNIT"'
okeval "retries on failure" 'grep -qx "Restart=on-failure" "$UNIT"'
okeval "skips hosts that never deployed" 'grep -qx "ConditionPathExists=/var/lib/sitepulse/aws-region" "$UNIT"'
okeval "runs the restore script" 'grep -qx "ExecStart=/opt/sitepulse/scripts/restore-database-secret.sh" "$UNIT"'
okeval "contains no credentials or environment values" '! grep -qiE "password|DATABASE_URL|Environment" "$UNIT"'

echo; echo "RESULT: pass=$pass fail=$fail"
[[ $fail -eq 0 ]]

#!/usr/bin/env bash
# Behavioural tests for scripts/bootstrap-ec2.sh. Run as root inside a throwaway
# Debian container. dnf, systemctl, docker, curl and aws are fakes; nothing real is
# installed or contacted. Run (from the repository root):
#
#   docker run --rm -v "$PWD:/repo:ro" debian:12-slim bash /repo/scripts/tests/run-bootstrap-tests.sh
#
# The fake Compose binary cannot match the SHA-256 pinned in the script, so the tests
# run a copy of the script with only those two constants replaced. The unmodified
# script is verified against the real binary by run-bootstrap-al2023-test.sh.
# Variables such as RC are read inside eval'd expressions.
# shellcheck disable=SC2034
set -u

REPO="${REPO:-/repo}"
export REPO_ROOT="$REPO"
SHA=$(printf 'a%.0s' {1..40})
FAKE_COMPOSE_SHA="$(printf 'fake docker-compose binary\n' | sha256sum | cut -d ' ' -f 1)"

rm -rf /stubs-all /stubs-bin
cp -R "$REPO/scripts/tests/bootstrap-stubs" /stubs-all
chmod +x /stubs-all/*
export PATH="/stubs-bin:$PATH"

BS=/tmp/bootstrap-under-test.sh
sed -e "s/^readonly COMPOSE_SHA256_X86_64=.*/readonly COMPOSE_SHA256_X86_64=\"$FAKE_COMPOSE_SHA\"/" \
    -e "s/^readonly COMPOSE_SHA256_AARCH64=.*/readonly COMPOSE_SHA256_AARCH64=\"$FAKE_COMPOSE_SHA\"/" \
    "$REPO/scripts/bootstrap-ec2.sh" > "$BS"

cp /etc/os-release /tmp/os-release.real
write_os_release() { printf 'NAME="Amazon Linux"\nVERSION="2023"\nID="amzn"\nVERSION_ID="2023"\nPRETTY_NAME="Amazon Linux 2023"\n' > /etc/os-release; }
write_os_release

pass=0; fail=0
# Each expression runs in a subshell so an `exit` inside it cannot end the test run.
okeval() {
  if ( eval "$2" ) >/dev/null 2>&1; then echo "PASS  $1"; pass=$((pass+1))
  else
    echo "FAIL  $1"; fail=$((fail+1))
    if [[ -n "${DEBUG:-}" ]]; then echo "      expression: $2"; sed 's/^/      out: /' /tmp/out | tail -14; fi
  fi
}

UNIT=/etc/systemd/system/sitepulse-database-secret.service
mkdir -p /etc/systemd/system /var/lock

reset_host() { # [ami]: ami = docker, aws and curl already installed (as on the real AMI)
  rm -rf /opt/sitepulse /etc/sitepulse /var/lib/sitepulse /run/sitepulse /etc/docker /usr/local/lib/docker /tmp/sysd /tmp/running-containers /tmp/src
  rm -f "$UNIT" /tmp/*.log
  rm -rf /stubs-bin; mkdir /stubs-bin
  ln -s /stubs-all/dnf /stubs-bin/dnf; ln -s /stubs-all/systemctl /stubs-bin/systemctl
  if [[ "${1:-}" == ami ]]; then for c in docker aws curl; do ln -s "/stubs-all/$c" "/stubs-bin/$c"; done; fi
  : > /tmp/dnf.log; : > /tmp/systemctl.log; : > /tmp/docker.log; : > /tmp/curl.log; : > /tmp/aws.log
}
bs() { MODE="${MODE:-}" bash "$BS" "$@" >/tmp/out 2>&1; RC=$?; if [[ -n "${DEBUG:-}" && $RC -ne 0 ]]; then echo "---- bootstrap exit $RC:"; tail -8 /tmp/out; fi; }
logcount() { grep -c -- "$2" "$1" 2>/dev/null || true; }
meta() { stat -c '%a:%U:%G' "$1"; }
snapshot() { find /opt/sitepulse /etc/sitepulse /var/lib/sitepulse /etc/docker /usr/local/lib/docker "$UNIT" -type f -printf '%p %i %T@ %m\n' 2>/dev/null | sort; }

ALL_FILES="/opt/sitepulse/compose.prod.yml /opt/sitepulse/scripts/deploy-production.sh /opt/sitepulse/scripts/restore-database-secret.sh /opt/sitepulse/scripts/lib/sitepulse-secret.sh $UNIT"

# ---------------------------------------------------------------------------
echo "== 1. fresh host: nothing but a bare AL2023 (docker, aws, curl not installed)"
reset_host
bs --source-dir "$REPO"
okeval "exit 0" '[[ $RC -eq 0 ]]'
okeval "missing packages installed: docker, awscli-2, curl-minimal" 'grep -q "install -y docker" /tmp/dnf.log && grep -q "install -y awscli-2" /tmp/dnf.log && grep -q "install -y curl-minimal" /tmp/dnf.log'
okeval "util-linux not reinstalled (flock present)" '! grep -q util-linux /tmp/dnf.log'
okeval "directories created with the right modes" '[[ "$(meta /opt/sitepulse)" == "755:root:root" && "$(meta /opt/sitepulse/scripts)" == "755:root:root" && "$(meta /opt/sitepulse/scripts/lib)" == "755:root:root" && "$(meta /etc/sitepulse)" == "750:root:root" && "$(meta /var/lib/sitepulse)" == "755:root:root" ]]'
okeval "compose.prod.yml installed 0644 root" '[[ "$(meta /opt/sitepulse/compose.prod.yml)" == "644:root:root" ]]'
okeval "deploy and restore scripts installed 0755 root" '[[ "$(meta /opt/sitepulse/scripts/deploy-production.sh)" == "755:root:root" && "$(meta /opt/sitepulse/scripts/restore-database-secret.sh)" == "755:root:root" ]]'
okeval "library installed 0644 root" '[[ "$(meta /opt/sitepulse/scripts/lib/sitepulse-secret.sh)" == "644:root:root" ]]'
okeval "systemd unit installed 0644 root" '[[ "$(meta $UNIT)" == "644:root:root" ]]'
okeval "installed files are byte-identical to the repository" 'for pair in "compose.prod.yml:/opt/sitepulse/compose.prod.yml" "scripts/deploy-production.sh:/opt/sitepulse/scripts/deploy-production.sh" "scripts/restore-database-secret.sh:/opt/sitepulse/scripts/restore-database-secret.sh" "scripts/lib/sitepulse-secret.sh:/opt/sitepulse/scripts/lib/sitepulse-secret.sh" "deploy/systemd/sitepulse-database-secret.service:$UNIT"; do cmp -s "$REPO/${pair%%:*}" "${pair#*:}" || exit 1; done'
okeval "docker log rotation configured" 'grep -q "\"max-size\": \"10m\"" /etc/docker/daemon.json && grep -q "\"max-file\": \"3\"" /etc/docker/daemon.json && [[ "$(meta /etc/docker/daemon.json)" == "644:root:root" ]]'
okeval "daemon.json is written before docker is started" '[[ "$(logcount /tmp/systemctl.log "enable --now docker.service")" -eq 1 && "$(logcount /tmp/systemctl.log "restart")" -eq 0 ]]'
okeval "docker enabled and started" '[[ -e /tmp/sysd/enabled/docker.service && -e /tmp/sysd/active/docker.service ]]'
okeval "compose plugin installed 0755 root" '[[ "$(meta /usr/local/lib/docker/cli-plugins/docker-compose)" == "755:root:root" ]]'
okeval "compose plugin downloaded over https from the pinned release" 'grep -q "^curl https://github.com/docker/compose/releases/download/v5.8.1/docker-compose-linux-" /tmp/curl.log'
okeval "unit enabled but NOT started" '[[ -e /tmp/sysd/enabled/sitepulse-database-secret.service && ! -e /tmp/sysd/active/sitepulse-database-secret.service ]]'
okeval "daemon-reload ran once" '[[ "$(logcount /tmp/systemctl.log "daemon-reload")" -eq 1 ]]'
okeval "no state or secret created by the bootstrap" '[[ -z "$(ls -A /var/lib/sitepulse)" && -z "$(ls -A /etc/sitepulse)" && ! -e /run/sitepulse ]]'
okeval "no AWS API call was made" '[[ ! -s /tmp/aws.log ]]'
okeval "no image pull, login, run or deployment" '! grep -q FORBIDDEN /tmp/docker.log && ! grep -qE "docker (pull|login|run|compose (pull|up|run|config))" /tmp/docker.log'
okeval "summary lists sha256 of every installed file" '[[ "$(grep -c "sha256 [0-9a-f]\{64\}  /" /tmp/out)" -eq 5 ]]'
okeval "no temporary files left behind" '[[ -z "$(find /opt/sitepulse /etc/docker /etc/systemd/system /usr/local/lib/docker -name "*.??????" -newer /tmp/bootstrap-under-test.sh 2>/dev/null | grep -E "\.[A-Za-z0-9]{6}$")" ]]'

# ---------------------------------------------------------------------------
echo "== 2. second run changes nothing (idempotent)"
before="$(snapshot)"; : > /tmp/dnf.log; : > /tmp/systemctl.log; : > /tmp/curl.log
bs --source-dir "$REPO"
okeval "exit 0" '[[ $RC -eq 0 ]]'
okeval "every file reported unchanged" '[[ "$(grep -c "^\[bootstrap\] unchanged:" /tmp/out)" -ge 8 ]] && ! grep -q "^\[bootstrap\] installed:" /tmp/out'
okeval "no file was rewritten (same inode, mtime and mode)" '[[ "$(snapshot)" == "$before" ]]'
okeval "no packages installed" '! grep -q "install" /tmp/dnf.log'
okeval "compose not downloaded again" '[[ ! -s /tmp/curl.log ]]'
okeval "no enable, restart or daemon-reload (read-only is-enabled/is-active queries are fine)" '! grep -qE "^systemctl (enable|restart|daemon-reload)" /tmp/systemctl.log'
okeval "no AWS call, no forbidden docker call" '[[ ! -s /tmp/aws.log ]] && ! grep -q FORBIDDEN /tmp/docker.log'

# ---------------------------------------------------------------------------
echo "== 3. converges when files drift or the repository changes"
chmod 666 /opt/sitepulse/scripts/deploy-production.sh
echo "tampered" >> /opt/sitepulse/compose.prod.yml
: > /tmp/systemctl.log
bs --source-dir "$REPO"
okeval "exit 0" '[[ $RC -eq 0 ]]'
okeval "mode drift repaired" '[[ "$(meta /opt/sitepulse/scripts/deploy-production.sh)" == "755:root:root" ]]'
okeval "content drift repaired" 'cmp -s "$REPO/compose.prod.yml" /opt/sitepulse/compose.prod.yml'
okeval "only the drifted files were reinstalled" '[[ "$(grep -c "^\[bootstrap\] installed:" /tmp/out)" -eq 2 ]]'
okeval "unit untouched, so no daemon-reload" '! grep -q daemon-reload /tmp/systemctl.log'

mkdir -p /tmp/src; cp -R "$REPO/compose.prod.yml" "$REPO/scripts" "$REPO/deploy" /tmp/src/
echo "# changed" >> /tmp/src/deploy/systemd/sitepulse-database-secret.service
: > /tmp/systemctl.log
bs --source-dir /tmp/src
okeval "a changed unit is reinstalled and triggers daemon-reload" '[[ $RC -eq 0 ]] && grep -q "installed: $UNIT" /tmp/out && grep -q daemon-reload /tmp/systemctl.log'
okeval "an already enabled unit is not re-enabled" '! grep -qE "^systemctl enable .*sitepulse" /tmp/systemctl.log'

# ---------------------------------------------------------------------------
echo "== 4. existing configuration, state and secrets are never touched"
reset_host ami
mkdir -p /etc/sitepulse /var/lib/sitepulse /run/sitepulse
echo "SCAN_INTERVAL_MS=9000" > /etc/sitepulse/production.env; chmod 600 /etc/sitepulse/production.env
echo "100:101" > /var/lib/sitepulse/secret-owner; echo "eu-west-1" > /var/lib/sitepulse/aws-region
echo "postgresql://u:SECRET@h/db" > /run/sitepulse/database-url; chmod 400 /run/sitepulse/database-url
guard() { stat -c '%n %i %T@ %a %s' /etc/sitepulse/production.env /var/lib/sitepulse/secret-owner /var/lib/sitepulse/aws-region /run/sitepulse/database-url; }
g1="$(guard)"
bs --source-dir "$REPO"
okeval "bootstrap succeeds on a host with prior state" '[[ $RC -eq 0 ]]'
okeval "production.env, recorded state and secret file are byte- and metadata-identical" '[[ "$(guard)" == "$g1" ]]'
okeval "secret value never appears in the output" '! grep -q SECRET /tmp/out'
okeval "AMI-provided tools were not reinstalled" '! grep -q "install" /tmp/dnf.log'

# ---------------------------------------------------------------------------
echo "== 5. --ref downloads exactly the five files from GitHub at the given commit"
reset_host
bs --ref "$SHA"
okeval "exit 0" '[[ $RC -eq 0 ]]'
okeval "five raw.githubusercontent.com URLs at the full commit SHA" '[[ "$(grep -c "^curl https://raw.githubusercontent.com/ananthu-sunil/sitepulse/$SHA/" /tmp/curl.log)" -eq 5 ]]'
okeval "all expected paths requested" 'for p in compose.prod.yml scripts/deploy-production.sh scripts/restore-database-secret.sh scripts/lib/sitepulse-secret.sh deploy/systemd/sitepulse-database-secret.service; do grep -q "/$SHA/$p\$" /tmp/curl.log || exit 1; done'
okeval "installed content matches" 'cmp -s "$REPO/scripts/deploy-production.sh" /opt/sitepulse/scripts/deploy-production.sh'
reset_host; bs --ref "$SHA" --repo someone/else-repo
okeval "--repo selects another repository" '[[ $RC -eq 0 ]] && grep -q "raw.githubusercontent.com/someone/else-repo/$SHA/" /tmp/curl.log'

echo "== 6. argument and environment validation (nothing changes)"
for args in "--ref main" "--ref ${SHA:0:39}" "--ref ${SHA^^}" "--ref $SHA --source-dir $REPO" "" "--bogus" "--ref" "--ref $SHA --repo bad_repo" "--source-dir /does/not/exist"; do
  reset_host
  # shellcheck disable=SC2086
  bs $args
  okeval "rejects: [${args:0:48}]" '[[ $RC -ne 0 && ! -e /opt/sitepulse && ! -s /tmp/dnf.log && ! -s /tmp/curl.log ]]'
done
reset_host; printf 'ID=debian\nVERSION_ID="12"\n' > /etc/os-release
bs --source-dir "$REPO"
okeval "refuses a non-AL2023 host" '[[ $RC -ne 0 ]] && grep -q "Amazon Linux 2023 only" /tmp/out && [[ ! -e /opt/sitepulse && ! -s /tmp/dnf.log ]]'
write_os_release
reset_host; chmod 755 /tmp/bootstrap-under-test.sh
setpriv --reuid=65534 --regid=65534 --clear-groups bash "$BS" --source-dir "$REPO" >/tmp/out 2>&1; RC=$?
okeval "refuses to run as non-root" '[[ $RC -ne 0 ]] && grep -q "as root" /tmp/out && [[ ! -e /opt/sitepulse ]]'

# ---------------------------------------------------------------------------
echo "== 7. a bad download or bad file installs nothing"
for scenario in "MISSING_PATH=scripts/lib/sitepulse-secret.sh" "EMPTY_PATH=compose.prod.yml" "SYNTAX_PATH=scripts/deploy-production.sh" "BADUNIT_PATH=deploy/systemd/sitepulse-database-secret.service"; do
  reset_host
  env "$scenario" REPO_ROOT="$REPO" bash "$BS" --ref "$SHA" >/tmp/out 2>&1; RC=$?
  okeval "$scenario: refused" '[[ $RC -ne 0 ]]'
  okeval "$scenario: no directory, file, daemon.json or unit installed" '[[ ! -e /opt/sitepulse && ! -e /etc/docker/daemon.json && ! -e $UNIT && ! -e /usr/local/lib/docker ]]'
  okeval "$scenario: docker was not started" '! grep -q "enable --now" /tmp/systemctl.log'
done
reset_host; MODE=dnffail bs --source-dir "$REPO"
okeval "dnf failure aborts before anything is installed" '[[ $RC -ne 0 && ! -e /opt/sitepulse ]]'

# ---------------------------------------------------------------------------
echo "== 8. Docker Compose download is verified against the pinned checksum"
reset_host
COMPOSE_MODE=mismatch bs --source-dir "$REPO"
okeval "tampered binary is refused" '[[ $RC -ne 0 ]] && grep -q "checksum mismatch" /tmp/out'
okeval "tampered binary is not installed" '[[ ! -e /usr/local/lib/docker/cli-plugins/docker-compose ]]'
okeval "nothing from the SitePulse set was installed after the failure" '[[ ! -e /opt/sitepulse/compose.prod.yml && ! -e $UNIT ]]'
reset_host
bs --source-dir "$REPO"; okeval "(control) the genuine binary is accepted" '[[ $RC -eq 0 ]]'
echo "stale plugin" > /usr/local/lib/docker/cli-plugins/docker-compose; chmod 755 /usr/local/lib/docker/cli-plugins/docker-compose
bs --source-dir "$REPO"
okeval "a plugin with the wrong content is replaced" '[[ $RC -eq 0 && "$(sha256sum /usr/local/lib/docker/cli-plugins/docker-compose | cut -d" " -f1)" == "$FAKE_COMPOSE_SHA" ]]'

# ---------------------------------------------------------------------------
echo "== 9. Docker daemon configuration is never clobbered"
reset_host ami
mkdir -p /etc/docker; printf '{"debug": true}\n' > /etc/docker/daemon.json
mkdir -p /tmp/sysd/enabled /tmp/sysd/active; touch /tmp/sysd/enabled/docker.service /tmp/sysd/active/docker.service
bs --source-dir "$REPO"
okeval "an existing, different daemon.json is left alone and a warning is printed" '[[ $RC -eq 0 && "$(cat /etc/docker/daemon.json)" == "{\"debug\": true}" ]] && grep -q "WARNING.*daemon.json" /tmp/out'
okeval "docker is not restarted" '! grep -q restart /tmp/systemctl.log'

reset_host ami
mkdir -p /tmp/sysd/enabled /tmp/sysd/active; touch /tmp/sysd/enabled/docker.service /tmp/sysd/active/docker.service /tmp/running-containers
bs --source-dir "$REPO"
okeval "new daemon.json + running containers: warns instead of restarting (no downtime)" '[[ $RC -eq 0 ]] && grep -q "WARNING: Docker is running containers" /tmp/out && ! grep -q restart /tmp/systemctl.log'

reset_host ami
mkdir -p /tmp/sysd/enabled /tmp/sysd/active; touch /tmp/sysd/enabled/docker.service /tmp/sysd/active/docker.service
bs --source-dir "$REPO"
okeval "new daemon.json + idle docker: restarts once to apply it" '[[ $RC -eq 0 && "$(logcount /tmp/systemctl.log "restart docker.service")" -eq 1 ]]'

# ---------------------------------------------------------------------------
echo "== 10. refuses to run while a deployment holds the lock"
reset_host
( exec 9>/var/lock/sitepulse-deploy.lock; flock -n 9; /bin/sleep 5 ) &
HOLDER=$!; /bin/sleep 1
bs --source-dir "$REPO"
okeval "refused with a clear message" '[[ $RC -ne 0 ]] && grep -q "deployment or secret restore is running" /tmp/out'
okeval "nothing was changed" '[[ ! -e /opt/sitepulse && ! -e /etc/docker/daemon.json && ! -e $UNIT ]]'
wait $HOLDER
bs --source-dir "$REPO"
okeval "runs normally once the lock is free" '[[ $RC -eq 0 ]]'

# ---------------------------------------------------------------------------
echo "== 11. the installed layout actually works"
okeval "installed scripts pass bash -n from their installed location" 'for f in /opt/sitepulse/scripts/*.sh /opt/sitepulse/scripts/lib/*.sh; do bash -n "$f" || exit 1; done'
okeval "the unit runs the path the bootstrap installed, and it is executable" 'exec_path="$(sed -n "s/^ExecStart=//p" $UNIT)"; [[ "$exec_path" == /opt/sitepulse/scripts/restore-database-secret.sh && -x "$exec_path" ]]'
okeval "the unit is ordered before docker.service" 'grep -qx "Before=docker.service" $UNIT'
ln -sf /stubs-all/aws /stubs-bin/aws 2>/dev/null
okeval "installed restore script finds its library and exits 0 with no recorded deployment" 'rm -rf /var/lib/sitepulse/*; /opt/sitepulse/scripts/restore-database-secret.sh | grep -q "nothing to restore"'
okeval "installed deploy script finds its library and prints usage" '! /opt/sitepulse/scripts/deploy-production.sh 2>&1 | grep -qv "Usage\|usage" ; /opt/sitepulse/scripts/deploy-production.sh 2>&1 | grep -q "Usage"'
okeval "bootstrap and library use the same lock file" '[[ "$(sed -n "s/^readonly LOCK_FILE=\"\(.*\)\"/\1/p" "$REPO/scripts/bootstrap-ec2.sh")" == "$(sed -n "s/^readonly LOCK_FILE=\"\(.*\)\"/\1/p" "$REPO/scripts/lib/sitepulse-secret.sh")" ]]'
okeval "bootstrap installs into the paths the other scripts expect" 'grep -q "^readonly COMPOSE_FILE=\"\${APP_DIR}/compose.prod.yml\"" "$REPO/scripts/deploy-production.sh" && grep -q "^readonly APP_DIR=\"/opt/sitepulse\"" "$REPO/scripts/deploy-production.sh"'

cp /tmp/os-release.real /etc/os-release
echo; echo "RESULT: pass=$pass fail=$fail"
[[ $fail -eq 0 ]]

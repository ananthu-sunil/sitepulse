#!/usr/bin/env bash
# Integration test of the UNMODIFIED scripts/bootstrap-ec2.sh on a real Amazon Linux 2023
# image: real dnf, real Docker Engine package, the real Docker Compose download verified
# against the pinned SHA-256, and (with MAIN_SHA) a real download from GitHub.
# Only systemctl is faked, because a container has no systemd. Needs internet access.
#
#   docker run --rm -e MAIN_SHA=<40-char sha already on GitHub> -v "$PWD:/repo:ro" \
#     amazonlinux:2023 bash /repo/scripts/tests/run-bootstrap-al2023-test.sh
set -u

REPO="${REPO:-/repo}"
pass=0; fail=0
okeval() {
  if ( eval "$2" ) >/dev/null 2>&1; then echo "PASS  $1"; pass=$((pass+1))
  else echo "FAIL  $1"; fail=$((fail+1)); fi
}

mkdir -p /stubs-bin /etc/systemd/system
cp "$REPO/scripts/tests/bootstrap-stubs/systemctl" /stubs-bin/systemctl
chmod +x /stubs-bin/systemctl
export PATH="/stubs-bin:$PATH"

okeval "this is Amazon Linux 2023" '. /etc/os-release; [[ "$ID $VERSION_ID" == "amzn 2023" ]]'

echo "== 1. first run (unmodified script, source directory)"
bash "$REPO/scripts/bootstrap-ec2.sh" --source-dir "$REPO" > /tmp/run1.out 2>&1; rc=$?
tail -12 /tmp/run1.out | sed 's/^/     /'
okeval "exit 0" '[[ '"$rc"' -eq 0 ]]'
okeval "real Docker Engine package installed (25.x)" 'docker --version | grep -q "^Docker version 25\."'
okeval "real Compose plugin passes the pinned checksum and runs" 'docker compose version | grep -q "v5.8.1"'
okeval "flock and aws were installed by dnf" 'command -v flock && command -v aws'
okeval "directories and file modes" '[[ "$(stat -c %a:%U /opt/sitepulse /opt/sitepulse/scripts /opt/sitepulse/scripts/lib /etc/sitepulse /var/lib/sitepulse | tr "\n" " ")" == "755:root 755:root 755:root 750:root 755:root " ]]'
okeval "files installed byte-identical, deploy scripts executable" 'cmp -s "$REPO/scripts/deploy-production.sh" /opt/sitepulse/scripts/deploy-production.sh && [[ -x /opt/sitepulse/scripts/restore-database-secret.sh ]] && cmp -s "$REPO/deploy/systemd/sitepulse-database-secret.service" /etc/systemd/system/sitepulse-database-secret.service'
okeval "log rotation config written" 'grep -q max-size /etc/docker/daemon.json'
okeval "docker enabled and unit enabled (stubbed systemctl)" 'grep -q "enable --now docker.service" /tmp/systemctl.log && grep -q "enable sitepulse-database-secret.service" /tmp/systemctl.log'
okeval "installed scripts work from their installed location" '/opt/sitepulse/scripts/restore-database-secret.sh | grep -q "nothing to restore" && /opt/sitepulse/scripts/deploy-production.sh 2>&1 | grep -q Usage'

echo "== 2. second run is a no-op"
# Explicit file list (the stock image has no `find`): name, inode, mtime with nanoseconds, mode.
snap() {
  stat -c '%n %i %y %a' \
    /opt/sitepulse/compose.prod.yml /opt/sitepulse/scripts/deploy-production.sh \
    /opt/sitepulse/scripts/restore-database-secret.sh /opt/sitepulse/scripts/lib/sitepulse-secret.sh \
    /etc/systemd/system/sitepulse-database-secret.service /etc/docker/daemon.json \
    /usr/local/lib/docker/cli-plugins/docker-compose
}
s1="$(snap)"
okeval "snapshot covers all seven installed files (guards against an empty comparison)" '[[ "$(printf "%s\n" "'"$s1"'" | wc -l)" -eq 7 ]]'
bash "$REPO/scripts/bootstrap-ec2.sh" --source-dir "$REPO" > /tmp/run2.out 2>&1; rc=$?
okeval "exit 0" '[[ '"$rc"' -eq 0 ]]'
okeval "nothing rewritten and Compose not downloaded again" '[[ "$(snap)" == "'"$s1"'" ]] && ! grep -q "downloading" /tmp/run2.out && ! grep -q "installing package" /tmp/run2.out'

if [[ -n "${MAIN_SHA:-}" ]]; then
  echo "== 3. --ref downloads from GitHub (real network, commit ${MAIN_SHA:0:12})"
  echo "tampered" >> /opt/sitepulse/compose.prod.yml
  bash "$REPO/scripts/bootstrap-ec2.sh" --ref "$MAIN_SHA" > /tmp/run3.out 2>&1; rc=$?
  tail -4 /tmp/run3.out | sed 's/^/     /'
  okeval "exit 0" '[[ '"$rc"' -eq 0 ]]'
  okeval "tampered file repaired from the real GitHub download" 'grep -q "installed: /opt/sitepulse/compose.prod.yml" /tmp/run3.out && cmp -s "$REPO/compose.prod.yml" /opt/sitepulse/compose.prod.yml'
  okeval "files already correct were left alone" 'grep -c "^\[bootstrap\] unchanged:" /tmp/run3.out | grep -qE "^[4-9]"'
else
  echo "(skipped --ref test: MAIN_SHA not set)"
fi

echo; echo "RESULT: pass=$pass fail=$fail"
[[ $fail -eq 0 ]]

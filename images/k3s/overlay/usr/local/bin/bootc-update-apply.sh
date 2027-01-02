#!/bin/bash
set -euo pipefail

echo "[bootc-update-apply] Checking status of bootc deployments..."

# 1. Check if there is already a staged deployment pending a reboot.
# In 'bootc status --json', if a staged deployment is present, status.staged is a non-null object.
STATUS_JSON=$(bootc status --json 2>/dev/null || true)

if echo "$STATUS_JSON" | grep -qE '"staged":\s*\{'; then
    echo "[bootc-update-apply] Pending staged deployment detected!"
    echo "[bootc-update-apply] Applying staged deployment and initiating reboot..."
    exec bootc upgrade --from-downloaded --apply
fi

# 2. Otherwise, check for new updates from the registry and apply them if available.
echo "[bootc-update-apply] No staged deployment pending. Checking registry for updates..."

log_file=$(mktemp)
selinux_relaxed=0
cleanup() {
    rm -f "$log_file"
    if [ "$selinux_relaxed" -eq 1 ]; then
        setenforce 1 >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

# Stream output to journald while capturing it to detect host/target SELinux policy skew.
set +e
bootc update --apply 2>&1 | tee "$log_file"
rc=${PIPESTATUS[0]}
set -e

if [ "$rc" -ne 0 ] \
   && grep -q "fsetxattr(security.selinux): Invalid argument" "$log_file" \
   && [ "$(getenforce 2>/dev/null || true)" = "Enforcing" ]; then
    echo "[bootc-update-apply] SELinux policy mismatch detected; retrying in Permissive mode..."
    selinux_relaxed=1
    setenforce 0
    bootc update --apply
    exit $?
fi

exit "$rc"

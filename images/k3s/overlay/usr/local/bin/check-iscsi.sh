#!/bin/bash

# Configuration
NAS_IP="${NAS_IP:-10.90.1.101}"
TARGET_IQN="${TARGET_IQN:-iqn.2013-03.com.wdc:mycloudex2ultra:fsbu}"
MOUNT_POINT="${MOUNT_POINT:-/var/mnt/wd_ex2_iscsi}"
MOUNT_UNIT="${MOUNT_UNIT:-var-mnt-wd_ex2_iscsi.mount}"
AUTOMOUNT_UNIT="${AUTOMOUNT_UNIT:-var-mnt-wd_ex2_iscsi.automount}"

# Circuit breaker and concurrency lock configuration
STATE_FILE="${NAS_WATCHDOG_STATE_FILE:-/run/nas-watchdog.state}"
LOCK_FILE="${NAS_WATCHDOG_LOCK_FILE:-/run/nas-watchdog.lock}"
MAX_CONSECUTIVE_RECOVERIES="${MAX_CONSECUTIVE_RECOVERIES:-3}"
RECOVERY_COOLDOWN_SEC="${RECOVERY_COOLDOWN_SEC:-900}"

# Parse attached SCSI disk name (e.g., sdb) for target_iqn from `iscsiadm -m session -P 3` stdin.
# Uses block-scoped matching instead of fixed `grep -A N` line offsets so open-iscsi format changes cannot truncate the disk line.
parse_iscsi_disk_dev() {
    local target_iqn="$1"
    awk -v target="$target_iqn" '
        /^[[:space:]]*Target:[[:space:]]+/ {
            in_target = (index($0, target) > 0)
            next
        }
        in_target && /Attached scsi disk/ {
            for (i = 1; i <= NF; i++) {
                if ($i == "disk" && (i + 1) <= NF) {
                    print $(i + 1)
                    exit
                }
            }
        }
    '
}

# Resolve block device name for the iSCSI target LUN, preferring deterministic udev by-path symlink.
resolve_iscsi_disk_dev() {
    local nas_ip="$1"
    local target_iqn="$2"
    local by_path="/dev/disk/by-path/ip-${nas_ip}:3260-iscsi-${target_iqn}-lun-0"

    if [ -b "$by_path" ]; then
        basename "$(readlink -f "$by_path")"
        return 0
    fi

    iscsiadm -m session -P 3 2>/dev/null | parse_iscsi_disk_dev "$target_iqn"
}

# Return 0 if comma-separated mount options contain exact `ro` or `emergency_ro` token.
# Avoids substring false positives such as `errors=remount-ro`.
options_have_ro() {
    local opts="$1"
    [[ ",${opts}," == *",ro,"* ]] || [[ ",${opts}," == *",emergency_ro,"* ]]
}

# Read persisted "<count> <last_epoch>" circuit breaker state; defaults to "0 0".
circuit_breaker_read() {
    local count=0
    local last_ts=0

    if [ -r "$STATE_FILE" ]; then
        read -r count last_ts < "$STATE_FILE" || true
    fi

    [[ "$count" =~ ^[0-9]+$ ]] || count=0
    [[ "$last_ts" =~ ^[0-9]+$ ]] || last_ts=0
    printf '%s %s\n' "$count" "$last_ts"
}

# Clear circuit breaker state. Call only when health checks pass with no recovery needed.
circuit_breaker_reset() {
    rm -f "$STATE_FILE"
}

# Return 0 if recovery is permitted; return 1 if breaker is open within cooldown window.
circuit_breaker_allow() {
    local now="${1:-$(date +%s)}"
    local count last_ts elapsed

    read -r count last_ts < <(circuit_breaker_read)
    if [ "$count" -ge "$MAX_CONSECUTIVE_RECOVERIES" ]; then
        elapsed=$((now - last_ts))
        if [ "$elapsed" -lt "$RECOVERY_COOLDOWN_SEC" ]; then
            return 1
        fi
    fi
    return 0
}

# Increment consecutive recovery count and record timestamp.
# If a prior cooldown window has already elapsed, start a fresh counting window.
circuit_breaker_record() {
    local now="${1:-$(date +%s)}"
    local count last_ts

    read -r count last_ts < <(circuit_breaker_read)
    if [ "$count" -ge "$MAX_CONSECUTIVE_RECOVERIES" ] && [ $((now - last_ts)) -ge "$RECOVERY_COOLDOWN_SEC" ]; then
        count=0
    fi

    printf '%s %s\n' "$((count + 1))" "$now" > "$STATE_FILE"
}

main() {
    # Prevent overlapping watchdog invocations if a prior recovery is still running.
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        echo "$(date): Another nas-watchdog instance is already running; skipping."
        exit 0
    fi

    # 1. Check if the NAS is pingable
    if ! ping -c 1 -W 2 "$NAS_IP" > /dev/null; then
        exit 1
    fi

    local RECOVERY_NEEDED=false
    local DISK_DEV=""
    local DEV_STATE=""
    local MOUNT_OPTS=""

    # 2. Check iSCSI session, block device, and SCSI device state
    if ! iscsiadm -m session | grep -qF "$TARGET_IQN"; then
        echo "$(date): iSCSI session missing for $TARGET_IQN."
        RECOVERY_NEEDED=true
    else
        DISK_DEV=$(resolve_iscsi_disk_dev "$NAS_IP" "$TARGET_IQN")
        if [ -z "$DISK_DEV" ] || [ ! -b "/dev/$DISK_DEV" ]; then
            echo "$(date): iSCSI session exists but block device /dev/$DISK_DEV is missing or invalid."
            RECOVERY_NEEDED=true
        else
            DEV_STATE=$(cat "/sys/block/$DISK_DEV/device/state" 2>/dev/null || true)
            if [ -n "$DEV_STATE" ] && [ "$DEV_STATE" != "running" ]; then
                echo "$(date): iSCSI block device /dev/$DISK_DEV is in state '$DEV_STATE' (expected 'running')."
                RECOVERY_NEEDED=true
            fi
        fi
    fi

    # 3. Check mount state
    if [ "$RECOVERY_NEEDED" = false ]; then
        if ! mountpoint -q "$MOUNT_POINT"; then
            echo "$(date): $MOUNT_POINT is not mounted."
            RECOVERY_NEEDED=true
        else
            MOUNT_OPTS=$(findmnt -n -o OPTIONS -t ext4 --target "$MOUNT_POINT" 2>/dev/null || true)
            if [ -n "$MOUNT_OPTS" ] && options_have_ro "$MOUNT_OPTS"; then
                echo "$(date): $MOUNT_POINT is mounted Read-Only or in Emergency RO state (opts: '$MOUNT_OPTS')."
                RECOVERY_NEEDED=true
            else
                # Try a write test to detect hung mounts and trigger automount if idle (timeout after 5 seconds)
                if ! timeout 5 touch "$MOUNT_POINT/.nas_watchdog_test" 2>/dev/null; then
                    echo "$(date): $MOUNT_POINT write test failed or timed out."
                    RECOVERY_NEEDED=true
                else
                    rm -f "$MOUNT_POINT/.nas_watchdog_test"
                    MOUNT_OPTS=$(findmnt -n -o OPTIONS -t ext4 --target "$MOUNT_POINT" 2>/dev/null || true)
                    if [ -z "$MOUNT_OPTS" ] || options_have_ro "$MOUNT_OPTS"; then
                        echo "$(date): $MOUNT_POINT ext4 mount missing or Read-Only after write test (opts: '$MOUNT_OPTS')."
                        RECOVERY_NEEDED=true
                    fi
                fi
            fi
        fi
    fi

    # Healthy path: reset circuit breaker only when all checks pass without recovery.
    if [ "$RECOVERY_NEEDED" = false ]; then
        circuit_breaker_reset
        exit 0
    fi

    # 4. Circuit breaker check before performing disruptive recovery
    local now count last_ts remaining
    now=$(date +%s)
    if ! circuit_breaker_allow "$now"; then
        read -r count last_ts < <(circuit_breaker_read)
        remaining=$((RECOVERY_COOLDOWN_SEC - (now - last_ts)))
        echo "$(date): Circuit breaker open after $count consecutive recoveries; suppressing recovery for ${remaining}s."
        exit 1
    fi
    circuit_breaker_record "$now"

    # 5. Perform Recovery
    echo "$(date): Starting recovery for $MOUNT_POINT..."

    systemctl stop "$AUTOMOUNT_UNIT" "$MOUNT_UNIT" 2>/dev/null || true
    umount -l "$MOUNT_POINT" 2>/dev/null || true

    # Reset iSCSI session
    echo "$(date): Resetting iSCSI session..."
    iscsiadm -m node -T "$TARGET_IQN" -p "$NAS_IP" --logout 2>/dev/null || true

    # Give the low-power NAS a moment to cleanly close its sockets
    sleep 2

    # Restarting 'iscsi' flushes the daemon AND triggers automatic node logins
    echo "$(date): Restarting iSCSI daemon to flush stale session state..."
    systemctl restart iscsid
    systemctl restart iscsi

    # Give Fedora/systemd a few seconds to finish its background automatic login routine
    sleep 4

    # Check if systemd already restored the session. Only run manual fallback if missing.
    if ! iscsiadm -m session | grep -qF "$TARGET_IQN"; then
        echo "$(date): Session not restored automatically. Attempting manual fallback..."
        iscsiadm -m discovery -t sendtargets -p "$NAS_IP" > /dev/null 2>&1 || true
        sleep 1
        iscsiadm -m node -T "$TARGET_IQN" -p "$NAS_IP" --login || true
        sleep 5
    else
        echo "$(date): iSCSI session successfully restored by systemd automatically."
    fi

    # Run non-destructive ext4 preen check before remounting when device is present and unmounted
    DISK_DEV=$(resolve_iscsi_disk_dev "$NAS_IP" "$TARGET_IQN")
    if [ -n "$DISK_DEV" ] && [ -b "/dev/$DISK_DEV" ] && ! findmnt -n "/dev/$DISK_DEV" >/dev/null 2>&1; then
        echo "$(date): Running e2fsck -p on /dev/$DISK_DEV..."
        set +e
        e2fsck -p "/dev/$DISK_DEV"
        local fsck_rc=$?
        set -e
        if [ "$fsck_rc" -ge 4 ]; then
            echo "$(date): ERROR: e2fsck -p returned $fsck_rc on /dev/$DISK_DEV; aborting remount for manual review."
            exit "$fsck_rc"
        fi
    fi

    # Clear systemd start-limits and failure states
    echo "$(date): Resetting systemd failed states..."
    systemctl reset-failed "$MOUNT_UNIT" 2>/dev/null || true
    systemctl reset-failed "$AUTOMOUNT_UNIT" 2>/dev/null || true

    # Remount using systemd unit
    echo "$(date): Triggering remount..."
    systemctl stop "$MOUNT_UNIT" 2>/dev/null || true
    systemctl restart "$AUTOMOUNT_UNIT" 2>/dev/null || true

    # Poke the automounter to force the actual mount
    ls "$MOUNT_POINT" >/dev/null 2>&1 || true
    sleep 2

    if mountpoint -q "$MOUNT_POINT"; then
        MOUNT_OPTS=$(findmnt -n -o OPTIONS -t ext4 --target "$MOUNT_POINT" 2>/dev/null || true)
        if [ -n "$MOUNT_OPTS" ] && ! options_have_ro "$MOUNT_OPTS"; then
            echo "$(date): Recovery successful (RW). Restarting Backrest deployment..."
            k3s kubectl -n infra rollout restart deploy/backrest || true
        else
            echo "$(date): Recovery warning: $MOUNT_POINT mounted with unexpected opts ('$MOUNT_OPTS')."
        fi
    else
        echo "$(date): Recovery failed. Mount point $MOUNT_POINT still not available."
    fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi

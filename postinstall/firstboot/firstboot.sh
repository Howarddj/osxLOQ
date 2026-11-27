#!/bin/bash
# osxLOQ first boot: run by the LaunchDaemon com.osxloq.firstboot (as root, before the login window) on each boot until it
# has done its job, then it removes itself. Staged by postinstall.sh from the USB stick's recovery.
#   - waits for a boot through an OpenCore with PhxBringup.kext enabled (the stick's OpenCore keeps it off), at most 5 boots
#   - runs the combined driver installer (/Library/osxLOQ/payload/install-combined.sh: PhxAccel + NullMoth into the
#     auxiliary kernel collection, the combined Metal plugin, phxboot, prime-select on-demand)
#   - success: removes the daemon and restarts once, so the drivers load; failure: removes the daemon, keeps the log
# Its result is shown at the first login (report.sh). Log: /var/log/osxloq-firstboot.log
# Test hooks: OSXLOQ_ROOT (prefix for /Library and /var/log), OSXLOQ_IOREG, OSXLOQ_REBOOT (command), OSXLOQ_SETTLE (s).
R=${OSXLOQ_ROOT:-}
D="$R/Library/osxLOQ"; DAEMON="$R/Library/LaunchDaemons/com.osxloq.firstboot.plist"
LOG="$R/var/log/osxloq-firstboot.log"; mkdir -p "$(dirname "$LOG")"
IOREG=${OSXLOQ_IOREG:-ioreg}; REBOOT=${OSXLOQ_REBOOT:-"/sbin/shutdown -r now"}
MAX_WAITS=5
exec >> "$LOG" 2>&1
echo "== $(date): boot $(sysctl -n kern.boottime 2>/dev/null | sed 's/.*sec = \([0-9]*\).*/\1/'), macOS $(sw_vers -productVersion 2>/dev/null)"

result() {  # status message...
    local s=$1; shift
    { printf '%s\n' "$s"; printf '%s\n' "$*"; } > "$D/result.new" && mv -f "$D/result.new" "$D/result"
    chmod 644 "$D/result"; echo "result: $s: $*"
}
disarm() {
    printf '%s\n' "$1" > "$D/state"
    rm -f "$DAEMON"; echo "first-boot service removed ($1)"
}

[ -f "$D/state" ] || { echo "no $D/state: nothing to do"; rm -f "$DAEMON"; exit 0; }
state=$(cat "$D/state")
[ "$state" = armed ] || { echo "state $state: nothing to do"; rm -f "$DAEMON"; exit 0; }

sleep "${OSXLOQ_SETTLE:-20}"    # let kernelmanagerd and the disks settle; the installer runs kmutil

if ! $IOREG -l -w0 2>/dev/null | grep -q '"phx-build"'; then
    n=$(( $(cat "$D/waits" 2>/dev/null || echo 0) + 1 )); echo $n > "$D/waits"
    if [ $n -ge $MAX_WAITS ]; then
        result failed "The GPU drivers were not installed: $n boots in a row went without PhxBringup.kext. Boot through your internal OpenCore with PhxBringup enabled, then run: sudo /Library/osxLOQ/payload/install-combined.sh"
        disarm gave-up; exit 0
    fi
    result waiting "The GPU drivers are not installed yet: this boot did not go through an OpenCore with PhxBringup.kext enabled (the USB stick's OpenCore keeps it off). Restart and choose Macintosh HD in your internal OpenCore; the install then runs by itself. ($n of $MAX_WAITS boots)"
    exit 0
fi

echo "PhxBringup is running: installing"
result running "The GPU driver install started $(date) and did not finish (power loss or a hang?). Log: /var/log/osxloq-firstboot.log and /var/log/install-combined.log"
bash "$D/payload/install-combined.sh"; rc=$?
if [ $rc = 0 ]; then
    result done "The Radeon 780M and RTX 4060 drivers are installed (prime-select on-demand). Check with: prime-select query. Tip: turn on automatic login in System Settings -> Users & Groups, as the login window can be black on the GPU path."
    disarm done
    echo "restarting so the drivers load"; sync
    $REBOOT
else
    result failed "The GPU driver installer stopped (exit $rc), so nothing more was changed after that point. See /var/log/install-combined.log; you can run it again: sudo /Library/osxLOQ/payload/install-combined.sh"
    disarm failed
fi
exit 0

#!/bin/bash
# osxLOQ: at login (LaunchAgent com.osxloq.report), show the first-boot result once per result, per user.
D=/Library/osxLOQ
[ -f "$D/result" ] || exit 0
status=$(sed -n 1p "$D/result"); msg=$(sed -n '2,$p' "$D/result")
[ "$status" = running ] && exit 0                     # the daemon is still at it, or this is mid-install
key=$(stat -f %m "$D/result" 2>/dev/null)
seen="$HOME/Library/Application Support/osxLOQ/seen-$key"
[ -e "$seen" ] && exit 0
mkdir -p "$(dirname "$seen")"; touch "$seen"
case "$status" in done) title="osxLOQ: GPU drivers installed"; icon=note ;;
                  waiting) title="osxLOQ: GPU drivers waiting"; icon=caution ;;
                  *) title="osxLOQ: GPU driver install failed"; icon=stop ;; esac
esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
b=$(osascript -e "display dialog \"$(esc "$msg")\" with title \"$(esc "$title")\" buttons {\"Open log\", \"OK\"} default button \"OK\" with icon $icon" \
    -e 'button returned of result' 2>/dev/null)
[ "$b" = "Open log" ] && open -a Console /var/log/osxloq-firstboot.log
exit 0

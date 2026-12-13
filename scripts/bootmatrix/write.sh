#!/bin/bash
# Boot matrix, step 1: write an image the way the GUI does, onto a fresh sparse disk image.
#
#   scripts/bootmatrix/write.sh TARGET.img SIZE_GB ISO|none [MACRUFUS_DEBUG_VAR=VALUE ...]
#
# Creates TARGET.img (mkfile -n, sparse), attaches it without mounting, checks that the device really is that
# disk image (never a real drive), then runs the debug app in the `start` state with AUTOCONFIRM: it builds
# the job exactly as a click on START does (bootCheck, the WUE dialog, downloads, label rules) and runs the
# helper as a plain child. Waits for the job, quits the app by PID, ejects. The log is TARGET.log.
# Env: APP (default .build/debug/MacRufus), TIMEOUT seconds (default 3600). Refuses with < 20 GB free.
set -u
IMG=$(cd "$(dirname "$1")" && pwd)/$(basename "$1"); SZ=$2; ISO=$3; shift 3
APP=${APP:-$(cd "$(dirname "$0")/../.." && pwd)/.build/debug/MacRufus}
LOG=${IMG%.img}.log; TMO=${TIMEOUT:-3600}
FREE=$(df -g /System/Volumes/Data | awk 'NR==2 {print $4}')
[ "$FREE" -lt 20 ] && { echo "only ${FREE} GB free: not creating an image"; exit 2; }
rm -f "$IMG"; mkfile -n "${SZ}g" "$IMG" || exit 2
D=$(diskutil image attach --noMount "$IMG" | head -1 | awk '{print $1}' | sed 's#/dev/##')
HP=$(hdiutil info -plist | python3 -I -c "
import plistlib, sys
for i in plistlib.loads(sys.stdin.buffer.read())['images']:
    if any(e.get('dev-entry') == '/dev/$D' for e in i.get('system-entities', [])): print(i['image-path'])")
if [ "$(diskutil info "$D" | awk -F': *' '/Protocol:/ {print $2}')" != "Disk Image" ] ||
   [ "$(diskutil info "$D" | awk -F': *' '/Virtual:/ {print $2}')" != "Yes" ] || [ "$HP" != "$IMG" ]; then
  echo "$D is not $IMG: refusing"; exit 3
fi
echo "attached $IMG as $D"
ENVS=(MACRUFUS_ALLOW_VIRTUAL=1 MACRUFUS_DEBUG_ONLY_DEVICE=$D MACRUFUS_DEBUG_DEVICE=$D MACRUFUS_DEBUG_STATE=start
      MACRUFUS_DEBUG_AUTOCONFIRM=1)
[ "$ISO" != none ] && ENVS+=(MACRUFUS_DEBUG_IMAGE=$ISO)
env "${ENVS[@]}" "$@" "$APP" -Locale en-US > "$LOG" 2>&1 &
GP=$!; START=$(date +%s); RC=1
while kill -0 $GP 2>/dev/null; do
  sleep 3
  # done: the last line of a successful job, or any prompt but the data loss warning (error, refusal); the log's
  # "[debug] prompt" line, as the app's stdout "[prompt]" line is block-buffered and can come too late
  if awk '/^Format operation started/ {s = 1} /^\[debug\] prompt / && !/ALL DATA ON DEVICE/ {f = 2}
          s && (/^Note: the drive is mounted read-only/ || /^Verification completed/) {f = 1} END {exit f ? f - 1 : 3}' "$LOG"
  then RC=0; break; elif [ $? = 1 ]; then RC=1; break; fi
  [ $(($(date +%s) - START)) -gt "$TMO" ] && { echo "timeout"; break; }
done
sleep 4; kill $GP 2>/dev/null; sleep 2; kill -9 $GP 2>/dev/null; wait $GP 2>/dev/null
grep -E "^\[debug\] (start with|prompt )" "$LOG" | cut -c1-300
echo "job $([ $RC = 0 ] && echo finished || echo FAILED) in $(($(date +%s) - START)) s"
diskutil list "$D" | tail -n +2
diskutil eject "$D" > /dev/null 2>&1 || hdiutil detach "/dev/$D" -force > /dev/null
exit $RC

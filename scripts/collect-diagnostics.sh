#!/usr/bin/env bash
# Run over USB as soon as the API stops responding, before restarting RemoteCam.
set -euo pipefail
PACKAGE=net.elbriga.remotecam
DEST=${1:-"remotecam-diagnostics-$(date +%Y%m%d-%H%M%S)"}
mkdir -p "$DEST"
adb get-state >/dev/null
# run-as requires the debug APK. Other reports remain useful with a release APK.
if ! adb exec-out run-as "$PACKAGE" tar -cf - files/diagnostics > "$DEST/journal.tar" 2> "$DEST/journal-error.txt"; then
    rm -f "$DEST/journal.tar"
    echo "Não foi possível extrair o diário; confira $DEST/journal-error.txt (requer APK debug)." >&2
fi
adb logcat -d -v threadtime > "$DEST/logcat.txt"
adb shell dumpsys activity services "$PACKAGE" > "$DEST/services.txt"
adb shell dumpsys activity exit-info "$PACKAGE" > "$DEST/exit-info.txt"
adb shell dumpsys power > "$DEST/power.txt"
adb shell dumpsys wifi > "$DEST/wifi.txt"
adb shell dumpsys connectivity > "$DEST/connectivity.txt"
adb shell dumpsys battery > "$DEST/battery.txt"
printf 'Diagnóstico salvo em %s\n' "$DEST"

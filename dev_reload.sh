#!/usr/bin/env bash
set -euo pipefail

# Fast incremental dev reload (~1-2s) for Pulse.app.
# Uses debug incremental build, reuses existing AppIcon/Info.plist bundle layout,
# preserves local fixed codesign identity (so Input Monitoring permission persists),
# and restarts /Applications/Pulse.app seamlessly.
# Run ./build_app.sh when ready to produce the final -Osize release build.

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DST="/Applications/Pulse.app"
START_TS="$(python3 -c 'import time; print(time.time())')"

cd "${ROOT_DIR}"

if [ ! -d "${APP_DST}/Contents/MacOS" ]; then
    echo "Initializing ${APP_DST} bundle via build_app.sh..."
    ./build_app.sh
    ditto "${ROOT_DIR}/Pulse.app" "${APP_DST}"
fi

swift build
BIN_PATH="$(swift build --show-bin-path)/Pulse"

# Gracefully terminate running instance so KeystrokeMonitor flushes to disk.
pkill -TERM -x Pulse 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x Pulse >/dev/null 2>&1 || break
    sleep 0.08
done

cp "${BIN_PATH}" "${APP_DST}/Contents/MacOS/Pulse"
chmod +x "${APP_DST}/Contents/MacOS/Pulse"

SIGN_IDENTITY="${PULSE_CODESIGN_IDENTITY:-}"
if [ -z "${SIGN_IDENTITY}" ] && security find-identity -p codesigning 2>/dev/null | grep -q '"Pulse Dev"'; then
    SIGN_IDENTITY="Pulse Dev"
fi
if [ -n "${SIGN_IDENTITY}" ]; then
    codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_DST}" >/dev/null 2>&1
else
    codesign --force --deep --sign - "${APP_DST}" >/dev/null 2>&1 || true
fi

open "${APP_DST}"
sleep 0.35
NEW_PID="$(pgrep -x Pulse | head -n 1 || true)"
ELAPSED="$(python3 -c "import time; print(f'{time.time() - ${START_TS}:.2f}s')")"
echo "Dev reloaded Pulse (PID ${NEW_PID:-?}) in ${ELAPSED} [debug incremental; run ./build_app.sh for release]"

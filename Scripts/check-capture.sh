#!/bin/bash
# Record a few seconds of real audio with an installed Quill.app and fail if
# the system track comes out empty or silent. Unit tests cannot see the output
# device or the macOS permission; this does.
set -euo pipefail

APP="${1:-${HOME}/Applications/Quill.app}"
OUT="$(mktemp -d)"
cleanup() {
    kill "${PLAYER}" 2>/dev/null || true
    wait "${PLAYER}" 2>/dev/null || true
    /bin/rm -R "${OUT}"
}

(while :; do afplay -v 0.1 /System/Library/Sounds/Submarine.aiff; done) &
PLAYER=$!
trap cleanup EXIT
# `open` makes macOS check Quill's own permission, not the terminal's.
open -n -W --stderr "${OUT}/err.log" "${APP}" --args record --seconds 4 --out "${OUT}"

for TRACK in "${OUT}"/*/system.caf; do
    afinfo "${TRACK}" | grep -E 'Data format|estimated duration'
    if ! afconvert -f WAVE -d LEI16 "${TRACK}" "${OUT}/system.wav" 2>/dev/null \
        || [ "$(tail -c +4097 "${OUT}/system.wav" | tr -d '\0' | wc -c)" -lt 1000 ]; then
        printf 'FAIL: the system track has no sound.\n' >&2
        cat "${OUT}/err.log" >&2
        exit 1
    fi
done
printf 'OK: system audio is recorded.\n'

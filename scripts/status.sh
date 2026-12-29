#!/usr/bin/env bash
#
# status.sh — show whether the QEMU guest is running and its current network/UI state.
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN="$ROOT/.run"
PIDFILE="$RUN/qemu.pid"

echo "== meshcore-qemu-raspi status =="
[ -f "$RUN/meshcom-source.sha" ] && echo "source : $(cat "$RUN/meshcom-source.sha") ($(cat "$RUN/meshcom-source.timestamp" 2>/dev/null))"
[ -f "$RUN/qemu.version" ] && echo "qemu-v : $(tail -1 "$RUN/qemu.version")"
if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
	echo "qemu   : RUNNING (pid $(cat "$PIDFILE"))"
else
	echo "qemu   : not running"
fi
[ -f "$RUN/restarts" ] && echo "resets : $(cut -d' ' -f1 "$RUN/restarts") guest restart(s), last at $(cut -d' ' -f2 "$RUN/restarts")" || true
UART="$RUN/uart-latest.log"
if [ -f "$UART" ]; then
	echo "net    : $(grep -oE 'GOT_IP ip=[0-9.]+' "$UART" | tail -1 || echo 'no IP yet')"
	echo "web    : $(grep -cE 'WEBServer started|web\.state to=up' "$UART" 2>/dev/null || echo 0)x 'WEBServer started'; net-console: $(grep -cE 'Console started on port|io\.console what=start' "$UART" 2>/dev/null || echo 0)x"
fi
if command -v curl >/dev/null 2>&1; then
	code="$(curl -s --max-time 4 -o /dev/null -w '%{http_code}' http://127.0.0.1:18083/ 2>/dev/null || echo 000)"
	echo "http   : GET http://127.0.0.1:18083/ -> $code"
fi
exit 0

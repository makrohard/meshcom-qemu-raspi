#!/usr/bin/env bash
#
# test-run-supervisor.sh — tests for scripts/run.sh as the guest's supervisor and provisioner, and for
# scripts/stop.sh / scripts/status.sh. No QEMU and no network: a stub stands in for qemu-system-xtensa and
# plays the firmware's part from a plan (one mode per launch), including a console on 127.0.0.1:12323 and
# a web page on 127.0.0.1:18083 for run.sh's persisted-state check. Needs those two ports free.
#
# EXIT CODES: 0 = all cases passed (prints ALL PASS) · 1 = a failure (prints FAILURES).
# Each check is an eval'd string, so its variables look unexpanded/unused to shellcheck.
# shellcheck disable=SC2016,SC2034
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
T="$(mktemp -d)"
FAILS=0
ok()   { echo "  ok   $1"; }
bad()  { echo "  FAIL $1"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
# Process matches stay inside this run: only the two helpers below match processes, both by this run's "$T/".
G_ALL="$(grep -cE 'p[k]ill|p[g]rep' "$0")"; G_T="$(grep -E 'p[k]ill|p[g]rep' "$0" | grep -cF '"$T/[q]emu-stub"')"
check "process matches only through the two \$T-scoped helpers" '[ "$G_ALL" = 2 ] && [ "$G_T" = 2 ]'
# A stop right after a launch waits in armed() (the stub's TERM handler is set, run.sh wrote qemu.pid);
# forked() is the one wait inside the launch window.
G_L="$(grep -c "wait_for 'grep -q \"launch [0]" "$0")"
check "every wait for a first launch goes through armed() or forked()" '[ "$G_L" = 0 ]'
# run.sh starts a background job and reads $! only in launch(), where a stop waits until the job is held.
# A job line: a single & at the line end, optionally followed by fi or disown and by a comment.
G_BG="$(awk '/^launch\(\) \{/ { inl = 1 }
	{ a = ($0 ~ /[^&]&[[:space:]]*((fi|disown)[[:space:]]*)?(#.*)?$/); b = (index($0, "$!") > 0)
	  na += a; nb += b; if ((a || b) && !inl) out++ }
	inl && /^\}/ { inl = 0 }
	END { print na + 0, nb + 0, out + 0 }' "$REPO/scripts/run.sh")"
check "run.sh starts a background job and reads \$! only in launch()" '[ "$G_BG" = "2 1 0" ]'

for p in 12323 18083; do
	if (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then echo "SKIP-REFUSED: port $p is in use (a guest running?)"; exit 1; fi
done

# A sandbox copy of the deliverable with a dummy build.
R="$T/repo"; mkdir -p "$R/scripts" "$R/.work/MeshCom-Firmware/.pio/build/qemu-headless-extradio-gpsd"
cp "$REPO"/scripts/{run.sh,build-qemu.sh,stop.sh,status.sh,node-image.sh,node-efuse.sh} "$R/scripts/"
head -c $((4 * 1024 * 1024)) /dev/zero > "$R/.work/MeshCom-Firmware/.pio/build/qemu-headless-extradio-gpsd/flash.bin"
ENV=qemu-headless-extradio-gpsd

# The stub. Modes (one line of $STUB_PLAN per launch, consumed in order):
#   prov-ok            provisioning: prints CLIENT STARTED, echoes each command with its CR (run),
#                      acknowledges --netmode eth, exits 0
#   prov-fw PER [K]    the firmware's console on a slow guest: a command's text is echoed at once, its CR
#                      PER s later, when it runs and is saved to $STUB_FLASH; --setssid/--setpwd arm a
#                      self-reboot in 15·K s, --wifiap off and --netmode eth in 5·K s (each arming replaces
#                      the last); the reboot exits rc 0. With STUB_ASYNC=1 a whole "[TX];refuse…" line is
#                      printed inside each echo, after its fourth byte (the firmware's own lines can land
#                      between two echoed bytes)
#   With STUB_FMT=new the stub's own lines have the "~1 <uptime> <number> <level> <area>.<event> ..." format;
#   inside an echo it then prints one with a line end before it, as the firmware does, a "[QEMU]" line of
#   the overlay and a second one.
#   prov-noack         provisioning: CLIENT STARTED, exits 0 without the acknowledgement
#   prov-rc1           provisioning: CLIENT STARTED, exits 1
#   prov-hang          provisioning: CLIENT STARTED, never ends
#   boot SECS          a boot: Ethernet mode + console lines, a console and a web page; resets (rc 0)
#                      after SECS (inf = never). The first web request after a console close is closed
#                      unanswered; with STUB_WEB=dead every one is
#   boot-noterm        a boot that ignores TERM (needs KILL)
#   boot-exec-term     a boot whose TERM turns the process into another program (same PID, no guest)
#   exit1              QEMU fails at once (rc 1)
cat > "$T/qemu-stub" <<'EOF'
#!/usr/bin/env python3
import os, select, signal, socket, sys, threading, time
if sys.argv[1:2] == ["--version"]:
    print("QEMU emulator version 9.2.2"); sys.exit(0)
plan, state = os.environ["STUB_PLAN"], os.environ["STUB_STATE"]
lines = open(plan).read().splitlines()
n = int(open(state).read()) if os.path.exists(state) else 0
open(state, "w").write(str(n + 1))
mode = (lines[n] if n < len(lines) else "boot inf").split(" ", 2)
# a slow guest that rebooted before --netmode eth was saved provisions again (state, not the launch count)
fw = [l for l in lines[:n] if l.startswith("prov-fw")]
flash = os.environ["STUB_FLASH"]
if fw and "--netmode eth" not in (open(flash).read().splitlines() if os.path.exists(flash) else []):
    mode = fw[-1].split(" ", 2)
log = os.environ["STUB_LOG"]
def note(s):
    with open(log, "a") as f: f.write(s + "\n")
def out(s): sys.stdout.write(s + "\n"); sys.stdout.flush()
new = os.environ.get("STUB_FMT") == "new"
m = mode[0]
# TERM is handled before "launch N" is noted, so a test that saw the note can send it
if m == "boot-exec-term":
    signal.signal(signal.SIGTERM, lambda *a: (note("TERM-exec %d %d" % (n, os.getpid())), os.execv("/bin/sleep", ["sleep", "61"])))
elif m == "boot-noterm":
    signal.signal(signal.SIGTERM, lambda *a: note("TERM-ignored %d" % n))
else:
    signal.signal(signal.SIGTERM, lambda *a: (note("TERM %d" % n), sys.exit(0)))
note("launch %d %s" % (n, m))
if m == "exit1": sys.exit(1)
if m.startswith("prov"):
    out("~1 8.031 24 I sys.ready what=client" if new else "CLIENT STARTED")
    if m == "prov-rc1": time.sleep(0.5); sys.exit(1)
    if m == "prov-noack": time.sleep(1); sys.exit(0)
    if m == "prov-hang":
        while True: time.sleep(1)
    if m == "prov-fw":
        per, k = float(mode[1]), float(mode[2]) if len(mode) > 2 else 1.0
        fd, buf, reboot = sys.stdin.fileno(), b"", None
        def tick(until):  # one clock read a pass: a due reboot comes first, also in the pass that ends the wait
            while True:
                t = time.time()
                if reboot is not None and t >= reboot:
                    note("selfreboot %d" % n); sys.exit(0)
                if t >= until: return
                time.sleep(0.05)
        while True:
            if b"\n" not in buf:
                if select.select([fd], [], [], 0.05)[0]: buf += os.read(fd, 256)
                tick(time.time() + 0.01); continue
            line, buf = buf.split(b"\n", 1); c = line.strip().decode()
            if not c: continue
            if os.environ.get("STUB_ASYNC"):
                sys.stdout.write(c[:4] + ("\n~1 12.087 30 W app.fail text=\"mDNS addService failed\"\n"
                    "[QEMU]...ethmode: IP 10.0.2.15 reported (347 ms)\n~1 12.090 31 I sys.clock src=gps\n" if new
                    else "[TX];refuse;unconfigured;ms;106058;refused;1\n") + c[4:])
            else: sys.stdout.write(c)
            sys.stdout.flush()
            tick(time.time() + per)
            reply = ""
            if c in ("--setssid qemu0", "--setpwd qemu0000"): reply, reboot = "Auto. Reboot after 15 sec.", time.time() + 15 * k
            elif c == "--wifiap off": reboot = time.time() + 5 * k
            elif c == "--netmode eth": reply, reboot = "\n[CMD] netmode -> Ethernet", time.time() + 5 * k
            with open(os.environ["STUB_FLASH"], "a") as f: f.write(c + "\n")
            out("\r" + reply)
    got = []
    for raw in sys.stdin:
        c = raw.strip(); got.append(c); out(c + "\r")
        if c == "--netmode eth":
            out("[CMD] netmode -> Ethernet")
            with open(os.environ["STUB_STDIN"], "w") as f: f.write("\n".join(got) + "\n")
            time.sleep(0.5); sys.exit(0)
    sys.exit(0)
if m == "boot-exec-term":
    while True: time.sleep(0.2)
if m == "boot-noterm":
    while True: time.sleep(1)
secs = float("inf") if mode[1] == "inf" else float(mode[1])
info = "...NETWORK Mode:ETH ...MESH off ...EXTUDP off / Gateway off"
def serve(port, handler):
    srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port)); srv.listen(4)
    while True:
        c, _ = srv.accept(); threading.Thread(target=handler, args=(c,), daemon=True).start()
def console(c):
    c.sendall(b"OK\r\nMeshCom Console\r\nType --help for commands\r\n")
    try:
        req = c.recv(256)
        if b"--info" in req: c.sendall(("--info\n" + info + "\n...PASSWD <secret>\n").encode())
        if b"--pos" in req: c.sendall(("--pos\n...LAT: 48.0000 N\n" + "...GPS: on" + "\n").encode())
        time.sleep(0.2)
    finally: drop.set(); c.close()
drop = threading.Event()   # like the firmware: the first web client after a console close gets no answer
def web(c):
    c.recv(1024)
    if drop.is_set() or os.environ.get("STUB_WEB") == "dead": drop.clear(); c.close(); return
    c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"); c.close()
for p, h in ((12323, console), (18083, web)):
    threading.Thread(target=serve, args=(p, h), daemon=True).start()
if new: out("~1 10.678 26 I io.console what=start port=2323")   # no line for Ethernet mode in this format
else: out("[NET] Ethernet mode"); out("[CON ]...Console started on port 2323")
t0 = time.time()
while time.time() - t0 < secs: time.sleep(0.2)
note("reset %d" % n); sys.exit(0)
EOF
chmod +x "$T/qemu-stub"
export STUB_PLAN="$T/plan" STUB_STATE="$T/state" STUB_LOG="$T/stub.log" STUB_STDIN="$T/stdin" STUB_FLASH="$T/flash"
export FAST_RUN_S=2 RESTART_BUDGET=4 PROVISION_TIMEOUT=30
NODE="$T/node/node-flash.bin"
kill_stubs() { pkill -KILL -f "$T/[q]emu-stub" 2>/dev/null || true; }   # KILL: a boot-noterm stub ignores TERM
trap kill_stubs EXIT   # also clean remaining stubs if this test exits before its final cleanup
stub_pids() { pgrep -f "$T/[q]emu-stub"; }
reset_case() {
	kill_stubs
	rm -rf "$R/.run" "$T/node" "$STUB_STATE" "$STUB_LOG" "$STUB_STDIN" "$STUB_FLASH"; printf '%s\n' "$@" > "$STUB_PLAN"
}
start() { "$R/scripts/run.sh" --env "$ENV" --qemu "$T/qemu-stub" --node-image "$NODE" > "$T/run.out" 2>&1 & RP=$!; }
# wait_for COND N: up to N/2 s for COND; a wait that times out is a FAIL itself (every wait here is for an event)
wait_for() { local i; for i in $(seq 1 "$2"); do eval "$1" 2>/dev/null && return 0; sleep 0.5; done
	bad "no event within $(( $2 / 2 )) s: $1"; return 1; }
# finish [N]: wait up to N/2 s for run.sh; one still running then gets TERM, up to 15 s more (its stop_qemu takes up
# to 10 s), then KILL, and is reported as rc 124
# armed [MODE]: the stub noted "launch 0[ MODE]" (its TERM handler is set) and run.sh wrote qemu.pid (after QPID/QSTART)
armed() { wait_for "[ -s \"\$R/.run/qemu.pid\" ] && grep -q \"launch 0${1:+ $1}\" \"\$STUB_LOG\"" 20; }
# forked: a gated run.sh copy is inside launch()'s window (QEMU forked, its pid not yet held) and the stub's TERM
# handler is set
forked() { wait_for '[ -e "$R/.run/forked" ] && grep -q "launch 0" "$STUB_LOG"' 20; }
finish() { local i; for i in $(seq 1 "${1:-60}"); do kill -0 "$RP" 2>/dev/null || break; sleep 0.5; done
	if kill -0 "$RP" 2>/dev/null; then kill -TERM "$RP"
		for i in $(seq 1 30); do kill -0 "$RP" 2>/dev/null || break; sleep 0.5; done
		kill -KILL "$RP" 2>/dev/null; wait "$RP"; RC=124; else wait "$RP"; RC=$?; fi; }

echo "== provisioning"
# run.sh's PROVISION_CMDS for a *-gpsd env, in their order (the marker's sha is over this list)
CANON=("--setssid qemu0" "--setpwd qemu0000" "--webserver on" "--netconsole on" "--mesh off" "--gateway off" "--extudp off" "--gps on" "--wifiap off" "--netmode eth")
canon_sha() { printf '%s\n' "${CANON[@]}" | sha256sum | cut -d' ' -f1; }
reset_case prov-ok "boot inf"
start
wait_for 'grep -q "provisioning verified" "$T/run.out"' 40
check "a fresh node is provisioned, verified (the web page answers the second request) and the marker written" '[ -s "$NODE.provisioned" ]'
check "every command reaches UART0 once, the self-reboot ones last, --netmode eth at the end" \
	'[ "$(sed "/^$/d" "$STUB_STDIN" | sort)" = "$(printf "%s\n" "${CANON[@]}" | sort)" ] && [ "$(sed "/^$/d" "$STUB_STDIN" | tail -4 | tr "\n" "|")" = "--setssid qemu0|--setpwd qemu0000|--wifiap off|--netmode eth|" ]'
check "the marker names the command list's sha256 (the settings, not the send order)" '[ "$(cut -d" " -f2 "$NODE.provisioned")" = "$(canon_sha)" ]'
check "the --info reply is never written (no password field in any log)" '! grep -rq "PASSWD" "$R/.run" "$T/run.out"'
check "the --pos reply is never written (no position in any log)" 'grep -q "provisioning verified" "$T/run.out" && ! grep -rq "LAT: 48" "$R/.run" "$T/run.out"'
check "uart-latest.log points at the supervised boot" '[ "$(readlink "$R/.run/uart-latest.log")" != "" ] && ! readlink "$R/.run/uart-latest.log" | grep -q provision'
"$R/scripts/stop.sh" > "$T/stop.out"; finish
check "stop.sh stops the runner, which exits 0" '[ "$RC" = 0 ] && grep -q "TERM 1" "$STUB_LOG"'
printf '%s\n' "boot inf" > "$STUB_PLAN"; rm -f "$STUB_STATE" "$R/.run/qemu.pid"
start; armed boot
check "a second start with the marker does not provision again" '! grep -q "provisioning the node" "$T/run.out"'
"$R/scripts/stop.sh" >/dev/null; finish
echo "stamp other" > "$NODE.provisioned"; printf '%s\n' prov-ok "boot inf" > "$STUB_PLAN"; rm -f "$STUB_STATE"
start; wait_for 'grep -q "provisioning verified" "$T/run.out"' 40
check "a marker for another command list provisions again" 'grep -q "provisioning the node" "$T/run.out"'
"$R/scripts/stop.sh" >/dev/null; finish
reset_case prov-ok "boot inf"
STUB_WEB=dead start; wait_for 'grep -q "provisioning check: web answered" "$T/run.out"' 40
check "a web page that never answers: the check fails, no marker" '[ ! -e "$NODE.provisioned" ] && ! grep -q "provisioning verified" "$T/run.out"'
"$R/scripts/stop.sh" >/dev/null; finish

echo "== provisioning on a slow guest (the Zero 2 W: the console is read slower than one line per second)"
reset_case "prov-fw 2.5" "boot inf"
PROVISION_TIMEOUT=120 start; wait_for 'grep -q "provisioning verified" "$T/run.out"' 150
check "one command per 2.5 s, self-reboot 15 s after --setssid: provisioned, every setting saved once, the marker written" \
	'[ -s "$NODE.provisioned" ] && [ "$(sort "$STUB_FLASH")" = "$(printf "%s\n" "${CANON[@]}" | sort)" ]'
"$R/scripts/stop.sh" >/dev/null; finish
reset_case "prov-fw 3 0.5" "prov-fw 3 0.5" "boot inf"
PROVISION_TIMEOUT=120 start; wait_for 'grep -q "provisioning verified" "$T/run.out"' 150
check "a self-reboot before the last command: booted again, the rest sent, every setting saved once" \
	'[ -s "$NODE.provisioned" ] && grep -q "rebooted itself before --netmode eth" "$T/run.out" && [ "$(sort "$STUB_FLASH")" = "$(printf "%s\n" "${CANON[@]}" | sort)" ]'
"$R/scripts/stop.sh" >/dev/null; finish

reset_case "prov-fw 0.3" "boot inf"
STUB_ASYNC=1 PROVISION_TIMEOUT=60 start; wait_for 'grep -q "provisioning verified" "$T/run.out"' 80
check "a firmware line printed inside a command's echo does not hide that the command ran" \
	'[ -s "$NODE.provisioned" ] && grep -aq -- "--me\[TX\];refuse" "$R"/.run/uart-provision-*.log'
"$R/scripts/stop.sh" >/dev/null; finish
reset_case "prov-fw 0.3" "boot inf"
STUB_FMT=new STUB_ASYNC=1 PROVISION_TIMEOUT=60 start; wait_for 'grep -q "provisioning verified" "$T/run.out"' 80
check "the same with firmware lines in the ~1 format, which cut the echo at a line end" \
	'[ -s "$NODE.provisioned" ] && grep -aqx "sh off.*" "$R"/.run/uart-provision-*.log'
"$R/scripts/stop.sh" >/dev/null; finish

# (the exported PROVISION_TIMEOUT=30 lies above finish 40 = 20 s: these end on the stub's own exit)
for c in "prov-noack|no acknowledgement" "prov-rc1|QEMU exited rc=1"; do
	mode="${c%%|*}"; msg="${c#*|}"
	reset_case "$mode" "boot inf"
	start; finish 40
	check "$mode -> rc 3, no marker ($msg)" '[ "$RC" = 3 ] && [ ! -e "$NODE.provisioned" ] && grep -q "$msg" "$T/run.out"'
done
reset_case prov-hang "boot inf"
PROVISION_TIMEOUT=3 start; finish 40
check "prov-hang -> rc 3, no marker (a timeout)" '[ "$RC" = 3 ] && [ ! -e "$NODE.provisioned" ] && grep -q "provisioning FAILED: timeout" "$T/run.out"'
# A node image that exists, with a marker for another command list (node-image.sh keeps the marker of an
# existing image; it removes one only when it creates or resets the image).
other_marker() { mkdir -p "$(dirname "$NODE")"; "$R/scripts/node-image.sh" "$R/.work/MeshCom-Firmware/.pio/build/$ENV/flash.bin" "$NODE" >/dev/null
	echo "2026-01-01T00:00:00Z other" > "$NODE.provisioned"; }
reset_case prov-noack "boot inf"; other_marker
start; finish 40
check "a marker for another list, provisioning fails -> rc 3, the marker removed" '[ "$RC" = 3 ] && [ ! -e "$NODE.provisioned" ]'
reset_case prov-hang; other_marker
start; armed
kill -TERM "$RP"; finish
check "a marker for another list, TERM during provisioning -> rc 0, the marker removed" '[ "$RC" = 0 ] && [ ! -e "$NODE.provisioned" ]'
reset_case prov-hang
start; armed
kill -TERM "$RP"; finish
check "TERM during provisioning -> rc 0, no marker, the stub stopped" '[ "$RC" = 0 ] && [ ! -e "$NODE.provisioned" ] && grep -q "TERM 0" "$STUB_LOG"'
reset_case prov-hang; mkdir -p "$R/.run"; echo old > "$R/.run/uart-old.log"; ln -sf uart-old.log "$R/.run/uart-latest.log"
start; armed
check "an old uart-latest.log is gone while provisioning runs" '[ ! -e "$R/.run/uart-latest.log" ]'
kill -TERM "$RP"; finish

echo "== supervision"
mark() { mkdir -p "$(dirname "$NODE")"; "$R/scripts/node-image.sh" "$R/.work/MeshCom-Firmware/.pio/build/$ENV/flash.bin" "$NODE" >/dev/null; \
	printf '%s\n' "--setssid qemu0" "--setpwd qemu0000" "--webserver on" "--netconsole on" "--mesh off" "--gateway off" "--extudp off" "--gps on" "--wifiap off" "--netmode eth" \
	| sha256sum | cut -d' ' -f1 | sed 's/^/2026-01-01T00:00:00Z /' > "$NODE.provisioned"; }
# a frozen clock (`date +%s` only; every other date call is the real one): each run measures 0 s at any speed
mkdir -p "$T/clock"; printf '#!/bin/sh\nif [ "$*" = +%%s ]; then echo 1000000000; else exec %s "$@"; fi\n' "$(command -v date)" > "$T/clock/date"
chmod +x "$T/clock/date"
reset_case "boot 0.3" "boot 0.3" "boot 0.3" "boot inf"; mark
PATH="$T/clock:$PATH" start; finish 40
check "3 runs shorter than FAST_RUN_S in a row -> rc 75" '[ "$RC" = 75 ] && grep -q "3 runs shorter" "$T/run.out"'
reset_case "boot 2.5" "boot 0.3" "boot 0.3" "boot 2.5" "boot 0.3" "boot inf"; mark
RESTART_BUDGET=10 start; wait_for 'grep -q "launch 5" "$STUB_LOG"' 60
check "a run of at least FAST_RUN_S resets the fast count" 'kill -0 "$RP" 2>/dev/null && grep -q "restart #5" "$T/run.out"'
check "each restart is recorded in .run/restarts" '[ "$(cut -d" " -f1 "$R/.run/restarts")" = 5 ]'
"$R/scripts/stop.sh" >/dev/null; finish
reset_case "boot 2.2" "boot 2.2" "boot 2.2" "boot 2.2" "boot 2.2" "boot inf"; mark
start; finish 80
check "more than RESTART_BUDGET restarts within an hour -> rc 75" '[ "$RC" = 75 ] && grep -q "more than 4 restarts" "$T/run.out"'
reset_case exit1; mark
start; finish 20
check "QEMU exiting rc 1 -> rc 5" '[ "$RC" = 5 ] && grep -q "QEMU exited rc=1" "$T/run.out"'
reset_case boot-noterm; mark
start; armed
t0=$(date +%s); kill -TERM "$RP"; finish 40; dt=$(( $(date +%s) - t0 ))
check "a guest ignoring TERM is killed after about 10 s, rc 0" '[ "$RC" = 0 ] && grep -q "TERM-ignored 0" "$STUB_LOG" && [ "$dt" -ge 9 ] && ! stub_pids >/dev/null'
reset_case boot-exec-term; mark
start; armed
kill -TERM "$RP"; finish 40
EXPID="$(sed -n 's/^TERM-exec 0 //p' "$STUB_LOG")"   # the stub's own pid, now running "sleep 61"
check "a guest PID that became another program while TERM was pending is not killed, rc 0" \
	'[ "$RC" = 0 ] && [ -n "$EXPID" ] && [ "$(tr "\0" " " < "/proc/$EXPID/cmdline")" = "sleep 61 " ] && grep -q "no longer this run" "$T/run.out"'
[ -n "$EXPID" ] && [ "$(tr "\0" " " 2>/dev/null < "/proc/$EXPID/cmdline")" = "sleep 61 " ] && kill "$EXPID" 2>/dev/null
reset_case "boot inf" exit1; mark
start; armed
kill -TERM "$RP"; finish
check "a stop during a run launches nothing more" '[ "$RC" = 0 ] && grep -q "TERM 0" "$STUB_LOG" && ! grep -q "launch 1" "$STUB_LOG"'
# The window between launch()'s fork and QPID=$! is too short to hit by timing; a copy of run.sh holds it open at
# a file gate, so the TERM lands inside it. Both launches go through it. The gate ends by itself after 10 s and
# then leaves "expired": a case whose TERM came after the gate proves nothing, so the checks refuse that marker.
sed 's|^\tQPID=\$!; |\t: > "$RUN/forked"; for _ in $(seq 1 100); do [ -e "$RUN/go" ] \&\& break; sleep 0.1; done; [ -e "$RUN/go" ] \|\| : > "$RUN/expired"; QPID=$!; |' \
	"$REPO/scripts/run.sh" > "$R/scripts/run.sh"
GATED="$(grep -cF ': > "$RUN/forked"; for _ in' "$R/scripts/run.sh")"
reset_case "boot inf"; mark
start; forked
kill -TERM "$RP"; : > "$R/.run/go"; finish 40
check "a stop between QEMU's fork and run.sh holding its pid still stops it, rc 0" \
	'[ "$GATED" = 1 ] && [ ! -e "$R/.run/expired" ] && [ "$RC" = 0 ] && grep -q "TERM 0" "$STUB_LOG" && ! stub_pids >/dev/null'
reset_case prov-hang
start; forked
kill -TERM "$RP"; : > "$R/.run/go"; finish 40
check "the same stop in the provisioning launch's window stops it, rc 0, no marker" \
	'[ ! -e "$R/.run/expired" ] && [ "$RC" = 0 ] && [ ! -e "$NODE.provisioned" ] && grep -q "TERM 0" "$STUB_LOG" && ! stub_pids >/dev/null'
cp "$REPO/scripts/run.sh" "$R/scripts/run.sh"; kill_stubs

echo "== ownership (stop.sh, a second runner, status.sh)"
reset_case "boot inf"; mark
start; armed
"$R/scripts/run.sh" --env "$ENV" --qemu "$T/qemu-stub" --node-image "$T/other/node.bin" > "$T/run2.out" 2>&1; rc2=$?
check "a second run.sh in the same checkout is refused" '[ "$rc2" = 1 ] && grep -q "another run.sh" "$T/run2.out"'
sleep 100 & DECOY=$!
cp "$R/.run/run.pid" "$T/run.pid.real"; echo "$DECOY" > "$R/.run/run.pid"; echo "$DECOY" > "$R/.run/qemu.pid"
"$R/scripts/stop.sh" > "$T/stop2.out"; src=$?
check "stop.sh does not signal a reused pid (rc 0)" '[ "$src" = 0 ] && kill -0 "$DECOY" 2>/dev/null && grep -q "not this checkout" "$T/stop2.out"'
kill "$DECOY"
# Another runner's guest: a qemu-system-xtensa with a node image on its own MTD drive, but another
# runner's monitor socket. A stale qemu.pid naming it must not be signalled.
mkdir -p "$T/other"; printf '#!/usr/bin/env python3\nimport time\ntime.sleep(100)\n' > "$T/other/qemu-system-xtensa"; chmod +x "$T/other/qemu-system-xtensa"
"$T/other/qemu-system-xtensa" -drive "file=$T/other/node.bin,if=mtd,format=raw" -monitor "unix:$T/other/monitor.sock,server=on,wait=off" & OTHERQ=$!
wait_for 'tr "\0" " " < "/proc/$OTHERQ/cmdline" | grep -q "if=mtd"' 20
tr '\0' ' ' < "/proc/$OTHERQ/cmdline" > "$T/other/cmdline"   # the decoy passes the generic predicate
check "the decoy looks like a guest (qemu-system-xtensa, an MTD .bin drive)" 'grep -q "qemu-system-xtensa .*-drive file=.*\.bin,if=mtd" "$T/other/cmdline"'
echo "$OTHERQ" > "$R/.run/qemu.pid"; echo 99999999 > "$R/.run/run.pid"
"$R/scripts/stop.sh" > "$T/stop4.out"; src4=$?
check "stop.sh does not signal another runner's QEMU named by a stale qemu.pid (rc 0)" '[ "$src4" = 0 ] && kill -0 "$OTHERQ" 2>/dev/null && grep -q "not a running guest" "$T/stop4.out"'
kill "$OTHERQ" 2>/dev/null; wait "$OTHERQ" 2>/dev/null
# A runner PID that stops being the runner during stop.sh's wait (it drops run.lock and becomes another
# program, same PID): the SIGKILL after the wait must not reach it.
bash -c 'exec 8>"$1"; trap "exec 8>&-; exec sleep 62" TERM; : > "$2"; while :; do sleep 0.2; done' _ "$R/.run/run.lock" "$T/fr.ready" & FR=$!
wait_for '[ -e "$T/fr.ready" ]' 20; echo "$FR" > "$R/.run/run.pid"; echo 99999999 > "$R/.run/qemu.pid"
"$R/scripts/stop.sh" > "$T/stop5.out"; src5=$?
check "stop.sh does not SIGKILL a runner PID that became another program during the wait (rc 0)" \
	'[ "$src5" = 0 ] && kill -0 "$FR" 2>/dev/null && grep -q "no longer the process that was checked" "$T/stop5.out"'
kill "$FR" 2>/dev/null; wait "$FR" 2>/dev/null
cp "$T/run.pid.real" "$R/.run/run.pid"; echo "$(stub_pids | head -1)" > "$R/.run/qemu.pid"
"$R/scripts/status.sh" > "$T/status.out"; ssrc=$?
check "status.sh shows a running guest, rc 0" '[ "$ssrc" = 0 ]'
"$R/scripts/stop.sh" >/dev/null; finish
"$R/scripts/stop.sh" > "$T/stop3.out"; s3=$?
"$R/scripts/status.sh" > "$T/status2.out"; s4=$?
check "stop.sh and status.sh return 0 with nothing running" '[ "$s3" = 0 ] && [ "$s4" = 0 ] && grep -q "nothing was running" "$T/stop3.out"'

echo "== host libraries (the QEMU binary's own ldd closure)"
# A fake ldd first on PATH prints $FAKE_LDD for the QEMU binary; every case above runs the real ldd on the stub
# script ("not a dynamic executable", no "=> not found" line), which must pass.
mkdir -p "$T/fakebin"; printf '#!/bin/sh\nprintf "%%b" "$FAKE_LDD"\n' > "$T/fakebin/ldd"; chmod +x "$T/fakebin/ldd"
LIBC='\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f0000000000)\n'
reset_case "boot inf"
FAKE_LDD="$LIBC"'\tlibfoo.so.9 => not found\n' PATH="$T/fakebin:$PATH" start; finish 20
check "a library the QEMU binary links but the host lacks refuses the start, naming it" \
	'[ "$RC" = 1 ] && grep -q "cannot load libfoo.so.9 " "$T/run.out" && [ ! -s "$STUB_LOG" ]'
check "that refusal gives no libslirp0 command for another library" '! grep -q "Install with" "$T/run.out"'
reset_case "boot inf"
FAKE_LDD="$LIBC"'\tlibslirp.so.0 => not found\n' PATH="$T/fakebin:$PATH" start; finish 20
check "a missing libslirp.so.0 refuses the start with the copyable install command" \
	'[ "$RC" = 1 ] && grep -q "cannot load libslirp.so.0 " "$T/run.out" && grep -qx "Install with: sudo apt-get install -y libslirp0" "$T/run.out" && [ ! -s "$STUB_LOG" ]'
reset_case "boot inf"
FAKE_LDD="$LIBC"'\tlibfoo.so.9 => not found\n\tlibslirp.so.0 => not found\n\tlibbar.so.2 => not found\n' PATH="$T/fakebin:$PATH" start; finish 20
check "several missing libraries are all named; libslirp0's command also when it is not the first" \
	'[ "$RC" = 1 ] && grep -q "cannot load libfoo.so.9 libslirp.so.0 libbar.so.2 " "$T/run.out" && grep -qx "Install with: sudo apt-get install -y libslirp0" "$T/run.out" && [ ! -s "$STUB_LOG" ]'
reset_case "boot inf"
FAKE_LDD="$LIBC" PATH="$T/fakebin:$PATH" start; armed
check "a complete closure starts the guest (a slirp the binary links statically is no host prerequisite)" 'grep -q "launch 0" "$STUB_LOG"'
"$R/scripts/stop.sh" >/dev/null; finish

kill_stubs
[ "$FAILS" -eq 0 ] && rm -rf "$T" || echo "(kept: $T)"
if [ "$FAILS" -eq 0 ]; then echo "ALL PASS"; exit 0; fi
echo "FAILURES: $FAILS"; exit 1

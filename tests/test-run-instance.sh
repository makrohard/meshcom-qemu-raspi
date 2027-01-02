#!/usr/bin/env bash
#
# test-run-instance.sh — a second guest on one host (the test lab's two-node MeshCom row): run.sh's
# --instance <n> moves the two host ports, the run directory and the persisted-state check to that
# instance; n = 0 (the default) is exactly the single-guest QEMU argv (the whole vector is pinned);
# --xr-redirect adds the per-connection guestfwd (socat per connection) that sends the firmware's external-radio address to the
# instance's own bridge; --ports gives the two host ports explicitly (instance 12 here: 0-99). A stub stands in for qemu-system-xtensa: it provisions, then serves a console
# and a web page on the ports run.sh gave it.
# No QEMU, no network. Needs ports 12323/18083, 12333/18093 and 12456/18216 free: never run it in parallel with
# tests/test-run-supervisor.sh (same ports, same stub name); boot-gates.yml runs them one after another.
#
# EXIT CODES: 0 = all cases passed (prints ALL PASS) · 1 = a failure (prints FAILURES).
# Each check is an eval'd string, so its variables look unexpanded/unused to shellcheck.
# shellcheck disable=SC2016,SC2034
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$HERE/.."
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FAILS=0
ok()   { echo "  ok   $1"; }
bad()  { echo "  FAIL $1"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
# wait_line FILE REGEX SECONDS: block until the runner writes a line matching REGEX (event-driven, no poll);
# the tail feeding grep is killed and reaped afterwards, so none outlives the wait. rc 124 on timeout.
wait_line() {
	local fd tp rc
	exec {fd}< <(exec tail -n +1 -F "$1" 2> /dev/null); tp=$!
	timeout "$3" grep -m1 -qE -- "$2" <&"$fd"; rc=$?
	kill "$tp" 2> /dev/null; wait "$tp" 2> /dev/null; exec {fd}<&-
	return "$rc"
}

R="$T/repo"; mkdir -p "$R/scripts" "$R/.work/MeshCom-Firmware/.pio/build/qemu-headless"
cp "$REPO"/scripts/{run.sh,build-qemu.sh,stop.sh,node-image.sh,node-efuse.sh} "$R/scripts/"
head -c $((4 * 1024 * 1024)) /dev/zero > "$R/.work/MeshCom-Firmware/.pio/build/qemu-headless/flash.bin"

# The stub: first launch = provisioning (acknowledges --netmode eth), later launches = a boot that serves
# --info on the console port and 200 on the web port, both read from its own -nic argument.
cat > "$T/qemu-stub" <<'EOF'
#!/usr/bin/env python3
import os, re, socket, sys, threading, time
if sys.argv[1:2] == ["--version"]:
    print("QEMU emulator version 9.2.2"); sys.exit(0)
open(os.environ["STUB_ARGS"], "a").write("\n".join(sys.argv[1:]) + "\n--\n")
nic = next(a for a in sys.argv if a.startswith("user,"))
web, con = (int(p) for p in re.findall(r"hostfwd=tcp:127\.0\.0\.1:(\d+)-", nic))
state = os.environ["STUB_STATE"]
first = not os.path.exists(state); open(state, "w").write("1")
def out(s): sys.stdout.write(s + "\n"); sys.stdout.flush()
if first:
    out("CLIENT STARTED")
    for raw in sys.stdin:
        out(raw.strip() + "\r")                # the firmware echoes each command and its CR on UART0
        if raw.strip() == "--netmode eth":
            out("[CMD] netmode -> Ethernet"); time.sleep(0.3); sys.exit(0)
    sys.exit(0)
def serve(port, reply):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", port)); s.listen(4)
    while True:
        c, _ = s.accept(); time.sleep(0.2); c.sendall(reply); c.close()
info = b"MeshCom Console\r\n...NETWORK Mode:ETH ...MESH off ...EXTUDP off / Gateway off\r\n"
threading.Thread(target=serve, args=(con, info), daemon=True).start()
threading.Thread(target=serve, args=(web, b"HTTP/1.0 200 OK\r\n\r\n"), daemon=True).start()
out("[NET] Ethernet mode"); out("Console started on port 2323")
while True: time.sleep(1)
EOF
chmod +x "$T/qemu-stub"
export STUB_ARGS="$T/args" STUB_STATE="$T/state"
NIC1="user,id=net0,model=open_eth,hostfwd=tcp:127.0.0.1:18093-:80,hostfwd=tcp:127.0.0.1:12333-:2323,guestfwd=tcp:10.0.2.100:7000-cmd:socat -t 30 - TCP:127.0.0.1:7001,,keepalive"

echo "== a second instance, provisioned and verified on its own ports"
"$R/scripts/run.sh" --qemu "$T/qemu-stub" --node-image "$T/b/node.bin" --instance 1 \
	--xr-redirect 7000:7001 > "$T/run1.out" 2>&1 &
RUNNER=$!
for _ in $(seq 1 60); do [ -f "$T/b/node.bin.provisioned" ] && break; sleep 1; done
check "--instance 1: every launch uses the moved ports and the redirect" \
	'grep -qx "$NIC1" "$STUB_ARGS" && ! grep -q "18083\|12323" "$STUB_ARGS"'
check "--instance 1: the persisted-state check reads its own ports (marker written)" '[ -f "$T/b/node.bin.provisioned" ]'
check "--instance 1: its pid files are in .run/1/" '[ -f "$R/.run/1/run.pid" ] && [ -f "$R/.run/1/qemu.pid" ]'
check "--instance 1: it announces its own web port" 'grep -q "127.0.0.1:18093/" "$T/run1.out"'
"$R/scripts/stop.sh" --instance 1 > "$T/stop1.out" 2>&1
wait "$RUNNER" 2>/dev/null
check "stop.sh --instance 1 stops that runner" '! kill -0 "$RUNNER" 2>/dev/null && grep -q "SIGTERM to the runner" "$T/stop1.out"'

echo "== the default is the single-guest layout"
rm -f "$STUB_STATE"; : > "$STUB_ARGS"
"$R/scripts/run.sh" --qemu "$T/qemu-stub" --node-image "$T/a/node.bin" > "$T/run0.out" 2>&1 &
RUNNER=$!
for _ in $(seq 1 60); do [ -f "$T/a/node.bin.provisioned" ] && break; sleep 1; done
# One complete default QEMU invocation, captured with this stub from run.sh at d1b73c84 (before
# --instance); $T stands for the temp root. Every launch without the flag must be exactly this vector.
cat > "$T/argv0.expected" <<'ARGV'
-nographic
-no-reboot
-machine
esp32
-m
4M
-drive
file=$T/a/node.bin,if=mtd,format=raw
-drive
file=$T/a/node.bin.efuse,if=none,format=raw,id=efuse
-global
driver=nvram.esp32.efuse,property=drive,value=efuse
-nic
user,id=net0,model=open_eth,hostfwd=tcp:127.0.0.1:18083-:80,hostfwd=tcp:127.0.0.1:12323-:2323
-global
driver=timer.esp32.timg,property=wdt_disable,value=true
-serial
mon:stdio
-monitor
unix:$T/repo/.run/monitor.sock,server=on,wait=off
--
ARGV
argv0_same() {
	local blocks; blocks="$(grep -cx -- "--" "$STUB_ARGS")"
	[ "$blocks" -ge 1 ] || return 1
	for _ in $(seq 1 "$blocks"); do cat "$T/argv0.expected"; done | diff -q - <(sed "s|$T|\$T|g" "$STUB_ARGS") > /dev/null
}
check "no flag: every launch's whole QEMU argv is the pre-instance one" \
	'[ -f "$T/a/node.bin.provisioned" ] && argv0_same'
check "no flag: the pid files are in .run/" '[ -f "$R/.run/run.pid" ]'
"$R/scripts/stop.sh" > /dev/null 2>&1; wait "$RUNNER" 2>/dev/null

echo "== stopping one instance leaves the other running"
"$R/scripts/run.sh" --qemu "$T/qemu-stub" --node-image "$T/a/node.bin" > "$T/r0.out" 2>&1 &
R0=$!
"$R/scripts/run.sh" --qemu "$T/qemu-stub" --node-image "$T/b/node.bin" --instance 1 > "$T/r1.out" 2>&1 &
R1=$!
for _ in $(seq 1 40); do [ -f "$R/.run/qemu.pid" ] && [ -f "$R/.run/1/qemu.pid" ] && break; sleep 0.5; done
Q0="$(cat "$R/.run/qemu.pid")"; Q1="$(cat "$R/.run/1/qemu.pid")"
"$R/scripts/stop.sh" --instance 1 > /dev/null 2>&1; wait "$R1" 2>/dev/null
check "stop.sh --instance 1 leaves instance 0's runner and guest running" \
	'kill -0 "$R0" 2>/dev/null && kill -0 "$Q0" 2>/dev/null && ! kill -0 "$Q1" 2>/dev/null'
"$R/scripts/run.sh" --qemu "$T/qemu-stub" --node-image "$T/b/node.bin" --instance 1 > "$T/r1b.out" 2>&1 &
R1=$!
for _ in $(seq 1 40); do [ "$(cat "$R/.run/1/qemu.pid" 2>/dev/null)" != "$Q1" ] && [ -f "$R/.run/1/qemu.pid" ] && break; sleep 0.5; done
Q1="$(cat "$R/.run/1/qemu.pid")"
"$R/scripts/stop.sh" > /dev/null 2>&1; wait "$R0" 2>/dev/null
check "plain stop.sh leaves instance 1's runner and guest running" \
	'kill -0 "$R1" 2>/dev/null && kill -0 "$Q1" 2>/dev/null && ! kill -0 "$Q0" 2>/dev/null'
"$R/scripts/stop.sh" --instance 1 > /dev/null 2>&1; wait "$R1" 2>/dev/null

echo "== explicit ports (one guest per radio: the caller's port plan) on a two-digit instance"
rm -f "$STUB_STATE"; : > "$STUB_ARGS"
NIC12="user,id=net0,model=open_eth,hostfwd=tcp:127.0.0.1:18216-:80,hostfwd=tcp:127.0.0.1:12456-:2323,guestfwd=tcp:10.0.2.100:7000-cmd:socat -t 30 - TCP:127.0.0.1:7133,,keepalive"
"$R/scripts/run.sh" --qemu "$T/qemu-stub" --node-image "$T/c/node.bin" --instance 12 --ports 18216:12456 \
	--xr-redirect 7000:7133 > "$T/run12.out" 2>&1 &
RUNNER=$!
check "the runner reports its provisioning verified (not a timeout, not a failure)" \
	'wait_line "$T/run12.out" "provisioning verified" 60'
check "the wait leaves no tail behind" '! pgrep -a tail | grep -qF -- "$T/run12.out"'
check "--ports: every launch uses exactly the given ports and the redirect" \
	'grep -qx "$NIC12" "$STUB_ARGS" && ! grep -q "18203\|12443" "$STUB_ARGS"'
# The forward's own command, as QEMU gets it (`,,` is a comma in the -nic option), against a stand-in bridge: the
# firmware sends and half-closes, the bridge answers 2 s later, and the answer still arrives (socat -t 30).
XRCMD="$(sed -n 's/.*,guestfwd=tcp:[^,]*-cmd://p' "$STUB_ARGS" | head -1)"; XRCMD="${XRCMD//,,/,}"
half="$(timeout 30 python3 - "$XRCMD" <<'EOF'
import shlex, socket, subprocess, sys, threading, time
srv = socket.socket(); srv.bind(("127.0.0.1", 0)); srv.listen(1)
cmd = shlex.split(sys.argv[1].replace("7133", str(srv.getsockname()[1])))
def bridge():
    c, _ = srv.accept(); got = b""
    while (d := c.recv(64)):
        got += d
    time.sleep(2); c.sendall(b"reply:" + got); c.close()
threading.Thread(target=bridge, daemon=True).start()
p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
p.stdin.write(b"XR-hello"); p.stdin.close()
print("halfclose", p.stdout.read() == b"reply:XR-hello" and p.wait() == 0)
EOF
)"
check "the forward relays a reply that comes 2 s after the firmware's half-close" '[ "$half" = "halfclose True" ]'
check "--ports: the persisted-state check reads the given console port (marker written)" '[ -f "$T/c/node.bin.provisioned" ]'
check "--instance 12: its pid files are in .run/12/" '[ -f "$R/.run/12/run.pid" ] && [ -f "$R/.run/12/qemu.pid" ]'
check "--ports: it announces the given web port" 'grep -q "127.0.0.1:18216/" "$T/run12.out"'
"$R/scripts/stop.sh" --instance 12 > "$T/stop12.out" 2>&1
wait "$RUNNER" 2>/dev/null
check "stop.sh --instance 12 stops that runner" '! kill -0 "$RUNNER" 2>/dev/null && grep -q "SIGTERM to the runner" "$T/stop12.out"'

echo "== refusals"
# A refusal exits 2 before QEMU starts; an input wrongly accepted would boot a guest, so each call is bounded (124).
for bad in 1023:12456 18216 18216:18216 18216:12456,x 65536:12456 018216:12456; do
	timeout 20 "$R/scripts/run.sh" --qemu "$T/qemu-stub" --ports "$bad" > "$T/badp.out" 2>&1; rc=$?
	check "--ports $bad is refused" '[ "$rc" = 2 ] && grep -q "ports must be" "$T/badp.out"'
done
timeout 20 "$R/scripts/run.sh" --qemu "$T/qemu-stub" --ports "" > "$T/badpe.out" 2>&1; rc=$?
check "an empty --ports is refused with 2" '[ "$rc" = 2 ] && grep -q "ports must be" "$T/badpe.out"'
timeout 20 "$R/scripts/run.sh" --qemu "$T/qemu-stub" --instance "" > "$T/badie.out" 2>&1; rc=$?
check "an empty --instance is refused with 2" '[ "$rc" = 2 ] && grep -q "instance must be 0-99" "$T/badie.out"'
for bad in 7000:65536 7000:0 7000:1023 99999:7133 0:7133 07000:7133; do
	timeout 20 "$R/scripts/run.sh" --qemu "$T/qemu-stub" --xr-redirect "$bad" > "$T/badx.out" 2>&1; rc=$?
	check "--xr-redirect $bad is refused" '[ "$rc" = 2 ] && grep -q "xr-redirect must be" "$T/badx.out"'
done
timeout 20 "$R/scripts/run.sh" --qemu "$T/qemu-stub" --instance 100 > "$T/bad100.out" 2>&1; rc=$?
check "instance 100 is refused" '[ "$rc" = 2 ] && grep -q "instance must be 0-99" "$T/bad100.out"'
"$R/scripts/stop.sh" --instance 100 > /dev/null 2>&1; rc=$?
check "stop.sh refuses instance 100 with 2" '[ "$rc" = 2 ]'
"$R/scripts/run.sh" --qemu "$T/qemu-stub" --instance x > "$T/bad.out" 2>&1; rc=$?
check "a non-digit instance is refused" '[ "$rc" = 2 ] && grep -q "instance must be" "$T/bad.out"'
"$R/scripts/run.sh" --qemu "$T/qemu-stub" --xr-redirect 7000 > "$T/bad2.out" 2>&1; rc=$?
check "a redirect without a host port is refused" '[ "$rc" = 2 ] && grep -q "xr-redirect must be" "$T/bad2.out"'
"$R/scripts/run.sh" --qemu "$T/qemu-stub" --xr-redirect "7000:7001,hostfwd=tcp::2222-:22" > "$T/bad3.out" 2>&1; rc=$?
check "a redirect with trailing text is refused (nothing reaches -nic)" '[ "$rc" = 2 ] && grep -q "xr-redirect must be" "$T/bad3.out"'
"$R/scripts/stop.sh" --instance x > "$T/bad4.out" 2>&1; rc=$?
check "stop.sh refuses an invalid --instance with 2" '[ "$rc" = 2 ]'
# --xr-redirect runs socat per connection: without it on PATH the runner stops by name, before its run directory.
mkdir -p "$T/nosocat"; ln -s "$(command -v dirname)" "$T/nosocat/dirname"; TO="$(command -v timeout)"
PATH="$T/nosocat" "$TO" 20 "$BASH" "$R/scripts/run.sh" --qemu "$T/qemu-stub" --instance 7 --xr-redirect 7000:7001 \
	> "$T/nosocat.out" 2>&1; rc=$?
check "--xr-redirect without socat is refused with 1, by name, before .run/7" \
	'[ "$rc" = 1 ] && grep -q "needs socat" "$T/nosocat.out" && [ ! -e "$R/.run/7" ]'

if [ "$FAILS" -eq 0 ]; then echo "ALL PASS"; exit 0; fi
echo "FAILURES: $FAILS"; exit 1

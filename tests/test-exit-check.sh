#!/usr/bin/env bash
#
# test-exit-check.sh — offline tests of the script in .github/workflows/qemu-patch-exit-check.yml: a read that
# fails is tried up to three times, and one that keeps failing is never taken for an answer.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fail=0
same() { if [ "$2" = "$3" ]; then echo "  ok:   $1"; else echo "  FAIL: $1: got '$2', want '$3'" >&2; fail=1; fi; }

# The script, with a gh whose first FAILS answers per address (of those that hold ONLY) are an HTTP error,
# its body on stdout as the real gh prints it.
awk '/^        run: \|/ { on = 1; next } on { sub(/^          /, ""); print }' .github/workflows/qemu-patch-exit-check.yml > "$work/check.sh"
mkdir "$work/bin"
cat > "$work/bin/gh" <<'GH'
#!/bin/sh
case "$*" in *body=*) echo "$*" >> "$WORK/posted"; exit 0 ;; esac
case "$2" in *"$ONLY"*) ;; *) FAILS=0 ;; esac
n="$WORK/n-$(echo "$2" | tr -c 'a-z0-9\n' _)"; echo x >> "$n"
[ "$(wc -l < "$n")" -gt "$FAILS" ] || { echo '{"message":"Bad gateway"}'; exit 1; }
case "$2" in
  */pulls/*) echo "open merged=false" ;;
  */tags*) echo "$TAG" ;;
  */contents/*) if [ -n "$SOURCE" ]; then echo "$SOURCE"; else echo 'type TYPE_ESP32_CACHE_IOMMU' | base64; fi ;;
  */comments) echo "$COMMENT" ;;
esac
GH
chmod +x "$work/bin/gh"
check() {   # check FAILS [ONLY]: "<exit status> <comments posted>"; SOURCE, COMMENT and TAG set the answer of those reads
	rm -f "$work"/n-* "$work/posted"
	env RETRY_DELAY=0 WORK="$work" FAILS="$1" ONLY="${2:-}" SOURCE="${SOURCE:-}" COMMENT="${COMMENT:-an earlier comment}" \
		TAG="${TAG:-esp-develop-9.9.9-20991231}" \
		PATH="$work/bin:$PATH" GITHUB_REPOSITORY=o/r TRACKING_ISSUE=1 UPSTREAM_PR=183 \
		bash -e "$work/check.sh" > "$work/out" 2>&1 < /dev/null
	echo "$? $(cat "$work/posted" 2>/dev/null | wc -l)"
}
same "a tag with the change is reported" "$(check 0)" "0 1"
same "reads that fail twice: the same report" "$(check 2)" "0 1"
same "the pull request cannot be read: the check fails and reports nothing" "$(check 3 /pulls/)" "1 0"
same "a tag's source cannot be read: the check fails" "$(check 3 /contents/)" "1 0"
same "a tag's source is no base64: the check fails" "$(SOURCE=%%% check 0)" "1 0"
same "a tag without the change: nothing to report" "$(SOURCE=YWJj check 0)" "0 0"
pin="$(sed -n 's/^QEMU_TAG="\(.*\)"$/\1/p' scripts/build-qemu.sh)"
same "the tag that build-qemu.sh builds is not reported" "$(TAG="$pin" check 0)" "0 0"
mkdir -p "$work/bare/scripts"; cp -R .github "$work/bare/"; : > "$work/bare/scripts/build-qemu.sh"
same "no tag to compare with in build-qemu.sh: the check fails" "$(cd "$work/bare" && check 0)" "1 0"
report="exit-check:  Release tag esp-develop-9.9.9-20991231 contains the change: drop patches/qemu/ and pin esp-develop-9.9.9-20991231 (steps in patches/qemu/README.md)."
same "the same report stands there already: no second one" "$(COMMENT="$report" check 0)" "0 0"
exit "$fail"

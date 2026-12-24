#!/usr/bin/env bash
#
# Root-free fixture tests for stages/28-devcfg/apply-devcfg.py.
#
# Usage: ./tests/devcfg-fixtures.sh
#
set -euo pipefail
# Negative cases intentionally run commands that fail; assert_rc records them.
set +e

cd "$(dirname "$0")/.."
REPO_ROOT="$PWD"
HELPER="$REPO_ROOT/stages/28-devcfg/apply-devcfg.py"
ASSET="$REPO_ROOT/stages/28-devcfg/files/devcfg_SPI.mbn"
EXPECTED_SHA="$(sha256sum "$ASSET" | awk '{print $1}')"
PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*" >&2; }
assert_eq() {
    local name="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then pass "$name"; else fail "$name (want [$want], got [$got])"; fi
}
assert_rc() {
    local name="$1" want="$2" got="$3"
    if [ "$want" = "$got" ]; then pass "$name"; else fail "$name (want rc $want, got $got)"; fi
}
assert_contains() {
    local name="$1" haystack="$2" needle="$3"
    if grep -Fq -- "$needle" <<<"$haystack"; then pass "$name"; else fail "$name (missing [$needle])"; fi
}
assert_absent() {
    local name="$1" haystack="$2" needle="$3"
    if grep -Fq -- "$needle" <<<"$haystack"; then fail "$name (unexpected [$needle])"; else pass "$name"; fi
}

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

make_xml() {
    local file="$1" a="$2" b="$3"
    cat >"$file" <<EOF
<?xml version="1.0" ?>
<data>
  <program start_sector="459288" filename="zeros_33sectors.bin" label="misc_boot"/>
  <program start_sector="464408" filename="$a" label="devcfg_a"/>
  <program start_sector="464664" filename="$b" label="devcfg_b"/>
  <program start_sector="465432" filename="qupv3fw.elf" label="qupfw_a"/>
</data>
EOF
}
make_flash() {
    local dir="$1" a="${2:-devcfg.mbn}" b="${3:-devcfg.mbn}"
    rm -rf "$dir"
    mkdir -p "$dir"
    printf 'STOCK-DEVCFG-DO-NOT-TOUCH\n' >"$dir/devcfg.mbn"
    make_xml "$dir/rawprogram0.xml" "$a" "$b"
    make_xml "$dir/rawprogram0.nouser.xml" "$a" "$b"
}
run_apply() {
    local dir="$1" asset="${2:-$ASSET}" sha="${3:-$EXPECTED_SHA}"
    python3 "$HELPER" apply --flash-dir "$dir" --asset "$asset" --expected-sha256 "$sha" 2>&1
}
run_verify() {
    local dir="$1" sha="${2:-$EXPECTED_SHA}"
    python3 "$HELPER" verify --flash-dir "$dir" --expected-sha256 "$sha" 2>&1
}

echo "== apply + verify fixture"
F="$T/flash-ok"
make_flash "$F"
stock_sha="$(sha256sum "$F/devcfg.mbn" | awk '{print $1}')"
out="$(run_apply "$F")"
assert_rc "apply succeeds" 0 $?
assert_eq "asset installed as devcfg_SPI.mbn" "$EXPECTED_SHA" "$(sha256sum "$F/devcfg_SPI.mbn" | awk '{print $1}')"
assert_eq "devcfg_SPI.mbn mode 0644" "644" "$(stat -c '%a' "$F/devcfg_SPI.mbn")"
assert_eq "stock devcfg.mbn untouched" "$stock_sha" "$(sha256sum "$F/devcfg.mbn" | awk '{print $1}')"
assert_eq "rawprogram0 maps two entries to SPI" "2" "$(grep -c 'filename="devcfg_SPI.mbn"' "$F/rawprogram0.xml")"
assert_eq "nouser xml maps two entries to SPI" "2" "$(grep -c 'filename="devcfg_SPI.mbn"' "$F/rawprogram0.nouser.xml")"
assert_eq "no stock mapping remains in rawprogram0" "0" "$(grep -c 'filename="devcfg.mbn"' "$F/rawprogram0.xml")"
assert_eq "other flash entries unchanged" "2" "$(grep -cE 'filename="(zeros_33sectors.bin|qupv3fw.elf)"' "$F/rawprogram0.xml")"
assert_eq "devcfg_a sector offset preserved" "1" "$(grep -c 'start_sector="464408".*label="devcfg_a"' "$F/rawprogram0.xml")"
assert_eq "devcfg_b sector offset preserved" "1" "$(grep -c 'start_sector="464664".*label="devcfg_b"' "$F/rawprogram0.xml")"
out="$(run_verify "$F")"
assert_rc "verify succeeds" 0 $?
assert_contains "verify reports pinned sha" "$out" "sha256 matches pinned"
assert_contains "verify reports devcfg_a mapping" "$out" "maps devcfg_a -> devcfg_SPI.mbn"
assert_contains "verify reports devcfg_b mapping" "$out" "maps devcfg_b -> devcfg_SPI.mbn"
assert_contains "verify reports stock preserved" "$out" "stock flash/devcfg.mbn preserved"
out="$(run_apply "$F")"
assert_rc "second apply succeeds (idempotent)" 0 $?
assert_eq "second apply keeps two SPI mappings" "2" "$(grep -c 'filename="devcfg_SPI.mbn"' "$F/rawprogram0.xml")"
out="$(run_verify "$F")"
assert_rc "verify after second apply succeeds" 0 $?

echo "== single rawprogram file (current upstream layout)"
F="$T/flash-single"
make_flash "$F"
rm -f "$F/rawprogram0.nouser.xml"
out="$(run_apply "$F")"
assert_rc "apply succeeds without nouser xml" 0 $?
out="$(run_verify "$F")"
assert_rc "verify succeeds without nouser xml" 0 $?

echo "== negative fixtures"
# Unpatched stock flash must fail verify.
F="$T/flash-stock"
make_flash "$F"
out="$(run_verify "$F")"
assert_rc "verify rejects stock devcfg mapping" 1 $?
assert_contains "verify reports wrong mapping" "$out" "maps devcfg_a -> devcfg.mbn"
assert_contains "verify reports missing SPI payload" "$out" "missing flash/devcfg_SPI.mbn"

# Wrong pinned sha must fail apply before changing anything.
F="$T/flash-badsha"
make_flash "$F"
out="$(run_apply "$F" "$ASSET" "0000000000000000000000000000000000000000000000000000000000000000")"
assert_rc "apply rejects wrong pinned sha" 1 $?
assert_contains "apply reports sha mismatch" "$out" "!= pinned"
assert_eq "wrong sha leaves rawprogram untouched" "0" "$(grep -c 'devcfg_SPI.mbn' "$F/rawprogram0.xml")"

# Missing asset.
F="$T/flash-noasset"
make_flash "$F"
out="$(run_apply "$F" "$T/nope.mbn")"
assert_rc "apply rejects missing asset" 1 $?
assert_contains "apply reports missing asset" "$out" "asset not found"

# Missing devcfg_b.
F="$T/flash-missing-b"
make_flash "$F"
python3 - "$F/rawprogram0.xml" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = "\n".join(line for line in s.splitlines() if 'label="devcfg_b"' not in line) + "\n"
open(p, "w").write(s)
PY
out="$(run_apply "$F")"
assert_rc "apply rejects missing devcfg_b" 1 $?
assert_contains "apply reports missing devcfg_b" "$out" "devcfg_b must appear once"

# Duplicate devcfg_a.
F="$T/flash-dup-a"
make_flash "$F"
sed -i 's|label="devcfg_b"|label="devcfg_a"|' "$F/rawprogram0.xml"
out="$(run_apply "$F")"
assert_rc "apply rejects duplicate devcfg_a" 1 $?
assert_contains "apply reports duplicate devcfg_a" "$out" "devcfg_a must appear once"

# Stock devcfg overwritten by SPI payload must fail verify.
F="$T/flash-stock-overwritten"
make_flash "$F"
run_apply "$F" >/dev/null 2>&1 || true
cp "$ASSET" "$F/devcfg.mbn"
out="$(run_verify "$F")"
assert_rc "verify rejects overwritten stock devcfg" 1 $?
assert_contains "verify reports stock replacement" "$out" "was replaced by the SPI payload"

# Unpatched single file (a patched) must fail verify.
F="$T/flash-halfpatched"
make_flash "$F" "devcfg_SPI.mbn" "devcfg.mbn"
cp "$ASSET" "$F/devcfg_SPI.mbn"
out="$(run_verify "$F")"
assert_rc "verify rejects half-patched mapping" 1 $?
assert_contains "verify reports devcfg_b still stock" "$out" "maps devcfg_b -> devcfg.mbn"

# No rawprogram XML at all.
F="$T/flash-empty"
mkdir -p "$F"
cp "$ASSET" "$F/devcfg_SPI.mbn"
printf 'STOCK\n' >"$F/devcfg.mbn"
out="$(run_verify "$F")"
assert_rc "verify rejects missing rawprogram xml" 1 $?
assert_contains "verify reports missing rawprogram" "$out" "no rawprogram*.xml"

echo
printf 'devcfg fixtures: passed=%d failed=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "PASS: devcfg fixture tests"

#!/bin/sh
# End-to-end: the loader, the runner and the receiver on one host, through
# every path the loader can take. Runs in Alpine (busybox sh and wget,
# openssl, python3); see tests/run.sh.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
cd "$W" || exit 1
fail() { echo "FAIL: $*"; echo "--- loader log"; cat loader.log; echo "--- receiver"; cat receiver.log; exit 1; }
ok() { echo "ok: $*"; }

# The ISP's keys and the gateway's settings.
mkdir keys
openssl ecparam -name prime256v1 -genkey -noout -out isp.key 2>/dev/null
openssl ec -in isp.key -pubout -out keys/isp.pem 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out other.key 2>/dev/null
echo "SN0001 s3cret" > creds
mkdir -p www store

python3 -m http.server 18080 --bind 127.0.0.1 --directory www >/dev/null 2>&1 &
python3 "$ROOT/receiver/receiver.py" --listen 127.0.0.1:18081 --credentials creds --store store > receiver.log 2>&1 &
sleep 1

release() { # SEQUENCE KEY [FILES] [RECIPE]
    EXPIRES_DAYS=${EXPIRES_DAYS:-14} APP=example SEQUENCE=$1 P256_KEY=$2 FILES=${3-} RECIPE=${4-} \
        REPORT=http://127.0.0.1:18081/v1/reports BASE=http://127.0.0.1:18080 \
        sh "$ROOT/isp/release.sh" www >/dev/null || fail "release.sh"
}
reports() { find store -name '*.report' | wc -l; }
more_reports() { [ "$(reports)" -gt "$n" ]; }
wait_for() { # SECONDS TEST...
    t=$1; shift
    while [ "$t" -gt 0 ]; do "$@" && return 0; sleep 1; t=$((t - 1)); done
    return 1
}
logged() { grep -q "$1" loader.log; }

cp "$ROOT/runner/runner.sh" app.sh
sed 's/^read loadavg 60 /read loadavg 2 /' "$ROOT/recipes/example.recipe" > fast.recipe
release 100 isp.key "script:any:app.sh" fast.recipe
cat > loader.conf <<CONF
manifest http://127.0.0.1:18080/manifest
credential s3cret
keys $W/keys
device SN0001
model Example Networks|EX-1000
firmware 1.2.3
state $W/state
check 5
CONF
sh "$ROOT/loader/loader.sh" loader.conf > loader.log 2>&1 &
LOADER=$!

wait_for 20 logged "running manifest 100" || fail "first release not started"
ok "a signed release is fetched, checked and started"
n=0; wait_for 20 more_reports || fail "no report received"
grep -q '"sections"' receiver.log || fail "receiver did not parse the report"
grep -q 'carrier.lo' receiver.log || fail "each VAR match did not expand"
ok "the app's report reaches the receiver, parsed, with each interface expanded"

release 99 isp.key "script:any:app.sh" fast.recipe
wait_for 20 logged "manifest 99 is older than 100" || fail "lower sequence not refused"
ok "a lower sequence is refused"

release 150 other.key "script:any:app.sh" fast.recipe
wait_for 20 logged "signature does not check" || fail "foreign key not refused"
ok "a manifest signed by another key is refused"

release 160 isp.key "script:any:app.sh" fast.recipe
sed -i 's/^\(file script any \)[0-9a-f]*/\1'"$(printf '0%.0s' $(seq 64))"'/' www/manifest
openssl dgst -sha256 -sign isp.key -out www/manifest.p256 www/manifest
wait_for 20 logged "app file does not match the manifest" || fail "wrong hash not refused"
ok "a file whose hash differs from the manifest is refused"

EXPIRES_DAYS=-1 release 165 isp.key "script:any:app.sh" fast.recipe
wait_for 20 logged "manifest expired" || fail "expired manifest not refused"
ok "an expired manifest is refused"

printf '#!/bin/sh\nexit 3\n' > broken.sh
release 170 isp.key "script:any:broken.sh" fast.recipe
wait_for 90 logged "manifest 170 exited at once: back to the one before" || fail "no fallback"
n=$(reports); wait_for 20 more_reports || fail "previous release did not report again"
ok "a release that exits at once is replaced by the one before, which reports again"

release 180 isp.key ""
wait_for 20 logged "manifest 180 names no file: stopping" || fail "kill switch ignored"
sleep 3; n=$(reports); sleep 6
[ "$(reports)" -eq "$n" ] || fail "reports continued after the kill switch"
ok "a manifest with no file stops the app"

kill "$LOADER"
# A server that accepts and never answers: the loader gives up at its
# timeout instead of waiting for ever.
python3 -c '
import socket, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 18082)); s.listen(8)
held = []
while True:
    c, _ = s.accept(); held.append(c)
' &
sleep 1
sed -e 's#^manifest .*#manifest http://127.0.0.1:18082/manifest#' -e 's#^state .*#state '"$W"'/stuck#' loader.conf > stuck.conf
echo "timeout 3" >> stuck.conf
: > loader.log
sh "$ROOT/loader/loader.sh" stuck.conf > loader.log 2>&1 &
STUCK=$!
wait_for 15 logged "manifest not fetched" || fail "a silent server held the loader"
kill "$STUCK"
ok "a server that never answers is given up at the timeout"

# The runner refuses a recipe with a shell metacharacter.
printf 'cpecontainers-recipe 1\nname bad\nrun x 60 5 uname -a;reboot\n' > bad.recipe
printf 'recipe %s\nstate %s\n' "$W/bad.recipe" "$W/badstate" > bad.conf
sh "$ROOT/runner/runner.sh" bad.conf 2>runner.err && fail "bad recipe accepted"
grep -q "refusing recipe line" runner.err || fail "bad recipe not reported"
ok "a recipe line with a shell metacharacter is refused"
echo "PASS"

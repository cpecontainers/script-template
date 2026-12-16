#!/bin/sh
# shellcheck disable=SC2086 # lines are split into words on purpose, with globbing off (set -f)
# The loader a gateway vendor builds into firmware, once per model.
#
# It fetches the ISP's release manifest, checks the ISP's signature on it,
# fetches the file the manifest names for this gateway and the recipe,
# checks their hashes, and runs the app from memory. It checks again about
# once a day, at a time of its own, and follows the manifest: a newer
# release is started in place of the old one, a manifest with no file
# stops the app, and an app that dies at once is replaced by the one it
# replaced. Nothing is written outside the state directory, which is in
# tmpfs.
#
#   loader.sh [CONFIG]      default /etc/cpecontainers/loader.conf
#
# CONFIG holds "key value" lines, read, never executed:
#
#   manifest URL    the ISP's manifest. Empty or absent: do nothing
#   credential C    this gateway's own credential, sent with its reports
#   keys DIR        the ISP's public keys: *.pub for usign, *.pem for openssl
#   device ID       the gateway's serial number
#   model M|N       manufacturer and model, as the gateway names itself
#   firmware V      the firmware build
#   state DIR       where files are kept (default /tmp/cpecontainers)
#   check SECONDS   how often to look for a new manifest (default 86400)
#   timeout SECONDS the longest a download may take (default 120)
#
# POSIX sh with busybox: nothing here needs bash.

CONF=${1:-/etc/cpecontainers/loader.conf}
case $CONF in /*) ;; *) CONF=$PWD/$CONF ;; esac
log() { echo "cpecontainers: $*" >&2; logger -t cpecontainers "$*" 2>/dev/null; }

conf() { sed -n "s/^$1 //p" "$CONF" 2>/dev/null | head -n 1; }
MANIFEST=$(conf manifest)
KEYS=$(conf keys)
STATE=$(conf state)
STATE=${STATE:-/tmp/cpecontainers}
CHECK=$(conf check)
CHECK=${CHECK:-86400}
TIMEOUT=$(conf timeout)
TIMEOUT=${TIMEOUT:-120}
mkdir -p "$STATE" && cd "$STATE" || exit 1

# Runs a command and kills it after SECONDS. Not every HTTP client on
# firmware can time out every stage of a request, and neither the loader
# nor the app may wait forever.
bounded() { # SECONDS COMMAND...
    bt=$1; shift
    ( exec "$@" ) &
    bp=$!
    (
        trap 'kill "$bs" 2>/dev/null; exit 0' TERM
        sleep "$bt" & bs=$!
        wait "$bs" && kill "$bp" 2>/dev/null
    ) &
    bw=$!
    wait "$bp"; brc=$?
    kill "$bw" 2>/dev/null
    return "$brc"
}

fetch() { # URL FILE
    if command -v curl >/dev/null; then bounded "$TIMEOUT" curl -fsS -m "$TIMEOUT" -o "$2" "$1"
    else bounded "$TIMEOUT" wget -q -T "$TIMEOUT" -O "$2" "$1"; fi
}

sha256() {
    if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1
    else openssl dgst -sha256 "$1" | sed 's/.*= //'; fi
}

# A signature by any of the ISP's keys, with whichever tool the firmware has.
verified() { # FILE
    if command -v usign >/dev/null && [ -s "$1.sig" ]; then
        for k in "$KEYS"/*.pub; do
            [ -f "$k" ] && usign -V -q -p "$k" -m "$1" -x "$1.sig" && return 0
        done
    fi
    if command -v openssl >/dev/null && [ -s "$1.p256" ]; then
        for k in "$KEYS"/*.pem; do
            [ -f "$k" ] && openssl dgst -sha256 -verify "$k" -signature "$1.p256" "$1" >/dev/null 2>&1 && return 0
        done
    fi
    return 1
}

field() { sed -n "s/^$1 //p" "$2" | head -n 1; }

# MIPS kernels report mips or mips64 whatever the byte order, so the
# order comes from the ELF header of the shell: byte 6 is 1 for little
# endian and 2 for big endian.
little_endian() { [ "$(head -c 6 /bin/sh | tail -c 1)" = "$(printf '\001')" ]; }

platform() {
    case $(uname -m) in
        x86_64) echo linux/amd64 ;; aarch64) echo linux/arm64 ;;
        armv7*) echo linux/arm/v7 ;;
        mips | mips64) if little_endian; then echo "linux/$(uname -m)le"; else echo "linux/$(uname -m)"; fi ;;
        *) echo unknown ;;
    esac
}

# The file this gateway runs: a binary for its platform, or else the script.
choose() { # MANIFEST
    line=$(grep "^file binary $(platform) " "$1" | head -n 1)
    [ -n "$line" ] || line=$(grep '^file script any ' "$1" | head -n 1)
    echo "$line"
}

get_checked() { # SHA256 BYTES URL FILE
    fetch "$3" "$4.new" && [ "$(sha256 "$4.new")" = "$1" ] && [ "$(wc -c < "$4.new" | tr -d ' ')" = "$2" ] &&
        mv "$4.new" "$4" && return 0
    rm -f "$4.new"
    return 1
}

APP_PID=
stop_app() { [ -n "$APP_PID" ] && kill "$APP_PID" 2>/dev/null; APP_PID=; }

start_app() { # DIR
    cfg="$1/config"
    {
        echo "report $(field report "$1/manifest")"
        echo "credential $(conf credential)"
        echo "device $(conf device)"
        echo "model $(conf model)"
        echo "firmware $(conf firmware)"
        echo "recipe $1/recipe"
        echo "state $1/run"
    } > "$cfg"
    mkdir -p "$1/run"
    case $(cat "$1/form") in
        binary) "$1/app" "$cfg" & ;;
        *) sh "$1/app" "$cfg" & ;;
    esac
    APP_PID=$!
}

# Fetches, checks and starts the release in a new manifest. Returns 1 when
# nothing changed, so the running app is left alone.
apply() {
    rm -f m m.sig m.p256
    fetch "$MANIFEST" m || { log "manifest not fetched from $MANIFEST"; return 1; }
    fetch "$MANIFEST.sig" m.sig 2>/dev/null
    fetch "$MANIFEST.p256" m.p256 2>/dev/null
    verified m || { log "manifest signature does not check"; return 1; }
    [ "$(head -n 1 m)" = "cpecontainers-manifest 1" ] || { log "not a version 1 manifest"; return 1; }
    seq=$(field sequence m); expires=$(field expires m); now=$(date +%s)
    case "$seq$expires" in *[!0-9]*|'') log "manifest has no sequence or expiry"; return 1 ;; esac
    [ "$expires" -gt "$now" ] || { log "manifest expired"; return 1; }
    last=$(cat sequence 2>/dev/null || echo 0)
    [ "$seq" -ge "$last" ] || { log "manifest $seq is older than $last"; return 1; }
    [ "$seq" = "$(cat bad 2>/dev/null)" ] && return 1
    [ "$seq" = "$last" ] && [ -d current ] && return 1

    line=$(choose m)
    if [ -z "$line" ]; then
        log "manifest $seq names no file: stopping"
        stop_app; rm -rf current previous; echo "$seq" > sequence; return 0
    fi
    rm -rf next && mkdir next && cp m next/manifest
    set -f; set -- $line; set +f
    get_checked "$4" "$5" "$6" next/app || { log "app file does not match the manifest"; return 1; }
    echo "$2" > next/form
    rline=$(grep '^recipe ' m | head -n 1)
    if [ -n "$rline" ]; then
        set -f; set -- $rline; set +f
        get_checked "$2" "$3" "$4" next/recipe || { log "recipe does not match the manifest"; return 1; }
    fi
    chmod 700 next/app
    stop_app
    rm -rf previous; [ -d current ] && mv current previous
    mv next current && echo "$seq" > sequence
    start_app "$STATE/current"
    log "running manifest $seq"
}

# Waits until the next check, restarting the app if it exits. A new
# release that exits within a minute of starting is marked bad and the
# one before it is put back.
supervise() {
    until=$(( $(date +%s) + $1 )); started=$(date +%s)
    while [ "$(date +%s)" -lt "$until" ]; do
        left=$(( until - $(date +%s) ))
        sleep $(( left < 30 ? left : 30 ))
        [ -z "$APP_PID" ] || kill -0 "$APP_PID" 2>/dev/null && continue
        if [ $(( $(date +%s) - started )) -lt 60 ] && [ -d previous ]; then
            log "manifest $(cat sequence) exited at once: back to the one before"
            cat sequence > bad; rm -rf current; mv previous current
        fi
        start_app "$STATE/current"; started=$(date +%s)
    done
}

trap 'stop_app; exit 0' TERM INT

# A first check soon after boot, then one a day at a time of this
# gateway's own, so a fleet does not arrive at once. Until something is
# running, every five minutes.
# awk, because busybox builds often leave out cksum and od.
offset=$(awk -v s="$(conf device)" -v n="$CHECK" 'BEGIN {
    srand(); h = 0
    for (i = 1; i <= length(s); i++) h = (h * 31 + index("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", substr(s, i, 1))) % 2147483647
    print int(h + rand() * n) % n
}')
while :; do
    if [ -n "$MANIFEST" ]; then
        # A gateway whose clock is not set yet cannot judge an expiry.
        if [ "$(date +%s)" -lt 1700000000 ]; then sleep 60; continue; fi
        apply
    fi
    if [ -d current ]; then
        supervise $(( offset > 0 ? offset : CHECK ))
        offset=0
    else
        supervise 300
    fi
done

#!/bin/sh
# shellcheck disable=SC2086 # lines are split into words on purpose, with globbing off (set -f)
# The app: runs a recipe and sends what it collects home.
#
# The recipe is the complete list of what this runs and reads (see
# "Release, recipe and report formats" in the cpecontainers guides).
# Nothing in it passes through a shell: each command runs with its
# arguments as written, and a line holding a shell metacharacter is
# refused. Output is sent as it was, in a report of length-prefixed
# sections, and is parsed where it is received.
#
#   runner.sh CONFIG
#
# CONFIG is written by the loader, "key value" lines: report, credential,
# device, model, firmware, recipe, state.

APP=example
VERSION=0.0.0

CONF=$1
case $CONF in /*) ;; *) CONF=$PWD/$CONF ;; esac
conf() { sed -n "s/^$1 //p" "$CONF" 2>/dev/null | head -n 1; }
log() { echo "$APP: $*" >&2; logger -t "$APP" "$*" 2>/dev/null; }

REPORT=$(conf report)
CREDENTIAL=$(conf credential)
DEVICE=$(conf device)
RECIPE=$(conf recipe)
STATE=$(conf state)
STATE=${STATE:-/tmp/$APP}
mkdir -p "$STATE" && cd "$STATE" || exit 1

[ "$(head -n 1 "$RECIPE" 2>/dev/null)" = "cpecontainers-recipe 1" ] || { log "no version 1 recipe at $RECIPE"; exit 1; }
RNAME=$(sed -n 's/^name //p' "$RECIPE" | head -n 1)
RSUM=$( (sha256sum "$RECIPE" 2>/dev/null || openssl dgst -sha256 -r "$RECIPE") | cut -d' ' -f1)
LIMIT=$(sed -n 's/^limit //p' "$RECIPE" | head -n 1)
case $LIMIT in ''|*[!0-9]*) LIMIT=65536 ;; esac

# Expands the recipe into items, one a line: ID EVERY TIMEOUT KIND ARG...
# A line with ${VAR} becomes one item per value of VAR.
expand() {
    set -f
    while read -r word rest; do
        case $word in
            each)
                set -- $rest
                var=$1 how=$2; shift 2
                case $var in ''|[!A-Za-z_]*|*[!A-Za-z0-9_]*) log "bad variable name: $var"; exit 1 ;; esac
                if [ "$how" = list ]; then vals="$*"
                elif [ "$how" = match ]; then
                    set +f; vals=
                    for p in $1; do [ -e "$p" ] && vals="$vals $(echo "$p" | cut -d/ -f$(( $2 + 1 )))"; done
                    set -f
                fi
                eval "each_$var=\"\$vals\""
                ;;
            run|read)
                set -- $rest
                if [ "$word" = run ]; then id=$1 every=$2 to=$3; shift 3
                else id=$1 every=$2 to=-; shift 2; fi
                line="$id $every $to $word $*"
                # shellcheck disable=SC2016 # a literal ${VAR} is what is looked for
                var=$(echo "$line" | sed -n 's/.*\${\([A-Za-z_][A-Za-z0-9_]*\)}.*/\1/p')
                if [ -z "$var" ]; then echo "$line"
                else
                    eval "vals=\$each_$var"
                    for v in $vals; do echo "$line" | sed "s/\${$var}/$v/g"; done
                fi
                ;;
        esac
    done < "$RECIPE"
    set +f
}

expand > items
while read -r line; do
    case $line in
        *[\;\|\&\`\$\(\)\<\>]*) log "refusing recipe line: $line"; exit 1 ;;
    esac
    set -f; set -- $line; set +f
    case "$2$3" in *[!0-9-]*) log "bad interval or timeout: $line"; exit 1 ;; esac
done < items
COUNT=$(wc -l < items | tr -d ' ')
[ "$COUNT" -gt 0 ] || { log "recipe has nothing to run"; exit 1; }

TOOLS=
for t in curl wget uclient-fetch gzip usign openssl $(awk '$4 == "run" { print $5 }' items | sort -u); do
    command -v "$t" >/dev/null && TOOLS="$TOOLS $t"
done

# Runs item N and appends its section to body.
run_item() {
    line=$(sed -n "${1}p" items)
    set -f; set -- $line; set +f
    id=$1 to=$3 kind=$4; shift 4
    start=$(date +%s)
    rm -f out timed_out
    if [ "$kind" = read ]; then
        if [ -r "$1" ]; then head -c "$LIMIT" "$1" > out; rc=$?; else : > out; rc=127; fi
    elif ! command -v "$1" >/dev/null; then
        : > out; rc=127
    else
        # exec, so the PID is the command's own and a kill reaches it.
        ( exec "$@" ) > out 2>/dev/null &
        pid=$!
        # The watcher takes its sleep with it when cancelled, so no
        # process outlives the command it watched.
        (
            trap 'kill "$s" 2>/dev/null; exit 0' TERM
            sleep "$to" & s=$!
            wait "$s" && kill -0 "$pid" 2>/dev/null && touch timed_out && kill "$pid" 2>/dev/null
        ) &
        killer=$!
        wait "$pid"; rc=$?
        kill "$killer" 2>/dev/null
        [ -f timed_out ] && rc=124
        head -c "$LIMIT" out > out.cut && mv out.cut out
    fi
    end=$(date +%s)
    {
        printf 'section %s %s %s %s %s\n' "$id" "$start" $(( (end - start) * 1000 )) "$rc" "$(wc -c < out | tr -d ' ')"
        cat out
        printf '\n'
    } >> body
}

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

# Base64 of printable ASCII, in awk: firmware often has no base64 tool.
b64() {
    awk -v s="$1" 'BEGIN {
        t = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        for (i = 32; i < 127; i++) ord[sprintf("%c", i)] = i
        n = length(s)
        for (i = 1; i <= n; i += 3) {
            v = ord[substr(s, i, 1)] * 65536 + ord[substr(s, i + 1, 1)] * 256 + ord[substr(s, i + 2, 1)]
            out = out substr(t, int(v / 262144) % 64 + 1, 1) substr(t, int(v / 4096) % 64 + 1, 1)
            out = out (i + 1 <= n ? substr(t, int(v / 64) % 64 + 1, 1) : "=")
            out = out (i + 2 <= n ? substr(t, v % 64 + 1, 1) : "=")
        }
        print out
    }'
}
# Sent with every request: uclient-fetch does not answer a challenge to a
# POST, and busybox wget takes credentials only in the URL.
AUTH="Authorization: Basic $(b64 "$DEVICE:$CREDENTIAL")"

post() { # FILE
    if command -v curl >/dev/null; then
        bounded 60 curl -fsS -m 30 -o /dev/null -H "$AUTH" --data-binary "@$1" "$REPORT"
    elif command -v uclient-fetch >/dev/null; then
        bounded 60 uclient-fetch -q -T 30 -O /dev/null --header="$AUTH" --post-file="$1" "$REPORT"
    else
        bounded 60 wget -q -T 30 -O /dev/null --header="$AUTH" --post-file="$1" "$REPORT"
    fi
}

# Sends what was collected since the last report. At most one report that
# could not be sent is kept: memory on a gateway is not a queue.
send() { # FROM TO
    {
        echo "cpecontainers-report 1"
        echo "app $APP $VERSION script"
        echo "recipe $RNAME $RSUM"
        echo "device $DEVICE"
        echo "model $(conf model)"
        echo "firmware $(conf firmware)"
        echo "tools$TOOLS"
        echo "time $1 $2"
        cat body
    } > report.new
    rm -f body
    # busybox wget sends a file only up to its first NUL byte, so a report
    # is compressed only for a client that sends it whole.
    if command -v gzip >/dev/null && { command -v curl || command -v uclient-fetch; } >/dev/null; then
        gzip -c report.new > report.gz && mv report.gz report.new
    fi
    if [ -f pending ] && post pending; then rm -f pending; fi
    post report.new && { rm -f report.new; return; }
    log "report not sent; keeping one"
    mv report.new pending
}

trap 'exit 0' TERM INT

i=1
while [ "$i" -le "$COUNT" ]; do eval "due_$i=0"; i=$((i + 1)); done
from=$(date +%s)
while :; do
    now=$(date +%s); ran=0; next=$((now + 3600))
    i=1
    while [ "$i" -le "$COUNT" ]; do
        eval "due=\$due_$i"
        if [ "$due" -le "$now" ]; then
            run_item "$i"; ran=1
            every=$(sed -n "${i}p" items | cut -d' ' -f2)
            due=$((now + every)); eval "due_$i=$due"
        fi
        [ "$due" -lt "$next" ] && next=$due
        i=$((i + 1))
    done
    if [ "$ran" = 1 ]; then
        to=$(date +%s); send "$from" "$to"; from=$to
    fi
    wait=$((next - $(date +%s)))
    [ "$wait" -gt 0 ] && sleep "$wait"
done

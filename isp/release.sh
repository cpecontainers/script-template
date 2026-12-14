#!/bin/sh
# Writes and signs an ISP's release manifest, on the ISP's signing machine.
#
# Run it where the signing keys are, never in CI: whoever can run it can
# run code as root on every gateway that trusts the key.
#
#   release.sh OUTDIR
#
# Settings, from the environment:
#
#   APP            the app's name
#   SEQUENCE       a whole number greater than any manifest before it
#                  (default: the time now in seconds)
#   EXPIRES_DAYS   how long the manifest is good for (default 14)
#   REPORT         where the app sends its reports
#   BASE           the URL OUTDIR will be served at
#   FILES          the files to name, each FORM:PLATFORM:PATH, such as
#                  "script:any:dist/app.sh binary:linux/arm64:dist/app-aarch64".
#                  Empty: a manifest that stops the app
#   RECIPE         the recipe, if the app takes one
#   USIGN_KEY      a usign secret key: writes manifest.sig
#   P256_KEY       a PEM ECDSA P-256 private key: writes manifest.p256
#
# The files are copied into OUTDIR beside the manifest, named by their
# hash, so a gateway never fetches a file under a name another release
# could reuse.

set -eu
OUT=${1:?usage: release.sh OUTDIR}
: "${APP:?}" "${REPORT:?}" "${BASE:?}"
SEQUENCE=${SEQUENCE:-$(date +%s)}
EXPIRES=$(( $(date +%s) + ${EXPIRES_DAYS:-14} * 86400 ))
mkdir -p "$OUT"

sum() { sha256sum "$1" | cut -d' ' -f1; }
size() { wc -c < "$1" | tr -d ' '; }

put() { # PATH: copies it in by hash, prints "SHA256 BYTES URL"
    h=$(sum "$1")
    cp "$1" "$OUT/$h"
    echo "$h $(size "$1") $BASE/$h"
}

{
    echo "cpecontainers-manifest 1"
    echo "app $APP"
    echo "sequence $SEQUENCE"
    echo "expires $EXPIRES"
    echo "report $REPORT"
    for f in ${FILES:-}; do
        form=${f%%:*}; rest=${f#*:}; platform=${rest%%:*}; path=${rest#*:}
        echo "file $form $platform $(put "$path")"
    done
    if [ -n "${RECIPE:-}" ]; then echo "recipe $(put "$RECIPE")"; fi
} > "$OUT/manifest"

signed=0
if [ -n "${USIGN_KEY:-}" ]; then
    usign -S -m "$OUT/manifest" -s "$USIGN_KEY" -x "$OUT/manifest.sig"; signed=1
fi
if [ -n "${P256_KEY:-}" ]; then
    openssl dgst -sha256 -sign "$P256_KEY" -out "$OUT/manifest.p256" "$OUT/manifest"; signed=1
fi
[ "$signed" = 1 ] || { echo "release.sh: no key given, nothing signed" >&2; exit 1; }
cat "$OUT/manifest"

#!/bin/sh
# Runs the end-to-end tests in Alpine: busybox sh and wget, as on a gateway.
cd "$(dirname "$0")/.." || exit 1
docker run --rm -v "$PWD:/src:ro" alpine:3.20 sh -c \
    'apk add -q openssl python3 >/dev/null && sh /src/tests/platform.sh && sh /src/tests/scenarios.sh'

#!/bin/sh
# The platform the loader names for each uname -m, on either byte order.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
fns=$(sed -n '/^little_endian()/p; /^platform() {/,/^}/p' "$ROOT/loader/loader.sh")
uname() { echo "$MACHINE"; }
fail=0
check() { # BYTE MACHINE WANT
    printf '\177ELF\002%b' "$1" > "$W/elf"
    eval "$(echo "$fns" | sed "s#/bin/sh#$W/elf#")"
    MACHINE=$2
    got=$(platform)
    if [ "$got" = "$3" ]; then echo "ok: $2, byte order $1, is $3"; else echo "FAIL: $2, byte order $1, is $got, not $3"; fail=1; fi
}
check '\001' x86_64 linux/amd64
check '\001' aarch64 linux/arm64
check '\001' armv7l linux/arm/v7
check '\002' mips linux/mips
check '\001' mips linux/mipsle
check '\002' mips64 linux/mips64
check '\001' mips64 linux/mips64le
check '\001' riscv64 unknown
rm -rf "$W"
exit $fail

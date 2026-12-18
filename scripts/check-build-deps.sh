#!/bin/bash

set -euo pipefail

SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ] || SCRIPT_DIR=.
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DEPS="${REPO_DIR}/build-deps"
readonly EXIT_OK=0 EXIT_GENERIC_ERROR=1
readonly MIN_RAM_KIB=$((32 * 1024 * 1024))
readonly MIN_DISK_KIB=$((150 * 1024 * 1024))
fail=0

if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != "--dry-run" ]; }; then
    echo "USAGE=check-build-deps.sh [--dry-run]" >&2
    exit "$EXIT_GENERIC_ERROR"
fi

# Both the default and --dry-run modes are read-only and perform identical checks.
die() {
    echo "check-build-deps: $*" >&2
    fail=1
}

required_tools=(
    git gcc g++ go valac meson ninja cargo rustc mkfs.erofs veritysetup
    cryptsetup bootctl sassc mtools mkfs.fat bwrap xdg-dbus-proxy
    qemu-system-x86_64 swtpm
)
for tool in "${required_tools[@]}"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "MISSING_TOOL=$tool" >&2
        fail=1
    fi
done

if command -v go >/dev/null 2>&1; then
    go_version=""
    if ! go_version=$(go env GOVERSION 2>/dev/null); then
        go_version=$(go version 2>&1) || go_version=""
    fi
    go_version_re='go([0-9]+)\.([0-9]+)'
    if [[ "$go_version" =~ $go_version_re ]]; then
        go_major=${BASH_REMATCH[1]}
        go_minor=${BASH_REMATCH[2]}
        if [ "$go_major" -lt 1 ] || { [ "$go_major" -eq 1 ] && [ "$go_minor" -lt 22 ]; }; then
            echo "CAPABILITY_ERROR=go_minimum_version required=1.22 detected=${go_version//$'\n'/ }" >&2
            fail=1
        fi
    else
        echo "CAPABILITY_ERROR=go_version_unavailable required=1.22" >&2
        fail=1
    fi
fi

if command -v mkfs.erofs >/dev/null 2>&1; then
    erofs_help=$(mkfs.erofs --help 2>&1) || erofs_help=""
    if [[ "$erofs_help" != *lz4hc* ]]; then
        if ! mkfs.erofs -z lz4hc --help >/dev/null 2>&1; then
            echo "CAPABILITY_ERROR=mkfs.erofs_lz4hc required=lz4hc" >&2
            fail=1
        fi
    fi
fi

if command -v veritysetup >/dev/null 2>&1; then
    if ! veritysetup --version >/dev/null 2>&1 && ! veritysetup --help >/dev/null 2>&1; then
        echo "CAPABILITY_ERROR=veritysetup_operational" >&2
        fail=1
    fi
fi

ram_kib=""
while read -r mem_key mem_value _; do
    if [ "$mem_key" = "MemTotal:" ]; then
        ram_kib=$mem_value
        break
    fi
done < /proc/meminfo
if [[ ! "$ram_kib" =~ ^[0-9]+$ ]]; then
    echo "CAPABILITY_ERROR=ram_detection" >&2
    fail=1
elif [ "$ram_kib" -lt "$MIN_RAM_KIB" ]; then
    echo "RESOURCE_ERROR=RAM required_kib=$MIN_RAM_KIB total_kib=$ram_kib" >&2
    fail=1
fi

disk_kib=""
df_output=""
if df_output=$(LC_ALL=C df -Pk "$REPO_DIR" 2>/dev/null); then
    df_last_line=""
    while IFS= read -r df_line; do
        [ -z "$df_line" ] || df_last_line=$df_line
    done <<< "$df_output"
    read -r _ _ _ disk_kib _ <<< "$df_last_line"
fi
if [[ ! "$disk_kib" =~ ^[0-9]+$ ]]; then
    echo "CAPABILITY_ERROR=disk_detection workspace=$REPO_DIR" >&2
    fail=1
elif [ "$disk_kib" -lt "$MIN_DISK_KIB" ]; then
    echo "RESOURCE_ERROR=DISK required_kib=$MIN_DISK_KIB available_kib=$disk_kib workspace=$REPO_DIR" >&2
    fail=1
fi

declared() {
    local v
    v=$(sed -n "s/^$1=//p" "$DEPS")
    [[ "$v" =~ ^[0-9a-f]{40}$ ]] || { echo "check-build-deps: $1 must be a full commit in build-deps" >&2; exit 1; }
    echo "$v"
}

pin() {
    sed -n "s/^$2_VERSION = //p" "${REPO_DIR}/package/$1/$1.mk"
}

[ -f "$DEPS" ] || { echo "check-build-deps: build-deps is missing" >&2; exit 1; }
ATOMLOOPS_REF=$(declared ATOMLOOPS)
RECOVERY_REF=$(declared SINTY_RECOVERY)
INITRAMFS_REF=$(declared SINTY_INITRAMFS)

[ "$(pin atomloops ATOMLOOPS)" = "$ATOMLOOPS_REF" ] || die "package/atomloops is not at the declared AtomLoops $ATOMLOOPS_REF"
[ "$(pin atom-recovery ATOM_RECOVERY)" = "$RECOVERY_REF" ] || die "package/atom-recovery is not at the declared sinty-recovery $RECOVERY_REF"
[ "$(pin sinty-recovery-ui SINTY_RECOVERY_UI)" = "$RECOVERY_REF" ] || die "package/sinty-recovery-ui is not at the declared sinty-recovery $RECOVERY_REF"

checkout() {
    local dir=$1 want=$2 name=$3 have
    [ -n "$dir" ] || return 0
    have=$(git -C "$dir" rev-parse HEAD)
    [ "$have" = "$want" ] || die "$name checkout is at $have, build-deps declares $want"
    if [ -f "$dir/go.mod" ] && [ "$name" != AtomLoops ]; then
        grep -q "github.com/mirkobrombin/atomloops v.*-${ATOMLOOPS_REF:0:12}$" "$dir/go.mod" \
            || die "$name requires a different AtomLoops than the declared ${ATOMLOOPS_REF:0:12}"
    fi
}

checkout "${ATOMLOOPS:-}" "$ATOMLOOPS_REF" AtomLoops
checkout "${SINTY_RECOVERY:-}" "$RECOVERY_REF" sinty-recovery
checkout "${SINTY_INITRAMFS:-}" "$INITRAMFS_REF" sinty-initramfs

[ "$fail" = 0 ] || exit "$EXIT_GENERIC_ERROR"
echo "check-build-deps: AtomLoops ${ATOMLOOPS_REF:0:7}, sinty-recovery ${RECOVERY_REF:0:7}, sinty-initramfs ${INITRAMFS_REF:0:7}"
exit "$EXIT_OK"

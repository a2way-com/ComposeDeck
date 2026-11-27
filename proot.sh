#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$SCRIPT_DIR
CONTAINERFILE="$SCRIPT_DIR/Containerfile"

: "${COMPOSEDECK_PROOT_HOME:=$HOME/.local/share/composedeck-dev}"
PROOT_HOME=$COMPOSEDECK_PROOT_HOME
ROOTFS="$PROOT_HOME/rootfs"
STAMP="$PROOT_HOME/containerfile.sha256"
CACHE="$PROOT_HOME/cache"
PROOT_BIN="$PROOT_HOME/bin/proot"

PROOT_VERSION=5.5.0
PROOT_URL="https://github.com/proot-me/proot/releases/download/v$PROOT_VERSION/proot"
PROOT_SHA256=db185300a9daabbce86aca7632d8c7fdc4249f6f153171954013b70c5f491ec0

TMP_ROOTFS=""
OLD_ROOTFS=""
ROOTFS_READY=0
ROOTFS_URL=""
ROOTFS_SHA256=""
RUN_ENV="DEBIAN_FRONTEND=noninteractive"
WORKDIR="/"
FORCE=0

info () {
    printf '%s\n' "$*" >&2
}

die () {
    info "error: $*"
    exit 1
}

need () {
    command -v "$1" >/dev/null 2>&1 || die "missing host tool: $1"
}

sha256_file () {
    sha256sum "$1" | awk '{print $1}'
}

cleanup () {
    if [ -n "$TMP_ROOTFS" ] && [ -d "$TMP_ROOTFS" ]; then
        rm -rf "$TMP_ROOTFS"
    fi
    if [ -n "$OLD_ROOTFS" ] && [ -d "$OLD_ROOTFS" ] && [ ! -d "$ROOTFS" ]; then
        mv "$OLD_ROOTFS" "$ROOTFS"
    fi
}

trap cleanup EXIT HUP INT TERM

usage () {
    cat <<'EOF'
Usage: ./proot.sh <command> [args]

Commands:
  setup [--force]   Build or update the PRoot environment from Containerfile.
  build             Run ./build.sh inside the environment.
  run [command...]  Run a command in the environment as the app user.
  shell             Open a fake-root shell, for apt-get and debugging.
  smoke             Build the app and launch it headlessly under Xvfb.
  clean             Remove the cached rootfs, proot binary and downloads.

Environment:
  COMPOSEDECK_PROOT_HOME  Cache and rootfs location.
                          Default: ~/.local/share/composedeck-dev
EOF
}

ensure_proot () {
    mkdir -p "$PROOT_HOME/bin"
    if [ -x "$PROOT_BIN" ] && [ "$(sha256_file "$PROOT_BIN")" = "$PROOT_SHA256" ]; then
        return
    fi

    need curl
    need sha256sum
    info "Downloading proot $PROOT_VERSION..."
    tmp="$PROOT_HOME/bin/.proot.$$"
    curl -fsSL "$PROOT_URL" -o "$tmp"
    [ "$(sha256_file "$tmp")" = "$PROOT_SHA256" ] || {
        rm -f "$tmp"
        die "proot checksum mismatch"
    }
    chmod 755 "$tmp"
    mv "$tmp" "$PROOT_BIN"
}

ensure_rootfs_tarball () {
    [ -n "$ROOTFS_URL" ] || die "Containerfile has no ROOTFS_URL argument"
    [ -n "$ROOTFS_SHA256" ] || die "Containerfile has no ROOTFS_SHA256 argument"

    need curl
    need sha256sum
    need tar
    need xz
    mkdir -p "$CACHE"

    tarball="$CACHE/rootfs.tar.xz"
    if [ -f "$tarball" ] && [ "$(sha256_file "$tarball")" = "$ROOTFS_SHA256" ]; then
        return
    fi

    info "Downloading Debian rootfs..."
    tmp="$CACHE/.rootfs.tar.xz.$$"
    curl -fsSL "$ROOTFS_URL" -o "$tmp"
    [ "$(sha256_file "$tmp")" = "$ROOTFS_SHA256" ] || {
        rm -f "$tmp"
        die "rootfs checksum mismatch"
    }
    mv "$tmp" "$tarball"
}

extract_rootfs () {
    ensure_rootfs_tarball
    TMP_ROOTFS="$PROOT_HOME/rootfs.new.$$"
    rm -rf "$TMP_ROOTFS"
    mkdir -p "$TMP_ROOTFS"

    info "Extracting Debian rootfs..."
    tar -xJf "$CACHE/rootfs.tar.xz" -C "$TMP_ROOTFS" \
        --exclude='./dev/*' --exclude='./proc/*' --exclude='./sys/*' \
        --no-same-owner

    rm -f "$TMP_ROOTFS/etc/resolv.conf"
    cp /etc/resolv.conf "$TMP_ROOTFS/etc/resolv.conf"
    ROOTFS_READY=1
}

parse_containerfile () {
    pending=""

    while IFS= read -r raw || [ -n "$raw" ]; do
        trimmed=${raw#"${raw%%[![:space:]]*}"}
        trimmed=${trimmed%"${trimmed##*[![:space:]]}"}

        case "$trimmed" in
            *\\)
                pending="$pending${trimmed%\\} "
                continue
                ;;
        esac

        line="$pending$trimmed"
        pending=""

        [ -n "$line" ] || continue
        case "$line" in
            \#*) continue ;;
        esac

        instr=${line%% *}
        rest=""
        case "$line" in
            *" "*) rest=${line#* } ;;
        esac
        instr=$(printf '%s' "$instr" | tr '[:lower:]' '[:upper:]')

        case "$instr" in
            ARG)
                name=${rest%%=*}
                value=${rest#*=}
                case "$value" in
                    \"*\") value=${value#\"}; value=${value%\"} ;;
                    \'*\') value=${value#\'}; value=${value%\'} ;;
                esac
                case "$name" in
                    ROOTFS_URL) ROOTFS_URL=$value ;;
                    ROOTFS_SHA256) ROOTFS_SHA256=$value ;;
                esac
                ;;
            FROM)
                [ "$ROOTFS_READY" -eq 0 ] || die "multi-stage Containerfile is not supported"
                [ -n "$rest" ] || die "FROM needs an image"
                extract_rootfs
                ;;
            ENV)
                RUN_ENV="$RUN_ENV $rest"
                ;;
            WORKDIR)
                WORKDIR=$rest
                ;;
            RUN)
                [ "$ROOTFS_READY" -eq 1 ] || die "RUN before FROM"
                case "$WORKDIR" in
                    /) : ;;
                    *) mkdir -p "$TMP_ROOTFS$WORKDIR" ;;
                esac
                info "RUN step..."
                "$PROOT_BIN" -0 -r "$TMP_ROOTFS" \
                    -b /proc -b /sys -b /dev \
                    -w "$WORKDIR" /usr/bin/env $RUN_ENV /bin/sh -c "$rest"
                ;;
            COPY)
                [ "$ROOTFS_READY" -eq 1 ] || die "COPY before FROM"
                set -- $rest
                [ "$#" -eq 2 ] || die "COPY needs a source and a destination"
                src=$1
                dest=$2
                case "$src" in
                    /*) : ;;
                    *) src="$SCRIPT_DIR/$src" ;;
                esac
                case "$dest" in
                    /*) : ;;
                    *) dest="$WORKDIR/$dest" ;;
                esac
                if [ -d "$src" ]; then
                    mkdir -p "$TMP_ROOTFS$dest"
                    cp -a "$src"/. "$TMP_ROOTFS$dest"/
                else
                    mkdir -p "$TMP_ROOTFS$(dirname "$dest")"
                    cp -a "$src" "$TMP_ROOTFS$dest"
                fi
                ;;
            CMD|ENTRYPOINT|LABEL|EXPOSE|USER|VOLUME|HEALTHCHECK|SHELL|STOPSIGNAL|ONBUILD)
                ;;
            *)
                die "unsupported Containerfile instruction: $instr"
                ;;
        esac
    done < "$CONTAINERFILE"

    [ -z "$pending" ] || die "unterminated line continuation in Containerfile"
}

containerfile_hash () {
    {
        printf '%s\n' "proot-builder-v1"
        sha256_file "$CONTAINERFILE"
    } | sha256sum | awk '{print $1}'
}

setup () {
    [ -f "$CONTAINERFILE" ] || die "missing $CONTAINERFILE"
    hash=$(containerfile_hash)

    if [ "$FORCE" -eq 0 ] \
        && [ -x "$PROOT_BIN" ] \
        && [ -d "$ROOTFS" ] \
        && [ -f "$STAMP" ] \
        && [ "$(cat "$STAMP")" = "$hash" ]; then
        return
    fi

    ensure_proot
    ROOTFS_READY=0
    RUN_ENV="DEBIAN_FRONTEND=noninteractive"
    WORKDIR="/"
    parse_containerfile
    [ "$ROOTFS_READY" -eq 1 ] || die "Containerfile has no FROM"

    OLD_ROOTFS="$PROOT_HOME/rootfs.old.$$"
    if [ -d "$ROOTFS" ]; then
        mv "$ROOTFS" "$OLD_ROOTFS"
    fi
    mv "$TMP_ROOTFS" "$ROOTFS"
    TMP_ROOTFS=""
    rm -rf "$OLD_ROOTFS"
    OLD_ROOTFS=""

    printf '%s\n' "$hash" > "$STAMP"
    info "PRoot environment ready: $PROOT_HOME"
}

run_user () {
    setup
    [ "$#" -gt 0 ] || set -- /bin/bash
    exec "$PROOT_BIN" -r "$ROOTFS" \
        -b /proc -b /sys -b /dev -b "$REPO_DIR:/work" -w /work \
        /bin/sh -c 'mkdir -p /tmp/runtime-builder /home/builder/.config /home/builder/.cache /home/builder/.local/share; chmod 700 /tmp/runtime-builder; exec "$@"' sh \
        /usr/bin/env HOME=/home/builder \
            XDG_RUNTIME_DIR=/tmp/runtime-builder \
            XDG_CONFIG_HOME=/home/builder/.config \
            XDG_CACHE_HOME=/home/builder/.cache \
            XDG_DATA_HOME=/home/builder/.local/share \
            "$@"
}

open_shell () {
    setup
    exec "$PROOT_BIN" -0 -r "$ROOTFS" \
        -b /proc -b /sys -b /dev -b "$REPO_DIR:/work" -w /work \
        /bin/bash
}

smoke () {
    setup
    [ -x "$REPO_DIR/build/install/bin/composedeck" ] || die "build the app first: ./proot.sh build"
    exec "$PROOT_BIN" -r "$ROOTFS" \
        -b /proc -b /sys -b /dev -b "$REPO_DIR:/work" -w /work \
        /bin/sh -c '
            mkdir -p /tmp/runtime-builder
            chmod 700 /tmp/runtime-builder
            export HOME=/home/builder XDG_RUNTIME_DIR=/tmp/runtime-builder GDK_BACKEND=x11 LIBGL_ALWAYS_SOFTWARE=1 GSETTINGS_BACKEND=memory GTK_A11Y=none
            timeout 20 dbus-run-session -- xvfb-run -a /bin/sh -c "
                /work/build/install/bin/composedeck > /tmp/composedeck-smoke.log 2>&1 &
                pid=\$!
                sleep 3
                if kill -0 \$pid 2>/dev/null; then
                    kill \$pid 2>/dev/null || true
                    wait \$pid 2>/dev/null || true
                    echo ComposeDeck stayed running
                    exit 0
                fi
                wait \$pid
                status=\$?
                cat /tmp/composedeck-smoke.log >&2
                echo ComposeDeck exited early: \$status >&2
                exit 1
            "
        '
}

clean () {
    [ -n "$PROOT_HOME" ] || die "refusing to clean an empty path"
    rm -rf "$ROOTFS" "$STAMP" "$CACHE" "$PROOT_BIN"
    info "Removed PRoot environment: $PROOT_HOME"
}

cmd=${1:-setup}
if [ "$#" -gt 0 ]; then
    shift
fi

case "$cmd" in
    setup)
        if [ "${1:-}" = "--force" ]; then
            FORCE=1
        fi
        setup
        ;;
    build)
        run_user /bin/sh /work/build.sh
        ;;
    run)
        run_user "$@"
        ;;
    shell)
        open_shell
        ;;
    smoke)
        smoke
        ;;
    clean)
        clean
        ;;
    help|-h|--help)
        usage
        ;;
    *)
        die "unknown command: $cmd"
        ;;
esac

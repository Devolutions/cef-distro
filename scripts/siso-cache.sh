#!/usr/bin/env bash
# Runs the job's Siso cache: bazel-remote, a cache-only REAPI server, bound to
# localhost so only this job reaches it (no TLS or auth). Its storage lives in
# a directory the workflow restores from and saves to the WarpBuild cache.
#
# On Windows, scripts/siso-cache.ps1 runs bb-storage instead; report serves both.
#
# Usage: siso-cache.sh start <dir> <restored: true|false>
#        siso-cache.sh stop <dir>
#        siso-cache.sh report <out dir>
set -euo pipefail

server="$RUNNER_TEMP/bazel-remote"
pidfile="$RUNNER_TEMP/bazel-remote.pid"

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

case "${1:-}" in
start)
    dir=$2
    if [ "$3" != true ]; then
        echo "::notice::Starting from an empty Siso cache"
        find "${dir:?}" -mindepth 1 -delete
    fi
    du -sh "$dir"
    version=2.6.4
    case "$(uname -s)-$(uname -m)" in
    Linux-x86_64)
        asset=linux-amd64 sha256=6a6b64666c2238ec6b49b7b29f5e41e4149de09417a0028897c9bffe40376876 ;;
    Darwin-arm64)
        asset=darwin-arm64 sha256=ebde44a9dd6fd645b1ee36b6bf5fe141c3e5aa193ae59f031b50cc390cd1a0a2 ;;
    *)
        echo "No bazel-remote build is pinned for $(uname -s) $(uname -m)" >&2
        exit 1 ;;
    esac
    curl -fsSL --retry 3 -o "$server" \
        "https://github.com/buchgr/bazel-remote/releases/download/v$version/bazel-remote-$version-$asset"
    echo "$sha256  $server" | sha256 -c -
    chmod +x "$server"
    # 30 GB holds several CEF versions; bazel-remote evicts the least recently
    # used entries beyond that, which keeps the saved cache from growing.
    nohup "$server" --dir "$dir" --max_size 30 \
        --grpc_address localhost:9092 --http_address localhost:9090 \
        > "$RUNNER_TEMP/bazel-remote.log" 2>&1 &
    echo $! > "$pidfile"
    for _ in $(seq 60); do curl -fs localhost:9090/status >/dev/null && break; sleep 1; done
    curl -fs localhost:9090/status
    echo "CEF_SISO_REAPI_ADDRESS=localhost:9092" >> "$GITHUB_ENV"
    ;;
stop)
    pid=$(cat "$pidfile" 2>/dev/null) || exit 0
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 60); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
    du -sh "$2"
    ;;
report)
    out=$2
    # bazel-remote reports its size; bb-storage (Windows) has no such page.
    if status=$(curl -fs localhost:9090/status); then
        echo "Cache server: \`$(tr -d '\n ' <<< "$status")\`"
    fi
    # A cache hit must produce what compiling would, so a warm build's CEF
    # library should match a cold build's of the same version byte for byte.
    framework="Chromium Embedded Framework.framework"
    for lib in "$out/libcef.so" "$out/libcef.dll" "$out/$framework/Chromium Embedded Framework" \
        "$out/$framework/Versions/A/Chromium Embedded Framework"; do
        if [ -f "$lib" ] && [ ! -L "$lib" ]; then
            echo
            echo "\`${lib#"$out/"}\` SHA-256: \`$(sha256 < "$lib" | cut -d' ' -f1)\`"
        fi
    done
    metrics="$out/siso_metrics.json"
    if [ -f "$metrics" ]; then
        python=python3; [ "${RUNNER_OS:-}" != Windows ] || python=python
        "$python" -I "$(dirname "$0")/siso-metrics.py" "$metrics"
    fi
    ;;
*)
    echo "usage: $0 start <dir> <restored>|stop <dir>|report <out dir>" >&2
    exit 2
    ;;
esac

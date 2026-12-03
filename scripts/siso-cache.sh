#!/usr/bin/env bash
# Runs the job's Siso cache: bazel-remote, a cache-only REAPI server, bound to
# localhost so only this job reaches it (no TLS or auth). Its storage lives in
# a directory the workflow restores from and saves to the WarpBuild cache.
#
# Usage: siso-cache.sh start <dir> <restored: true|false>
#        siso-cache.sh stop <dir>
#        siso-cache.sh report <out dir>
set -euo pipefail

version=2.6.4
sha256=6a6b64666c2238ec6b49b7b29f5e41e4149de09417a0028897c9bffe40376876
server="$RUNNER_TEMP/bazel-remote"
pidfile="$RUNNER_TEMP/bazel-remote.pid"

case "${1:-}" in
start)
    dir=$2
    if [ "$3" != true ]; then
        echo "::notice::Starting from an empty Siso cache"
        find "${dir:?}" -mindepth 1 -delete
    fi
    du -sh "$dir"
    curl -fsSL --retry 3 -o "$server" \
        "https://github.com/buchgr/bazel-remote/releases/download/v$version/bazel-remote-$version-linux-amd64"
    echo "$sha256  $server" | sha256sum -c -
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
    echo "Cache server: \`$(curl -fs localhost:9090/status | tr -d '\n ')\`"
    metrics="$out/siso_metrics.json"
    if [ -f "$metrics" ]; then
        python3 -I "$(dirname "$0")/siso-metrics.py" "$metrics"
    fi
    ;;
*)
    echo "usage: $0 start <dir> <restored>|stop <dir>|report <out dir>" >&2
    exit 2
    ;;
esac

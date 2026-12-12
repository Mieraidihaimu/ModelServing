#!/bin/bash
# Start a background daemon from the user's terminal without a login item.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
bin="$PWD/.build/bin/modelserving"
pidfile=.build/daemon.pid
log=.build/daemon.log

running() {
    [[ -r "$pidfile" ]] || return 1
    read -r pid < "$pidfile" || return 1
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    [[ "$(ps -ww -p "$pid" -o command=)" == "$bin" ]]
}

case "${1:-}" in
    start)
        test -x "$bin" || { echo 'Run make build first.' >&2; exit 1; }
        if running; then echo "Already running (PID $pid)"; exit 0; fi
        nohup "$bin" </dev/null >>"$log" 2>&1 &
        pid=$!
        echo "$pid" > "$pidfile"
        for ((i=0;i<60;i++)); do
            kill -0 "$pid" 2>/dev/null || break
            code=$(curl --noproxy '*' --max-time 1 -s -o /dev/null -w '%{http_code}' http://127.0.0.1:11435/health || true)
            if [[ "$code" == 200 || "$code" == 401 ]] && running; then
                echo "ModelServing started (PID $pid)"
                exit 0
            fi
            sleep .1
        done
        if running; then kill "$pid"; fi
        echo "Startup failed. See $log" >&2
        exit 1
        ;;
    stop)
        if ! running; then echo 'No managed daemon running.'; exit 0; fi
        kill -TERM "$pid"
        for ((i=0;i<170;i++)); do
            if ! running; then
                rm -f "$pidfile"
                echo 'ModelServing stopped.'
                exit 0
            fi
            sleep .1
        done
        echo 'Shutdown still pending.' >&2
        exit 1
        ;;
    *) echo "Usage: bash scripts/agent.sh start|stop" >&2; exit 2 ;;
esac

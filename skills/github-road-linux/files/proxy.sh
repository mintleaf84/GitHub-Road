#!/bin/sh
# proxy.sh -- the operator surface for github-road-proxy.py (the userspace proxy).
#
#   sh proxy.sh start     bring the proxy up (idempotent: never a second instance)
#   sh proxy.sh stop      take it down (idempotent: no error if it was already down)
#   sh proxy.sh status    is it up, on which port, and does the pin file have depth?
#   sh proxy.sh env       the exact export/git snippet, on stdout, safe to eval
#   sh proxy.sh test      self-check: the connection really dialed a PINNED address
#
# Output is machine-readable (`[section] key=value` lines, like status.sh), exit 0 on
# success and non-zero otherwise, so ghr/status.sh/a cron job can act on it.
#
# Why this exists at all (measured on this box, 2026-12-01):
#SRC: `gh` is a Go binary and never calls libc getaddrinfo, so the LD_PRELOAD shim
#      cannot touch it: with api.github.com pinned to a blackhole, `curl` returned
#      HTTP 000 while `gh api meta` still answered 200 in 2 s.
#SRC: a userspace proxy that dials the pinned IP does reach Go: pin=192.0.2.1 ->
#      `curl -x http://127.0.0.1:18080 https://github.com/` -> 502; pin=20.27.177.113
#      -> 200 (21.6 s); `HTTPS_PROXY=http://127.0.0.1:18080 gh api meta` -> 200 in 3 s.
#      HTTPS_PROXY is honoured by Go, curl and git at the same time -- on this box it
#      is the only mechanism that covers all three clients.
#
# 安全提醒（也见 usage()）：代理只做 TLS **隧道**（CONNECT），看不到明文，所以第三方
# 可见的代理读不到你的 HTTPS 内容；但走 **明文 HTTP** 时，URL 里的凭据会原样转发出去
# —— 千万不要把 token/password 写进 http:// URL 里经过它。
#
# 环境变量（默认值、单位和出处全部写在下面的 CONFIG 块里；proxy.sh 是唯一入口，
# 它会把解析后的值 export 给 python，所以两边不可能读到不同的配置）：
#   GITHUB_ROAD_PROXY_PORT / _BIND / _PID / _LOG / _PIN / _CONNECT_TIMEOUT /
#   _TEST_HOST / _TEST_MAX_TIME / _START_WAIT_TRIES / _START_WAIT_STEP /
#   _STOP_WAIT_TRIES / _STOP_WAIT_STEP / _PY
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"

# ============================================================================
# CONFIG -- every number this script uses, with its unit and #SRC: provenance.
# (Same discipline as status.sh / ensure-running.sh / github-road-proxy.py.)
# ============================================================================
PROG="${GITHUB_ROAD_PROXY_PY:-$HERE/github-road-proxy.py}"   # DERIVED: same directory
#SRC: 18080 = the port this mechanism was verified on 2026-12-01 (prototype
#      /tmp/cproxy.py: 502 for the blackhole pin, 200 for a good pin, `gh api meta`
#      200 in 3 s). Unprivileged, and not 3128/8080 (squid/envoy collisions).
PORT="${GITHUB_ROAD_PROXY_PORT:-18080}"
BIND="${GITHUB_ROAD_PROXY_BIND:-127.0.0.1}"
#SRC: loopback only, deliberately: a proxy that dials arbitrary hosts and is reachable
#      from the network is an open-relay hazard. github-road-proxy.py refuses any other
#      bind, and test-proxy.sh asserts that refusal.
PIDFILE="${GITHUB_ROAD_PROXY_PID:-$HOME/.hermes/github-road-proxy.pid}"
LOG_FILE="${GITHUB_ROAD_PROXY_LOG:-$HOME/.hermes/github-road-proxy.log}"
#SRC: same directory/naming as GITHUB_ROAD_LOG (status.sh, ensure-running.sh), so one
#      `tail -f ~/.hermes/*.log` shows the whole self-healing story.
PIN_FILE="${GITHUB_ROAD_PROXY_PIN:-${GITHUB_ROAD_PIN:-$HOME/.hermes/github-pin}}"
#SRC: deliberately the *same file* the shim and the selector use (libpin.c:79
#      ".hermes/github-pin", select-github-ip.sh:166): one list, two enforcement
#      points. If they differed, the Go client would dial an address the selector never
#      probed, and the pin would silently stop being the thing carrying the traffic.
#SRC: 5 s per dial, same value as the proxy's own default: an unbounded connect() to a
#      filtered address costs the kernel's SYN retry budget (~127 s, tcp_syn_retries=6),
#      and a working address here connects in <1 s. One name, two readers, no drift.
CONNECT_TIMEOUT="${GITHUB_ROAD_PROXY_CONNECT_TIMEOUT:-5}"      # s / dial
#SRC: 20 x 0.1 s = 2 s to confirm the proxy came up. The startup path in
#      github-road-proxy.py does no networking before bind(), and binding a loopback
#      port is immediate, so 2 s only ever covers python interpreter start-up; this is
#      the same budget ensure-running.sh's START_POLL_* uses (its #SRC: the pid is
#      written before any probe). Longer only makes the caller wait.
START_WAIT_TRIES="${GITHUB_ROAD_PROXY_START_WAIT_TRIES:-20}"  # n tries
START_WAIT_STEP="${GITHUB_ROAD_PROXY_START_WAIT_STEP:-0.1}"   # s / try
#SRC: SIGTERM is handled by a handler that returns at once, so 2 s is generous; KILL is
#      only a backstop for a wedged interpreter.
STOP_WAIT_TRIES="${GITHUB_ROAD_PROXY_STOP_WAIT_TRIES:-20}"    # n tries
STOP_WAIT_STEP="${GITHUB_ROAD_PROXY_STOP_WAIT_STEP:-0.1}"     # s / try
#SRC: the health-probe budget has to be *larger* than the slowest successful request
#      measured through this proxy (21.6 s for https://github.com/ on 2026-12-01),
#      otherwise a working-but-slow pin would be reported as broken. The per-dial cap
#      stays CONNECT_TIMEOUT; this is the whole-request ceiling.
TEST_MAX_TIME="${GITHUB_ROAD_PROXY_TEST_MAX_TIME:-30}"        # s
TEST_HOST="${GITHUB_ROAD_PROXY_TEST_HOST:-}"                  # n: empty = first pinned host
TEST_URL="${GITHUB_ROAD_PROXY_TEST_URL:-}"                    # empty = https://<host>/
#SRC: both overrides exist so the self-check can be driven against a loopback upstream
#      by test-proxy.sh (an offline, deterministic assertion). Left unset by an
#      operator, `test` probes the real thing: the first host the pin file names, over
#      https, which is the path gh/curl/git actually use.
#SRC: <host>:<port> -> <ip> lines are the only way to see *which* address a CONNECT
#      tunnel dialed (the TLS is end-to-end, so curl only knows the proxy). 8 lines is
#      more than the 3 addresses the selector ever pins for one host.
LOG_TAIL_LINES="${GITHUB_ROAD_PROXY_LOG_TAIL_LINES:-8}"
MIN_DEPTH="${GITHUB_ROAD_STATUS_MIN_DEPTH:-2}"                # n IPs/host

# ============================================================================
# End of CONFIG -- mechanisms only below.
# ============================================================================

say() { printf '%s\n' "$*"; }

# --- is the pid in the pidfile really *our* proxy? -------------------------
#SRC: a pidfile alone is not evidence: ensure-running.sh's #SRC records a daemon that
#      died silently in October and left pid 14063 in its lock for 32 days, and pids
#      are reused. So kill -0 must be followed by reading /proc/<pid>/cmdline.
# Identity rule: argv[0] is python, one argv element is this program, and -- when
# /proc/<pid>/environ is readable (it is, for our own uid) -- that process was started
# with *this* PIN_FILE in its environment. Without the last part, a second, unrelated
# instance (different pin file, e.g. a test run) would be mistaken for ours.
proxy_pid_alive() { # $1 = candidate pid
    _ppa_p="$1"
    case "$_ppa_p" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$_ppa_p" 2>/dev/null || return 1
    if [ -r "/proc/$_ppa_p/cmdline" ]; then
        #SRC: the redirects are wrapped in a subshell: if the process exits between the
        #      test and the read, dash reports "cannot open /proc/<pid>/environ" on the
        #      *shell's* stderr, which a `2>/dev/null` on the command itself cannot
        #      silence (measured: that noise appeared during `proxy.sh stop`).
        _ppa_args="$( (tr '\0' '\n' <"/proc/$_ppa_p/cmdline") 2>/dev/null)"
        _ppa_first="$(printf '%s\n' "$_ppa_args" | sed -n '1p')"
        # argv[0] has to be python and one argument has to be *this* file: a bare
        # "the string appears somewhere" test would match grep/sed/touch too.
        case "${_ppa_first##*/}" in python|python3*) ;; *) return 1 ;; esac
        _ppa_hit=0
        while IFS= read -r _ppa_a; do
            [ "${_ppa_a##*/}" = "github-road-proxy.py" ] && _ppa_hit=1
        done <<EOA
$_ppa_args
EOA
        [ "$_ppa_hit" = 1 ] || return 1
        if [ -r "/proc/$_ppa_p/environ" ]; then
            ( tr '\0' '\n' <"/proc/$_ppa_p/environ" ) 2>/dev/null |
                grep -qxF "GITHUB_ROAD_PROXY_PIN=$PIN_FILE" || return 1
        fi
        return 0
    fi
    ps -o args= -p "$_ppa_p" 2>/dev/null | grep -q -- 'github-road-proxy.py'
}

# Pids on this machine that look like our proxy (used when the pidfile is missing or
# stale but something already owns the port).
proxy_pids() {
    for _pp_path in $(grep -l -- 'github-road-proxy.py' /proc/[0-9]*/cmdline 2>/dev/null | cut -d/ -f3); do
        proxy_pid_alive "$_pp_path" && printf '%s\n' "$_pp_path"
    done
}

pidfile_pid() { awk 'NR==1{print $1; exit}' "$PIDFILE" 2>/dev/null || true; }

running_pid() { # prints our live pid, empty if not running
    _rp_c="$(pidfile_pid)"
    if proxy_pid_alive "$_rp_c"; then printf '%s' "$_rp_c"; return 0; fi
    # pidfile wrong/stale -> a live instance elsewhere still counts as "running"
    for _rp_o in $(proxy_pids); do printf '%s' "$_rp_o"; return 0; done
    return 1
}

#SRC: the port check is a TCP connect probe through python3, not /proc/net/tcp and not
#      ss/lsof: on this box /proc/net/tcp is "Permission denied" and ss/lsof/pgrep are
#      not installed (measured 2026-12-01), while python3 is a hard dependency anyway.
#      With nothing listening the probe fails with ECONNREFUSED (errno 111).
port_open() { # $1 = port (optional) -> 0 if something accepts on BIND:$port
    _po_port="${1:-$PORT}"
    python3 - "$BIND" "$_po_port" "$CONNECT_TIMEOUT" <<'EOP' >/dev/null 2>&1
import socket, sys
addr, port, timeout = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
s = socket.socket()
s.settimeout(timeout)
try:
    s.connect((addr, port))
except OSError:
    sys.exit(1)
finally:
    try:
        s.close()
    except OSError:
        pass
EOP
}

# Pass the resolved configuration down: one CONFIG block (this one) is the single
# source of truth for both processes.
proxy_export_env() {
    GITHUB_ROAD_PROXY_PORT="$PORT"
    GITHUB_ROAD_PROXY_BIND="$BIND"
    GITHUB_ROAD_PROXY_PIN="$PIN_FILE"
    GITHUB_ROAD_PROXY_LOG="$LOG_FILE"
    GITHUB_ROAD_PROXY_CONNECT_TIMEOUT="$CONNECT_TIMEOUT"
    export GITHUB_ROAD_PROXY_PORT GITHUB_ROAD_PROXY_BIND GITHUB_ROAD_PROXY_PIN
    export GITHUB_ROAD_PROXY_LOG GITHUB_ROAD_PROXY_CONNECT_TIMEOUT
}

# --- the pin file, read the same way status.sh reads it -------------------
pin_hosts()  { awk '!/^#/ && NF >= 2 { h[$1] = 1 } END { n = 0; for (k in h) n++; print n + 0 }' "$PIN_FILE" 2>/dev/null; }
pin_total()  { awk '!/^#/ && NF >= 2 { n++ } END { print n + 0 }' "$PIN_FILE" 2>/dev/null; }
pin_report() { awk '!/^#/ && NF >= 2 { c[$1]++; ips[$1] = ips[$1] " " $2 }
    END { for (h in c) printf "[pin] host=%s pinned=%d ips=%s\n", h, c[h], ips[h] }' "$PIN_FILE" 2>/dev/null; }
pin_min()    { awk '!/^#/ && NF >= 2 { c[$1]++ } END { m = 0; for (h in c) if (m == 0 || c[h] < m) m = c[h]; print m + 0 }' "$PIN_FILE" 2>/dev/null; }
pin_ips_of() { awk -v h="$1" '!/^#/ && $1 == h { printf "%s ", $2 }' "$PIN_FILE" 2>/dev/null; }
pin_first_host() { awk '!/^#/ && NF >= 2 { print $1; exit }' "$PIN_FILE" 2>/dev/null; }

proxy_usage() {
    cat <<'EOU'
usage: sh proxy.sh start | stop | status | env | test

  start   detached proxy on 127.0.0.1:<port>; idempotent (a live instance is
          reported, never a second one); refuses to start without python3
  stop    stops it and removes the pidfile; a no-op stop is not an error
  status  running/pid/port + per-host pinned depth from the pin file
  env     prints the exact export snippet and the per-command git one-liner
          (stdout is shell code: eval "$(sh proxy.sh env)")
  test    sends one request through the proxy and asserts the address it dialed is
          one of the pinned ones for that host, and prints which one it was

Safety note about a third-party-visible proxy: for HTTPS the proxy only tunnels
bytes (CONNECT), so nobody in the middle can read your traffic or your tokens;
over plain HTTP everything is in the clear, so never put credentials in an
http:// URL that goes through a proxy.
EOU
}

case "${1:-}" in
    start)
        [ -f "$PROG" ] || { say "FAIL missing $PROG"; exit 1; }
        #SRC: python3 is a hard requirement (the proxy is python, stdlib only);
        #      refusing here beats a pidfile pointing at a dead exec. Note that
        #      `command -v` is the check, NOT `python3 -V`: on this box the version
        #      banner segfaults (measured 2026-12-01: python3 -V -> SIGSEGV while
        #      python3 -c 'print(1)' works), so probing it would report "no python".
        command -v python3 >/dev/null 2>&1 || {
            say "FAIL python3 not found -- the proxy is a python3 program; install python3 or use the LD_PRELOAD shim path instead"
            exit 1; }
        pid="$(running_pid || true)"
        if [ -n "$pid" ]; then
            say "ok running pid=$pid port=$PORT pidfile=$PIDFILE"
            exit 0
        fi
        # Nothing of ours is running, but the port may belong to someone else.
        if port_open; then
            other="$(proxy_pids | tr '\n' ' ')"
            say "FAIL port $BIND:$PORT is already in use (pids=${other:-unknown}) -- another proxy is listening; set GITHUB_ROAD_PROXY_PORT or stop it first"
            exit 1
        fi
        mkdir -p "$(dirname "$PIDFILE")" 2>/dev/null || { say "FAIL cannot create $(dirname "$PIDFILE")"; exit 1; }
        mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
        proxy_export_env
        # Detached: nohup + & so a cron job, a shell hook or `sh proxy.sh start`
        # inside a script never hangs, and the proxy survives this script exiting.
        nohup python3 "$PROG" >>"$LOG_FILE" 2>&1 &
        newpid=$!
        printf '%s\n' "$newpid" >"$PIDFILE" 2>/dev/null || { say "FAIL cannot write $PIDFILE"; exit 1; }
        i=0
        while [ "$i" -lt "$START_WAIT_TRIES" ]; do
            if port_open; then
                say "started pid=$newpid port=$PORT bind=$BIND pin=$PIN_FILE log=$LOG_FILE"
                exit 0
            fi
            if ! proxy_pid_alive "$newpid"; then
                say "FAIL proxy exited immediately (log=$LOG_FILE) -- check the pin file and the port"
                rm -f "$PIDFILE" 2>/dev/null
                exit 1
            fi
            sleep "$START_WAIT_STEP"
            i=$((i + 1))
        done
        say "FAIL proxy did not listen on $BIND:$PORT within $((START_WAIT_TRIES))x${START_WAIT_STEP}s (pid=$newpid, log=$LOG_FILE)"
        kill -TERM "$newpid" 2>/dev/null
        rm -f "$PIDFILE" 2>/dev/null
        exit 1
        ;;

    stop)
        pid="$(running_pid || true)"
        if [ -n "$pid" ]; then
            kill -TERM "$pid" 2>/dev/null || true
            i=0
            while [ "$i" -lt "$STOP_WAIT_TRIES" ] && proxy_pid_alive "$pid"; do
                sleep "$STOP_WAIT_STEP"
                i=$((i + 1))
            done
            if proxy_pid_alive "$pid"; then
                kill -KILL "$pid" 2>/dev/null || true
                say "killed pid=$pid"
            else
                say "stopped pid=$pid"
            fi
        else
            say "not running (pidfile=$PIDFILE)"
        fi
        # Only remove a pidfile that still names a process we just stopped (or a dead
        # pid): never overwrite a pidfile owned by a live instance.
        cur="$(pidfile_pid)"
        if [ -n "$cur" ] && ! proxy_pid_alive "$cur"; then rm -f "$PIDFILE" 2>/dev/null; fi
        exit 0
        ;;

    status)
        say '[proxy] ---'
        pid="$(running_pid || true)"
        code=0
        if [ -n "$pid" ]; then
            say "[proxy] running=yes pid=$pid port=$PORT bind=$BIND pidfile=$PIDFILE"
            # No "age=" line here on purpose. #SRC: measured 2026-12-01 on this box:
            # `ps -o etimes=` (the idiom status.sh uses) returns 4294967295 for every
            # process here -- procps cannot read the boot time in this container -- and
            # /proc/uptime disagrees with /proc/<pid>/stat's start field, so any age I
            # printed would be a wrong number. Uptime is the daemon's job
            # (github-road-daemon.sh heartbeat), not the proxy's.
        else
            say "[proxy] running=no pidfile=$PIDFILE -> 修法: sh $HERE/proxy.sh start"
            code=1
        fi
        if port_open; then
            say "[proxy] port-listening=yes addr=$BIND:$PORT"
        else
            say "[proxy] port-listening=no addr=$BIND:$PORT"
            [ "$code" = 0 ] && code=1
        fi
        say "[proxy] log=$LOG_FILE"
        say '[pin] ---'
        if [ -f "$PIN_FILE" ]; then
            say "[pin] file=$PIN_FILE mtime=$(date -r "$PIN_FILE" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
            pin_report
            hosts="$(pin_hosts)"; total="$(pin_total)"; min="$(pin_min)"
            say "[pin] hosts=$hosts entries=$total min-entries-per-host=$min"
            # ">=1 entry per host" is the requirement; MIN_DEPTH (the same threshold
            # status.sh uses) is reported as a warning because a single address means
            # there is no failover left.
            if [ "${total:-0}" -lt 1 ]; then
                say "[pin] !! 没有任何 pin -> 修法: bash $HERE/fix-now.sh 重选"
                code=1
            elif [ "${min:-0}" -lt "$MIN_DEPTH" ]; then
                say "[pin] !! 有主机只有 1 个 IP（无失败转移）-> 修法: bash $HERE/fix-now.sh 重选"
            fi
        else
            say "[pin] !! 不存在: $PIN_FILE -> 修法: bash $HERE/fix-now.sh"
            code=1
        fi
        exit "$code"
        ;;

    env)
        # stdout is pure shell code so `eval "$(sh proxy.sh env)"` works; everything
        # that is not shell code is a comment.
        say "# github-road-linux: route GitHub through the local proxy on $BIND:$PORT"
        say "export HTTPS_PROXY=\"http://$BIND:$PORT\""
        say "export HTTP_PROXY=\"http://$BIND:$PORT\""
        say "export NO_PROXY=\"localhost,127.0.0.1\""
        say "# lower-case spellings too: Go's proxy lookup, libcurl and git read those as well"
        say "export https_proxy=\"http://$BIND:$PORT\""
        say "export http_proxy=\"http://$BIND:$PORT\""
        say "export no_proxy=\"localhost,127.0.0.1\""
        say "# one command only, no environment change:"
        say "#   git -c http.proxy=http://$BIND:$PORT -c https.proxy=http://$BIND:$PORT ls-remote --heads https://github.com/git/git.git"
        say "# undo per-command overrides without touching config: the -c flags above are not persisted."
        say "# remove from git config if it was ever written globally:"
        say "#   git config --global --unset http.proxy; git config --global --unset https.proxy"
        pid="$(running_pid || true)"
        [ -n "$pid" ] || say "note: the proxy is not running -- sh $HERE/proxy.sh start" >&2
        exit 0
        ;;

    test)
        say '[proxy] test ---'
        pid="$(running_pid || true)"
        if [ -z "$pid" ]; then
            say "[proxy] test result=FAIL reason=not-running (sh $HERE/proxy.sh start)"
            exit 1
        fi
        if [ ! -f "$PIN_FILE" ]; then
            say "[proxy] test result=FAIL reason=no-pin-file ($PIN_FILE)"
            exit 1
        fi
        host="${TEST_HOST:-$(pin_first_host)}"
        if [ -z "$host" ] && [ -n "$TEST_URL" ]; then
            host="$(printf '%s' "$TEST_URL" | sed -e 's|^[a-zA-Z][a-zA-Z0-9+.-]*://||' -e 's|/.*||' -e 's|:[0-9]*$||')"
        fi
        if [ -z "$host" ]; then
            say "[proxy] test result=FAIL reason=pin-file-has-no-host (set GITHUB_ROAD_PROXY_TEST_HOST)"
            exit 1
        fi
        url="${TEST_URL:-https://$host/}"
        pinned="$(pin_ips_of "$host")"
        if [ -z "$pinned" ]; then
            say "[proxy] test result=FAIL reason=host-$host-has-no-pinned-address"
            exit 1
        fi
        say "[proxy] test host=$host pinned=$pinned"
        # Only lines written by *this* probe count, so an old success cannot make the
        # check pass.
        before=0
        [ -f "$LOG_FILE" ] && before="$(wc -l <"$LOG_FILE" 2>/dev/null | tr -d ' ')"
        # --noproxy '': this box exports no_proxy=127.0.0.1,localhost,::1, and curl
        # would otherwise silently bypass the proxy and the check would lie.
        code="$(curl --noproxy '' -sS -o /dev/null -m "$TEST_MAX_TIME" \
            --connect-timeout "$CONNECT_TIMEOUT" \
            -x "http://$BIND:$PORT" -w '%{http_code}' "$url" 2>/dev/null)"
        rc=$?
        say "[proxy] test probe=$url curl_exit=$rc http_code=${code:-000}"
        newlog="$(tail -n +$((before + 1)) "$LOG_FILE" 2>/dev/null | tail -n "$LOG_TAIL_LINES")"
        if [ -z "$newlog" ]; then
            say "[proxy] test result=FAIL reason=no-dial-lines-in-log ($LOG_FILE -- 若日志被设为 stderr 则无法核对真实 IP)"
            exit 1
        fi
        printf '%s\n' "$newlog" | sed 's/^/[proxy] log /'
        dialed="$(printf '%s\n' "$newlog" | awk -v h="$host" \
            'index($0, "proxy " h ":") == 1 && $NF == "(ok)" { print $(NF-1); exit }' | sed 's/.*-> //')"
        if [ -z "$dialed" ]; then
            say "[proxy] test result=FAIL reason=no-successful-dial-for-$host"
            exit 1
        fi
        inpin=0
        for ip in $pinned; do
            [ "$ip" = "$dialed" ] && inpin=1
        done
        say "[proxy] test dialed=$dialed peer-pinned=$([ "$inpin" = 1 ] && echo yes || echo no)"
        if [ "$inpin" != 1 ]; then
            say "[proxy] test result=FAIL reason=dialed-address-is-not-pinned"
            exit 1
        fi
        say "[proxy] test result=PASS"
        exit 0
        ;;

    -h|--help|help|"")
        proxy_usage
        [ "${1:-}" = "" ] && exit 2
        exit 0
        ;;

    *)
        say "FAIL unknown subcommand: $1"
        proxy_usage >&2
        exit 2
        ;;
esac

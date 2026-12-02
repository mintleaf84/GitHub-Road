#!/bin/sh
# test-proxy.sh -- offline, deterministic tests for github-road-proxy.py + proxy.sh.
#
#   run:  sh skills/github-road-linux/files/test-proxy.sh      (must exit 0)
#
# Nothing here touches the network: the "upstream" is a `python3 -m http.server` bound
# to 127.0.0.1, and the test host name is pinned to loopback through a throwaway pin
# file, so every dial is decided by the pin file -- which is exactly the behaviour under
# test. 192.0.2.1 (TEST-NET-1, RFC 5737) stands for "the blocked/blackhole address": it
# is guaranteed not to answer, which makes the failover and timeout assertions
# deterministic instead of a race against the internet.
#
#SRC: the two-address pin list in case (2) is not decoration. Measured on this box
#      2026-12-01: with one pinned IP every client fails (curl HTTP 000, git ls-remote
#      31 s connect failure) and with two -- blackhole first, good IP second -- the same
#      command succeeds via failover in 25 s. That is what saved the session, and both
#      the shim and this proxy are expected to walk the list in order
#      (select-github-ip.sh writes up to GITHUB_ROAD_PIN_COUNT=3 per host).
#
# Everything this script starts is killed on exit (trap), including the http.server.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
PROXY="$HERE/github-road-proxy.py"
PROXY_SH="$HERE/proxy.sh"
[ -f "$PROXY" ] && [ -f "$PROXY_SH" ] || { echo "FAIL missing $PROXY or $PROXY_SH"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "FAIL python3 is required"; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "FAIL curl is required"; exit 1; }

T="$(mktemp -d "${TMPDIR:-/tmp/opencode}/ghr-proxy-test.XXXXXX")" || exit 1
MARKER="GHR-MARKER-$$"                    # unique per run: proves the *body* is ours
mkdir -p "$T/web"
printf 'upstream says %s\n' "$MARKER" >"$T/web/index.html"

#SRC: 2 s per dial keeps the dead-address cases deterministic and the whole run in the
#      seconds range; it is the proxy's own knob (GITHUB_ROAD_PROXY_CONNECT_TIMEOUT),
#      overridden here rather than hardcoded in the program.
CT=2
# Budget for case (3): the 502 must arrive after at most one dial of CT.
#SRC: +2 s of slack covers process scheduling only. Without that bound the failure mode
#      is the kernel's SYN retry budget (~127 s, tcp_syn_retries=6), which is precisely
#      what a bounded dial exists to avoid.
MAX_502=$((CT + 2))

fails=0
body_seq=0
pass() { printf 'PASS %s\n' "$1"; }
t() { # $1 = shell condition, $2 = what it proves
    if eval "$1"; then pass "$2"; else
        printf 'FAIL %s\n' "$2"
        fails=$((fails + 1))
        if [ -f "$T/log" ]; then tail -n 12 "$T/log" | sed 's/^/    log: /'; fi
        if [ -f "$T/raw.log" ]; then tail -n 8 "$T/raw.log" | sed 's/^/    raw: /'; fi
        if [ -f "$T/pin" ]; then sed 's/^/    pin: /' "$T/pin"; fi
        [ -n "${T_FAILHINT:-}" ] && printf '    hint: %s\n' "$T_FAILHINT"
    fi
}
T_FAILHINT=""

# ---------------------------------------------------------------- cleanup / counting
# Identity rule for "our instance", same as proxy.sh uses: the argv is the proxy and
# the process environment carries that pin file. Without the pin part, an unrelated
# proxy (the live one on 18080, or another case of this test) would be counted.
my_pids() {
    for _p in $(grep -l -- 'github-road-proxy.py' /proc/[0-9]*/cmdline 2>/dev/null | cut -d/ -f3); do
        [ -r "/proc/$_p/environ" ] || continue
        # the subshell keeps a process exiting mid-scan from printing a shell error
        ( tr '\0' '\n' <"/proc/$_p/environ" ) 2>/dev/null | grep -qxF "GITHUB_ROAD_PROXY_PIN=$1" || continue
        printf '%s\n' "$_p"
    done
}
inst_count() { my_pids "$1" | grep -c . ; }
on_exit() {
    for _p in $(cat "$T/pids" 2>/dev/null); do kill -KILL "$_p" 2>/dev/null || true; done
    for _p in $(my_pids "$T/pin"; my_pids "$T/pin-op"; my_pids "$T/pin6"); do
        kill -KILL "$_p" 2>/dev/null || true
    done
    rm -rf "$T"
}
trap 'on_exit' EXIT INT TERM

# ---------------------------------------------------------------- free ports
#SRC: ports come from the OS (bind port 0) instead of fixed numbers, so this test cannot
#      collide with a real proxy on 18080 or with a previous run. The close-then-reuse
#      race is negligible, and if it ever hit, the proxy's bind failure is loud.
free_port() {
    python3 - <<'EOP'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
EOP
}
UP=$(free_port); PA=$(free_port); PO=$(free_port); P6=$(free_port); PR=$(free_port)

probe_port() { # $1 port -> 0 if something accepts on it
    python3 - "$1" <<'EOP' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(2.0)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except OSError:
    sys.exit(1)
s.close()
EOP
}

# --- the fake upstream: loopback only ------------------------------------
python3 -m http.server "$UP" --bind 127.0.0.1 --directory "$T/web" >>"$T/up.log" 2>&1 &
echo "$!" >>"$T/pids"
i=0
while [ "$i" -lt 50 ] && ! probe_port "$UP"; do sleep 0.1; i=$((i + 1)); done
if ! probe_port "$UP"; then
    printf 'FAIL fake upstream did not start on 127.0.0.1:%s\n' "$UP"
    cat "$T/up.log" 2>/dev/null
    exit 1
fi

# ---------------------------------------------------------------- helpers
start_raw() { # $1=port $2=pin-file  [extra VAR=value ...]
    _sr_port=$1; _sr_pin=$2; shift 2
    env "$@" GITHUB_ROAD_PROXY_PORT="$_sr_port" GITHUB_ROAD_PROXY_PIN="$_sr_pin" \
        GITHUB_ROAD_PROXY_LOG="$T/log" GITHUB_ROAD_PROXY_CONNECT_TIMEOUT="$CT" \
        python3 "$PROXY" >>"$T/raw.log" 2>&1 &
    echo "$!" >>"$T/pids"
    _sr_i=0
    while [ "$_sr_i" -lt 50 ] && ! probe_port "$_sr_port"; do sleep 0.1; _sr_i=$((_sr_i + 1)); done
    probe_port "$_sr_port"
}
getvia() { # $1=proxy port $2=url -> prints "<http_code> <time_total> <bodyfile>"
    body_seq=$((body_seq + 1))
    _gv_body="$T/body.$body_seq"
    curl --noproxy '' -sS -o "$_gv_body" -m 30 --connect-timeout "$CT" \
        -x "http://127.0.0.1:$1" -w '%{http_code} %{time_total}' "$2" 2>>"$T/curl.err"
    printf ' %s' "$_gv_body"
}
lastlog() { tail -n "${1:-12}" "$T/log" 2>/dev/null; }
loghas() { lastlog 40 | grep -qF -- "$1"; }
setpin() { # new pin content on stdin
    #SRC: the pause guarantees a new mtime_ns. The reload rule is libpin.c's signature
    #      compare (ino/size/mtime_ns), so a same-size rewrite inside one clock tick
    #      would legitimately not look like a change -- case (5) tests the rule, not luck.
    cat >"$T/pin"
    sleep 0.2
}
within() { # $1=seconds-observed $2=limit -> prints 1 when within
    python3 -c 'import sys; print(1 if float(sys.argv[1]) <= float(sys.argv[2]) else 0)' "$1" "$2"
}

# ============================================================================
# (0) bring up the proxy under test (defaults: normal resolution allowed)
# ============================================================================
printf 'probe.test 127.0.0.1\n' >"$T/pin"
: >"$T/log"
if ! start_raw "$PA" "$T/pin"; then
    echo "FAIL proxy did not come up on 127.0.0.1:$PA"
    cat "$T/raw.log" 2>/dev/null
    exit 1
fi
pass "(0) proxy starts on a loopback port with a throwaway pin file"
t 'grep -q "bind=127.0.0.1 port=$PA pin=$T/pin" "$T/log"' \
  "(0b) the startup line names the pin file and the port"

# ============================================================================
# (1) plain absolute-URI forwarding, dialed from the pin file (offline proof)
# ============================================================================
r="$(getvia "$PA" "http://probe.test:$UP/")"
code=${r%% *}
T_FAILHINT="curl stderr: $(tail -n 2 "$T/curl.err" 2>/dev/null | tr '\n' ' ')"
t '[ "$code" = 200 ] && grep -q "$MARKER" "${r##* }"' \
  "(1) forward-proxy GET http://probe.test:$UP/ -> 200 with our upstream body"
t 'loghas "proxy probe.test:$UP -> 127.0.0.1 (ok)"' \
  "(1b) the dial line shows the PINNED address was used: pin-based dialing, offline"
t '[ "$(inst_count "$T/pin")" = 1 ]' "(1c) exactly one instance is running"

# ============================================================================
# (2) failover: blackhole first, loopback second -> 200
# ============================================================================
setpin <<'EOP'
# two addresses, best-first, exactly the shape the selector writes
probe.test 192.0.2.1
probe.test 127.0.0.1
EOP
r="$(getvia "$PA" "http://probe.test:$UP/")"
code=${r%% *}; rest=${r#* }; ttotal=${rest%% *}
ok2c="$(within "$ttotal" "$((CT + 3))")"
T_FAILHINT="observed ${ttotal}s, limit $((CT + 3))s"
t '[ "$code" = 200 ] && grep -q "$MARKER" "${r##* }"' \
  "(2) pin=[192.0.2.1, 127.0.0.1] -> 200 through the SECOND pinned address"
t 'loghas "proxy probe.test:$UP -> 192.0.2.1 (fail)" && loghas "proxy probe.test:$UP -> 127.0.0.1 (ok)"' \
  "(2b) both dial attempts are logged, in pin-file order (fail then ok)"
t '[ "$ok2c" = 1 ]' "(2c) failover finished in ${ttotal}s (< CONNECT_TIMEOUT ${CT}s + slack)"

# ============================================================================
# (3) one blackhole address only -> 502 within CONNECT_TIMEOUT
# ============================================================================
setpin <<'EOP'
probe.test 192.0.2.1
EOP
r="$(getvia "$PA" "http://probe.test:$UP/")"
code=${r%% *}; rest=${r#* }; ttotal=${rest%% *}
ok3c="$(within "$ttotal" "$MAX_502")"
T_FAILHINT="observed ${ttotal}s, limit ${MAX_502}s"
t '[ "$code" = 502 ]' "(3) pin=[192.0.2.1] only -> 502 (no pinned address works)"
t '[ "$ok3c" = 1 ]' "(3b) the 502 arrives within CONNECT_TIMEOUT: ${ttotal}s <= ${MAX_502}s"

# ============================================================================
# (4) ONLY_PINNED=1 fails closed; with it off the same host resolves normally
# ============================================================================
printf 'other.test 127.0.0.1\n' >"$T/pin-op"
if ! start_raw "$PO" "$T/pin-op" GITHUB_ROAD_PROXY_ONLY_PINNED=1; then
    echo "FAIL ONLY_PINNED proxy did not start on $PO"
    cat "$T/raw.log" 2>/dev/null
fi
sleep 0.2
r="$(getvia "$PO" "http://localhost:$UP/")"
code=${r%% *}
T_FAILHINT="localhost must be absent from $T/pin-op"
t '[ "$code" = 502 ]' "(4) ONLY_PINNED=1 and an unpinned host -> 502 (refuses to resolve)"
t 'grep -q "only_pinned=1" "$T/log" && lastlog 40 | grep -qE "^proxy localhost:$UP -> none \(fail\)$"' \
  "(4b) the refusal is a logged failed dial and the start line says only_pinned=1"
r="$(getvia "$PA" "http://localhost:$UP/")"
code=${r%% *}
t '[ "$code" = 200 ] && loghas "proxy localhost:$UP -> 127.0.0.1 (ok)"' \
  "(4c) with ONLY_PINNED off the same host resolves normally and is served"

# ============================================================================
# (5) editing the pin file changes where the NEXT connection dials, no restart
# ============================================================================
setpin <<'EOP'
probe.test 127.0.0.1
EOP
getvia "$PA" "http://probe.test:$UP/" >/dev/null      # warm state: loopback, 200
setpin <<'EOP'
probe.test 192.0.2.1
EOP
r="$(getvia "$PA" "http://probe.test:$UP/")"; code=${r%% *}
T_FAILHINT="if this failed, the pin-file reload signature (ino/size/mtime_ns) is not being re-checked"
t '[ "$code" = 502 ] && loghas "proxy probe.test:$UP -> 192.0.2.1 (fail)"' \
  "(5) pin edited to a blackhole: the NEXT connection dials it (502), no restart"
setpin <<'EOP'
probe.test 127.0.0.1
EOP
r="$(getvia "$PA" "http://probe.test:$UP/")"; code=${r%% *}
t '[ "$code" = 200 ] && lastlog 3 | grep -qF "proxy probe.test:$UP -> 127.0.0.1 (ok)"' \
  "(5b) pin edited back to loopback: the NEXT connection dials loopback again (200)"

# ============================================================================
# (6) CONNECT establishes a tunnel and carries bytes (the upstream is plain HTTP here,
#     which proves the tunnel itself; with a real server the TLS stays end-to-end)
# ============================================================================
tc="$(python3 - "$PA" "$UP" "$MARKER" <<'EOT'
import socket, sys
port, up, marker = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3].encode()
s = socket.create_connection(("127.0.0.1", port), 5)
s.settimeout(5)
try:
    s.sendall(b"CONNECT probe.test:%d HTTP/1.1\r\nHost: probe.test\r\n\r\n" % up)
    head = s.recv(4096)
    if not head.startswith(b"HTTP/1.1 200"):
        print("bad-connect:%r" % head[:40]); sys.exit(0)
    s.sendall(b"GET / HTTP/1.1\r\nHost: probe.test\r\nConnection: close\r\n\r\n")
    body = b""
    while marker not in body:
        try:
            chunk = s.recv(4096)
        except socket.timeout:
            break
        if not chunk:
            break
        body += chunk
    print("ok" if marker in body else "no-body:%r" % body[:40])
except OSError as exc:
    print("error:%s" % exc)
finally:
    s.close()
EOT
)"
T_FAILHINT="tunnel probe said: $tc"
t '[ "$tc" = ok ]' "(6) CONNECT host:port -> 200 tunnel, and bytes flow through it"

# ============================================================================
# (7) proxy.sh: start twice -> one instance; status; self-test; stop -> nothing left
# ============================================================================
printf 'x.test 127.0.0.1\nx.test 192.0.2.1\n' >"$T/pin6"
export GITHUB_ROAD_PROXY_PORT="$P6" GITHUB_ROAD_PROXY_PID="$T/pid6" \
       GITHUB_ROAD_PROXY_PIN="$T/pin6" GITHUB_ROAD_PROXY_LOG="$T/log6" \
       GITHUB_ROAD_PROXY_CONNECT_TIMEOUT="$CT" \
       GITHUB_ROAD_PROXY_TEST_HOST="x.test" \
       GITHUB_ROAD_PROXY_TEST_URL="http://x.test:$UP/"
o1="$(sh "$PROXY_SH" start 2>&1)"; rc1=$?
o2="$(sh "$PROXY_SH" start 2>&1)"; rc2=$?
T_FAILHINT="start1: $(printf '%s' "$o1" | tr '\n' '|')  start2: $(printf '%s' "$o2" | tr '\n' '|')"
t '[ "$rc1" = 0 ] && case "$o1" in "started pid="*) true ;; *) false ;; esac' \
  "(7) proxy.sh start comes up and reports started pid=..."
t '[ "$rc2" = 0 ] && case "$o2" in "ok running pid="*) true ;; *) false ;; esac &&
   [ "$(inst_count "$T/pin6")" = 1 ]' \
  "(7b) start twice: reports the live instance, exactly one process exists"
st="$(sh "$PROXY_SH" status 2>&1)"; rcs=$?
T_FAILHINT="$(printf '%s\n' "$st" | sed -n '1,12p' | tr '\n' '|')"
t '[ "$rcs" = 0 ] && printf "%s\n" "$st" | grep -q "^\\[proxy\\] running=yes pid=" &&
   printf "%s\n" "$st" | grep -q "^\\[proxy\\] port-listening=yes addr=127.0.0.1:$P6$" &&
   printf "%s\n" "$st" | grep -q "^\\[pin\\] host=x.test pinned=2" &&
   printf "%s\n" "$st" | grep -q "^\\[pin\\] hosts=1 entries=2 min-entries-per-host=2$"' \
  "(7c) status shows running=yes, the listening port, and >=1 entry per host"
env_out="$(sh "$PROXY_SH" env 2>/dev/null)"
t 'printf "%s\n" "$env_out" | grep -q "^export HTTPS_PROXY=\"http://127.0.0.1:$P6\"$" &&
   printf "%s\n" "$env_out" | grep -q "^export HTTP_PROXY=\"http://127.0.0.1:$P6\"$" &&
   printf "%s\n" "$env_out" | grep -q "^export NO_PROXY=\"localhost,127.0.0.1\"$" &&
   printf "%s\n" "$env_out" | grep -q "git -c http.proxy=http://127.0.0.1:$P6"' \
  "(7d) env prints the export snippet plus the git -c http.proxy one-liner"
sh "$PROXY_SH" test >"$T/selftest.out" 2>&1; rct=$?
sed 's/^/    selftest: /' "$T/selftest.out"
T_FAILHINT="$(grep -c . "$T/selftest.out" 2>/dev/null) lines of self-test output above"
t '[ "$rct" = 0 ] && grep -q "peer-pinned=yes" "$T/selftest.out" &&
   grep -q "test dialed=127.0.0.1" "$T/selftest.out" && grep -q "result=PASS" "$T/selftest.out"' \
  "(7e) proxy.sh test asserts the dialed peer is one of the pinned addresses, and prints it"
sp="$(sh "$PROXY_SH" stop 2>&1)"; rcp=$?
T_FAILHINT="stop said: $(printf '%s' "$sp" | tr '\n' '|') instances=$(inst_count "$T/pin6")"
t '[ "$rcp" = 0 ] && [ ! -e "$T/pid6" ] && [ "$(inst_count "$T/pin6")" = 0 ]' \
  "(7f) stop leaves no process and no pidfile"
st2="$(sh "$PROXY_SH" status 2>&1)"; rcs2=$?
T_FAILHINT="$(printf '%s\n' "$st2" | sed -n '1,4p' | tr '\n' '|')"
t '[ "$rcs2" != 0 ] && printf "%s\n" "$st2" | grep -q "^\\[proxy\\] running=no" &&
   printf "%s\n" "$st2" | grep -q "^\\[proxy\\] port-listening=no"' \
  "(7g) status reflects the stopped state and exits non-zero"
t '[ "$(sh "$PROXY_SH" stop >/dev/null 2>&1; echo $?)" = 0 ]' \
  "(7h) stop when already stopped is not an error"

# ============================================================================
# (8) it refuses to bind a non-loopback address
# ============================================================================
GITHUB_ROAD_PROXY_BIND=0.0.0.0 GITHUB_ROAD_PROXY_PORT="$PR" GITHUB_ROAD_PROXY_PIN="$T/pin" \
    GITHUB_ROAD_PROXY_LOG=- python3 "$PROXY" >"$T/refuse.out" 2>&1
rcb=$?
sed 's/^/    refuse: /' "$T/refuse.out"
T_FAILHINT="exit=$rcb"
t '[ "$rcb" != 0 ] && grep -qi "loopback" "$T/refuse.out" && ! probe_port "$PR"' \
  "(8) BIND=0.0.0.0 is refused (open-relay hazard): non-zero exit, no listener"

# ============================================================================
printf '%s\n' "---- $fails failure(s) ----"
[ "$fails" = 0 ] || exit 1
exit 0

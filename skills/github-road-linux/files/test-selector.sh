#!/bin/sh
# test-selector.sh -- offline regression tests for select-github-ip.sh.
# No network: curl / getent / gh are stubbed from a temp bin dir and driven by a
# fixture table, so ranking is fully reproducible. Run: sh test-selector.sh
set -u
E="${ENGINE:-$(dirname "$0")/select-github-ip.sh}"
DR="${DAEMON:-$(dirname "$0")/github-road-daemon.sh}"
T=$(mktemp -d) || exit 1
S=$T/s                        # per-case: pin/log/candidates/state/gitres/home live here
H=h1.example
NOW=$(date +%s)
fails=0
mkdir -p "$T/bin" "$T/fx/ctr"
printf '%s\n' '#!/bin/sh' 'exit 0' >"$T/bin/gh"   # nothing may reach the network
chmod +x "$T/bin/gh"

# --- stubs ------------------------------------------------------------------
# table lines:  probe <host> <ip> <ok-pattern> <ctype> <size> <time>...
#               (y = genuine reply, anything else = 503; the Nth probe call uses
#                the Nth time, or the last one if the pattern runs out)
#               git <host> <ip> <pattern>   y=x-git+pkt-line, b=pkt-line but
#               text/plain (the content-type gate), other = stub "OK"
#               rc  <host> <ip> <exit>    curl exit status for the SERVICE probe of
#               that address (28 = "consumed --max-time"), 0 when the row is absent
#               grc <host> <ip> <exit>    same for the GIT-endpoint probe
# Every DISCOVERY-tier call (DoH, api.github.com/meta, local DNS) also appends its
# tier name to $STUB/fresh, so a test can assert "no discovery tier was asked at
# all" instead of just "the answer was not used". The stub still answers as before
# when no rc/grc row exists, so the older cases are unaffected.
cat >"$T/bin/curl" <<'EOS'
#!/bin/sh
url=; w=; res=
while [ $# -gt 0 ]; do
    case $1 in
        -w) w=$2; shift 2 ;;
        --resolve) res=$2; shift 2 ;;
        -H|-o|-D|--connect-timeout|--max-time|--noproxy) shift 2 ;;
        -*) shift ;;
        *) url=$1; shift ;;
    esac
done
case $url in
    *resolve?name*) printf 'doh\n' >>"$STUB/fresh"; [ -f "$STUB/doh.json" ] && cat "$STUB/doh.json"; exit 0 ;;
    */meta*)        printf 'meta\n' >>"$STUB/fresh"; [ -f "$STUB/meta.json" ] && cat "$STUB/meta.json"; exit 0 ;;
esac
h=${res%%:*}; ip=${res##*:}
erc() { awk -v h="$h" -v i="$ip" -v k="$1" '$1==k&&$2==h&&$3==i{print $4;exit}' "$STUB/table"; }
bump() { c="$STUB/ctr/$1.$h.$ip"; n=0; [ -f "$c" ] && n=$(cat "$c"); n=$((n + 1)); echo "$n" >"$c"; }
case $url in
    *info/refs*)
        bump g
        pat=$(awk -v h="$h" -v i="$ip" '$1=="git"&&$2==h&&$3==i{print $4;exit}' "$STUB/table")
        k=$(printf '%s' "$pat" | cut -c"$n"); case $k in y|b) ;; *) k=t ;; esac
        case $k in
            y) printf 'HTTP/1.1 200 OK\ncontent-type: application/x-git-upload-pack-advertisement\n\n001e# service=git-upload-pack\n0009\n0000\n' ;;
            b) printf 'HTTP/1.1 200 OK\ncontent-type: text/plain\n\n001e# service=git-upload-pack\n0000\n' ;;
            *) printf 'HTTP/1.1 200 OK\ncontent-type: text/plain\n\nOK\n' ;;
        esac
        c=$(erc grc); exit "${c:-0}" ;;
esac
bump p
line=$(awk -v h="$h" -v i="$ip" '$1=="probe"&&$2==h&&$3==i{s="";for(f=4;f<=NF;f++)s=s $f " ";print s;exit}' "$STUB/table")
set -- $line
if [ $# -ge 3 ]; then pat=$1; ctype=$2; size=$3; shift 3; else pat=n; ctype=text/plain; size=2; set --; fi
k=$(printf '%s' "$pat" | cut -c"$n"); code=503; [ "$k" = y ] && code=200
i=1; t=9.999
for v in "$@"; do [ "$i" = "$n" ] && t=$v; i=$((i + 1)); done
[ "$t" = 9.999 ] && [ $# -gt 0 ] && eval "t=\${$#}"
printf '%s\n' "$w" | sed -e "s|%{http_code}|$code|" -e "s|%{content_type}|$ctype|" \
    -e "s|%{size_download}|$size|" -e "s|%{time_total}|$t|"
c=$(erc rc); exit "${c:-0}"
EOS
cat >"$T/bin/getent" <<'EOS'
#!/bin/sh
[ -f "$STUB/getent.txt" ] || exit 2
printf 'dns\n' >>"$STUB/fresh"
awk -v h="$2" '$1==h{for(f=2;f<=NF;f++)print $f "  - ADDR"}' "$STUB/getent.txt"
EOS
chmod +x "$T/bin/curl" "$T/bin/getent"

# --- case scaffolding -------------------------------------------------------
newcase() { rm -rf "$S"; mkdir -p "$S" "$S/home" "$T/fx/ctr"; rm -f "$T/fx/ctr"/*; : >"$T/fx/table"; rm -f "$T/fx/"*.json "$T/fx/getent.txt" "$T/fx/fresh"; REQ=$H; RENV=; }
# run [args...] -- the args go to the engine, so a case can select --revalidate.
run() {
    env -i PATH="$T/bin:/bin:/usr/bin" HOME="$S/home" STUB="$T/fx" TMPDIR="$T" \
        GITHUB_ROAD_PIN="$S/pin" GITHUB_ROAD_LOG="$S/log" GITHUB_ROAD_HOST_STATE="$S/state" \
        GITHUB_ROAD_CANDIDATES_FILE="$S/cand" GITHUB_ROAD_GIT_RESOLVE_LIST="$S/gitres" \
        GITHUB_ROAD_HOSTS="$H" GITHUB_ROAD_REQUIRED_HOSTS="$REQ" $RENV \
        bash "$E" "$@" >"$S/out" 2>"$S/err"
    RC=$?
}
p() { printf 'probe %s %s %s text/html 500 %s\n' "$H" "$1" "$2" "$3" >>"$T/fx/table"; }
g() { printf 'git %s %s %s\n' "$H" "$1" "$2" >>"$T/fx/table"; }
px() { printf 'rc %s %s %s\n' "$H" "$1" "$2" >>"$T/fx/table"; }    # <ip> <curl exit for its service probe>
gx() { printf 'grc %s %s %s\n' "$H" "$1" "$2" >>"$T/fx/table"; }   # <ip> <curl exit for its git probe>
l() { for x in "$@"; do printf '%s %s %s\n' "$H" "$x" "$NOW" >>"$S/cand"; done; }   # learned-tier candidate
lc() { printf '%s %s %s\n' "$H" "$1" "$2" >>"$S/cand"; }                           # <ip> <last_ok>
pin1() { awk -v h="$H" '$1==h && $2 ~ /^[0-9.]+$/{print $2; exit}' "$S/pin" 2>/dev/null; }
pinl() { awk -v h="$H" '$1==h && $2 ~ /^[0-9.]+$/{printf "%s ", $2}' "$S/pin" 2>/dev/null; }
pinn() { awk -v h="$H" '$1==h && $2 ~ /^[0-9.]+$/{c++} END{print c+0}' "$S/pin" 2>/dev/null; }
has() { grep -qF -- "$1" "$S/out"; }   # -F: the probes print IPs, regex metacharacters would lie
haslog() { grep -qF -- "$1" "$S/log"; }
hasre() { grep -qE -- "$1" "$S/log"; }         # -E: for "revalidate: run wall Ns" style lines
logcount() { grep -cE -- "$1" "$S/log" 2>/dev/null || true; }
# the probe/git counters are named "<kind>.<host>.<ip>", so strip the directory and
# the "p.<host>." prefix -- NOT ${f##*.}, which would stop at the last dot of the IP.
probed() { for f in "$T/fx/ctr"/p.*; do [ -e "$f" ] || continue; b="${f##*/}"; printf '%s\n' "${b#p.$H.}"; done | sort | tr '\n' ' '; }
fresh_tiers() { [ -f "$T/fx/fresh" ] || return 0; sort -u "$T/fx/fresh" | tr '\n' ' '; }
fresh_has() { grep -qx -- "$1" "$T/fx/fresh" 2>/dev/null; }
t() { if eval "$1"; then echo "PASS $2"; else
    echo "FAIL $2"; fails=$((fails + 1))
    echo "--- engine stdout:"; tail -n 20 "$S/out" | sed 's/^/    /'
    echo "--- pin:"; sed 's/^/    /' "$S/pin" 2>/dev/null
    echo "--- log:"; tail -n 25 "$S/log" 2>/dev/null | sed 's/^/    /'
fi; }

# (a) 4/5 successes outrank a faster 1/5, and a 1/5 address is only a backup
newcase; l 10.0.0.1 10.0.0.4
p 10.0.0.1 ynnnn 0.01
p 10.0.0.4 yyyyyn 2.0 2.0 2.0 2.0 2.0
run
t '[ "$(pinl)" = "10.0.0.4 10.0.0.1 " ] && [ "$RC" = 0 ]' "(a) ok-count primary: 4/5 slow beats 1/5 fast; 1/5 only as backup"

# (b) median, not mean: a consistent 0.5s beats a 0.1s cluster hiding 9.9s
# (d) exactly PIN_COUNT=3 addresses, best first, a healthy 4th left out
newcase; l 10.0.0.2 10.0.0.3 10.0.0.4 10.0.0.5
p 10.0.0.2 yyyyy 0.1 0.1 0.1 0.1 9.9
p 10.0.0.3 yyyyy 0.5 0.5 0.5 0.5 0.5
p 10.0.0.4 yyyy 1.0 1.0 1.0 1.0
p 10.0.0.5 yyyy 0.2 0.2 0.2 0.2
run
t '[ "$(pin1)" = 10.0.0.2 ]' "(b) ranking uses the median (a mean would pick 10.0.0.3)"
t '[ "$(pinl)" = "10.0.0.2 10.0.0.3 10.0.0.5 " ] && [ "$(pinn)" = 3 ]' "(d) PIN_COUNT=3 written best-first, 4th eligible address left out"

# (c) MIN_OK: everything at 1/5 keeps the previous pins, and first-stale is the
# real outage time, not a re-stamped "now"
newcase; l 10.0.0.1 10.0.0.2
printf '%s %s\n' "$H" 10.9.9.9 >"$S/pin"
printf '%s.first_stale=%s\n' "$H" "$((NOW - 86400))" >"$S/state"
p 10.0.0.1 ynnnn 0.05
p 10.0.0.2 nnynn 0.05
run
t '[ "$RC" = 1 ] && [ "$(pinl)" = "10.9.9.9 " ] && has "age 24h"' "(c) nothing reached MIN_OK -> old pins kept, exit 1, real outage age"

# (c2) stale pins expire after STALE_TTL_DAYS instead of lingering forever
newcase
printf '%s %s\n' "$H" 10.9.9.9 >"$S/pin"
printf '%s.first_stale=%s\n' "$H" "$((NOW - 8 * 86400))" >"$S/state"
l 10.0.0.1; p 10.0.0.1 ynnnn 0.05
run
t '[ "$RC" = 1 ] && [ -z "$(pinl)" ] && has "STALE_TTL_DAYS"' "(c2) stale pins dropped once the TTL passes"

# (e) hysteresis: an equally-good current pin stays first (no flip-flop)
newcase; l 10.0.0.1 10.0.0.9
printf '%s %s\n' "$H" 10.0.0.9 >"$S/pin"
p 10.0.0.1 yyyyy 0.5 0.5 0.5 0.5 0.5
p 10.0.0.9 yyyyy 0.5 0.5 0.5 0.5 0.5
run
t '[ "$(pinl)" = "10.0.0.9 10.0.0.1 " ]' "(e) incumbent stays first on an equal result"

# (f) strict validation: bad octets, short addresses and non-A DoH records are
# never probed; the real A record from the same reply is
newcase
printf '%s %s %s\n' "$H" 999.1.1.1 "$NOW" >>"$S/cand"
printf '%s %s %s\n' "$H" 1.2.3 "$NOW" >>"$S/cand"
printf '%s\n' '{"Status":0,"Answer":[{"name":"h","Type":5,"data":"cdn.example.net"},{"name":"h","Type":1,"data":"10.0.0.5"},{"name":"h","Type":28,"data":"2000::1"}],"Additional":[{"name":"h","Type":1,"TTL":0,"data":"9.9.9.9"}]}' >"$T/fx/doh.json"
printf '%s\n' "$H 10.0.0.7" >"$T/fx/getent.txt"
p 10.0.0.5 yyyyy 0.4 0.4 0.4 0.4 0.4
run
t 'has "10.0.0.5" && ! has "999.1.1.1" && ! has "1.2.3 " && ! has "9.9.9.9" && ! has "2000::1" && ! has "cdn.example.net"' "(f) 999.1.1.1 / 1.2.3 / CNAME / AAAA / Additional rejected"

# (g) give-up policy: 10 all-failed rounds pauses the host, logged once
newcase
printf '%s.fail_rounds=9\n' "$H" >"$S/state"
run; run; run
t '[ "$(grep -c -e "giveup $H" -e "skip $H" "$S/log")" = 1 ] && ! has "served x0/5" && has "not probed this run"' "(g) paused after 10 all-failed rounds, the pause is logged once"

# (h) GITHUB_ROAD_GIT_RESOLVE=0 must not touch git config at all
newcase; l 10.0.0.2; p 10.0.0.2 yyyyy 0.5 0.5 0.5 0.5 0.5
RENV=GITHUB_ROAD_GIT_RESOLVE=0
run
t '[ ! -e "$S/gitres" ] && [ -z "$(HOME=$S/home git config --global --get-all http.curloptResolve 2>/dev/null)" ]' "(h) GIT_RESOLVE=0: no git config write, no list file"

# (h2) on by default: the entry and the undo list are written (git >= 2.37)
newcase; l 10.0.0.2; p 10.0.0.2 yyyyy 0.5 0.5 0.5 0.5 0.5
run
t 'grep -q "http.curloptResolve" "$S/out" && grep -q "$H:443:10.0.0.2" "$S/gitres" && HOME=$S/home git config --global --get-all http.curloptResolve 2>/dev/null | grep -qx "$H:443:10.0.0.2"' "(h2) git curloptResolve entry + undo list written"

# (i) git host: the reply must be served as application/x-git*, and a real git
# edge outranks faster web-only addresses
newcase; l 10.0.0.6 10.0.0.7 10.0.0.8
RENV=GITHUB_ROAD_GIT_HOSTS=$H
p 10.0.0.6 yyyyy 0.1 0.1 0.1 0.1 0.1
p 10.0.0.7 yyyyyn 0.9 0.9 0.9 0.9 0.9
p 10.0.0.8 yyyyy 0.1 0.1 0.1 0.1 0.1
g 10.0.0.6 nnn
g 10.0.0.7 yyy
g 10.0.0.8 bbb
run
t '[ "$(pin1)" = 10.0.0.7 ] && has "reachable IP(s) demoted"' "(i) x-git content-type enforced, web-only IPs demoted behind the git edge"

# (1+2) a full learned pool no longer starves the fresh tiers: the address GitHub
# publishes itself is still probed, and the CIDRs are expanded correctly
newcase
i=1; while [ $i -le 12 ]; do printf '%s %s %s\n' "$H" "10.77.0.$i" "$NOW" >>"$S/cand"; i=$((i + 1)); done
printf '%s\n' '{"web":["10.20.30.0/30"],"git":["10.0.0.5/32"],"api":["10.0.0.9/32"]}' >"$T/fx/meta.json"
p 10.0.0.5 yyyyy 0.6 0.6 0.6 0.6 0.6
run
t 'has "10.20.30.1" && has "10.0.0.5" && [ "$(pinl)" = "10.0.0.5 " ]' "(1+2) learned pool cannot evict the /meta tier; /32 and /30 expanded"

# ---------------------------------------------------------------------------
# --revalidate: the cheap pass. What makes it cheap is the CANDIDATE SET, so the
# assertions are about exactly two things: which addresses were probed (from the
# stub's per-address counters) and which tiers were asked at all (from the stub's
# $STUB/fresh log). Everything else -- ranking, pin format, exit codes -- is the
# same code as the cases above.
# ---------------------------------------------------------------------------

# (R1) the cheap pass probes ONLY the pin-file set + at most REVALIDATE_EXTRA(4)
# alternates, newest-verified first (10.0.0.6 is the oldest of five pool entries
# and must not be probed), and does not touch DoH / /meta / local DNS even though
# all three tiers would have answered with usable-looking addresses.
newcase
printf '%s %s\n' "$H" 10.0.0.1 >"$S/pin"
lc 10.0.0.1 "$((NOW - 100))"
lc 10.0.0.2 "$((NOW - 20))"; lc 10.0.0.3 "$((NOW - 30))"
lc 10.0.0.4 "$((NOW - 40))"; lc 10.0.0.5 "$((NOW - 50))"
lc 10.0.0.6 "$((NOW - 60))"                       # oldest -> beyond the cap
printf '%s\n' "$H 10.0.0.7" >"$T/fx/getent.txt"   # a fresh DNS answer exists...
printf '%s\n' '{"Status":0,"Answer":[{"name":"h","Type":1,"data":"10.0.0.8"}]}' >"$T/fx/doh.json"
printf '%s\n' '{"web":["10.20.30.0/30"]}' >"$T/fx/meta.json"
for x in 1 2 3 4 5 7 8; do p "10.0.0.$x" yyyyy 0.4 0.4 0.4 0.4 0.4; done
run --revalidate
t '[ "$(probed)" = "10.0.0.1 10.0.0.2 10.0.0.3 10.0.0.4 10.0.0.5 " ]' \
  "(R1) --revalidate probes only the pin-file address + the 4 newest pool alternates (10.0.0.6, oldest, excluded)"
t '[ -z "$(fresh_tiers)" ] && ! has "10.0.0.7" && ! has "10.0.0.8" && ! has "10.20.30.1"' \
  "(R1b) no DoH, no api.github.com/meta, no local DNS call at all in the cheap pass"
t '[ "$RC" = 0 ] && has "revalidate: 5 candidates (1 current pins + 4 alternates"' \
  "(R1c) the cheap pass states its own candidate split"
t 'haslog "revalidate: candidates = 1 addresses currently in the pin file + 4 learned-pool alternates" && hasre "revalidate: run wall [0-9]+s \\(candidates probed: 5,"' \
  "(R1d) the log line is prefixed 'revalidate:' and carries the candidate count + wall time"

# (R2) all current pins are dead, one alternate answers -> the alternate becomes
# the top pin, the dead ones are not kept as backups (0/5 is dead, not a backup).
newcase
printf '%s %s\n' "$H" 10.0.0.1 >"$S/pin"
printf '%s %s\n' "$H" 10.0.0.2 >>"$S/pin"
lc 10.0.0.1 "$((NOW - 10))"; lc 10.0.0.2 "$((NOW - 20))"; lc 10.0.0.3 "$((NOW - 30))"
p 10.0.0.1 nnnnn 9.9
p 10.0.0.2 nnnnn 9.9
p 10.0.0.3 yyyyy 0.4 0.4 0.4 0.4 0.4
run --revalidate
t '[ "$(pin1)" = 10.0.0.3 ] && [ "$(pinl)" = "10.0.0.3 " ] && [ "$RC" = 0 ] && ! haslog "stale-begin"' \
  "(R2) dead pins replaced by the passing alternate, no stale marker, exit 0"

# (R3) nothing usable for a REQUIRED host -> escalate, and the full tiers really
# do run next (10.0.0.7 only exists in the local-DNS tier, so it can only appear
# if a full pass actually happened). Same process: exactly one 'start' per pass and
# the cheap pass probed exactly the 1 address it was given.
newcase
printf '%s %s\n' "$H" 10.0.0.1 >"$S/pin"
lc 10.0.0.1 "$((NOW - 10))"
printf '%s 10.0.0.7\n' "$H" >"$T/fx/getent.txt"
p 10.0.0.1 nnnnn 9.9
p 10.0.0.7 yyyyy 0.4 0.4 0.4 0.4 0.4
run --revalidate
t 'haslog "escalate: revalidation exhausted for $H" && has "escalate: $H revalidation exhausted"' \
  "(R3) a required host left unverified logs 'escalate: revalidation exhausted for <host>'"
t 'has "10.0.0.7" && fresh_has dns && [ "$(pinl)" = "10.0.0.7 " ] && [ "$RC" = 0 ]' \
  "(R3b) the escalated full pass runs in the same process and its tiers are observable (found 10.0.0.7 via the local-DNS tier)"
t '[ "$(logcount "select-github-ip start")" = 2 ] && hasre "revalidate: run wall [0-9]+s \\(candidates probed: 1," && [ "$(logcount "revalidate: run wall")" = 1 ] && [ "$(logcount "run wall")" = 2 ]' \
  "(R3c) two passes in one process: the cheap one probed 1 candidate, the full one logged an unprefixed run wall (2 total, 1 prefixed)"

# (R4) escalation cannot rescue it either -> still exit 1, old pins kept as stale.
newcase
printf '%s %s\n' "$H" 10.0.0.1 >"$S/pin"
lc 10.0.0.1 "$((NOW - 10))"
printf '%s 10.0.0.7\n' "$H" >"$T/fx/getent.txt"
p 10.0.0.1 nnnnn 9.9
p 10.0.0.7 nnynn 0.1                              # 1/5, below MIN_OK=2
run --revalidate
t 'haslog "escalate: revalidation exhausted for $H" && has "10.0.0.7" && [ "$RC" = 1 ] && [ "$(pinl)" = "10.0.0.1 " ] && has "required host ended this run without a usable pin"' \
  "(R4) still nothing usable after the full pass -> exit 1, previous pins kept stale"

# (R5) the daemon's two cadences. The selector is replaced by a stub that records
# its own argv, so this proves the ALTERNATION only: ticks 1..7 must be six
# --revalidate calls and exactly one full call (tick 6). No network, no probes.
ds=$T/daemon; mkdir -p "$ds"
cat >"$T/argstub.sh" <<'EOS'
#!/bin/sh
printf '%s\n' "${1:-FULL}" >>"$ARGV_LOG"
exit 0
EOS
chmod 755 "$T/argstub.sh"
: >"$ds/argv"
GITHUB_ROAD_SELECT="$T/argstub.sh" GITHUB_ROAD_LOG="$ds/log" \
    GITHUB_ROAD_DAEMON_LOCK="$ds/lock" GITHUB_ROAD_INTERVAL=1 GITHUB_ROAD_JITTER_PCT=0 \
    ARGV_LOG="$ds/argv" bash "$DR" &
dpid=$!
# Poll for the 7th tick. The deadline is generous (60 s for what needs ~8 s at
# INTERVAL=1) on purpose: this suite runs while this box's real daemon is also
# probing 97 candidates with 8 concurrent curls, and a slow poll tick here must not
# be mistaken for the daemon skipping a tick. The loop exits as soon as the 7th
# line exists, so a healthy run pays nothing for the headroom.
n=0
while [ "$n" -lt 240 ] && [ "$(wc -l <"$ds/argv")" -lt 7 ]; do
    sleep 0.25; n=$((n + 1))
done
kill -TERM "$dpid" 2>/dev/null; wait "$dpid" 2>/dev/null
dseq() { head -n 7 "$ds/argv" | tr '\n' ' '; }
dhas() { grep -qF -- "$1" "$ds/log"; }
# On failure the shared $OUT/$PIN/$LOG belong to the PREVIOUS case (the daemon does
# not touch them), so print the daemon's own evidence here or the report is useless.
[ "$(dseq)" = "--revalidate --revalidate --revalidate --revalidate --revalidate FULL --revalidate " ] || \
    { printf '    --- daemon argv (%s): ' "$(wc -l <"$ds/argv")"; cat "$ds/argv"; printf '    --- daemon log:\n'; sed 's/^/    /' "$ds/log"; }
t '[ "$(dseq)" = "--revalidate --revalidate --revalidate --revalidate --revalidate FULL --revalidate " ]' \
  "(R5) daemon: ticks 1..7 = six --revalidate and one full selection (FULL_EVERY=6)"
t 'dhas "tick=6 kind=full" && dhas "tick=1 kind=revalidate"' \
  "(R5b) each tick logs which mode it ran"
t 'dhas "tick=1 done kind=revalidate rc=0" && dhas "full-round-cadence 6s(nominal)"' \
  "(R5c) a second heartbeat after each run (so status.sh's 2x-interval liveness test stays honest) + the full-round cadence is exposed"

# ---------------------------------------------------------------------------
# Probe completeness. The engine used to judge a sample purely on the fields curl
# prints, and a transfer cut off by --max-time still prints 200 + a real
# content-type + a partial body at time_total == the budget (measured in this
# box's log: "best 5/5, median 10.002s" with MAX_TIME=10 at 16:17, and the same
# shape at median 10.001s at 16:41). So these cases vary ONLY the stub's exit
# status; every other fixture is byte-identical, which is what makes them
# discriminating.
# ---------------------------------------------------------------------------

# (T1) a genuine-looking reply whose transfer curl could not finish (exit 28 = the
# budget) is not a success: ok=0, nothing pinned, required host -> exit 1.
# (T3) and the log says WHY: "answered but consumed the full time budget", not
# "nothing answered".
newcase
l 10.0.0.1
p 10.0.0.1 yyyyy 10.001 10.001 10.001 10.001 10.001
px 10.0.0.1 28
run
t '[ "$(pinn)" = 0 ] && [ "$RC" = 1 ] && has "10.0.0.1 -> served x0/5"' \
  "(T1) 200 + right content-type + 500 B body, but curl exit 28 -> ok=0, nothing pinned, exit 1"
t 'haslog "note $H: 1 candidate(s) answered but consumed the full time budget" && has "sample(s) answered but were cut off by the time budget"' \
  "(T3) the rejection is reported as 'consumed the full time budget' (a distinct line, budgets named)"

# (T2) the control: byte-identical reply with curl exit 0 -> counted, and pinned.
newcase
l 10.0.0.1
p 10.0.0.1 yyyyy 10.001 10.001 10.001 10.001 10.001
run
t '[ "$(pinl)" = "10.0.0.1 " ] && [ "$RC" = 0 ] && ! haslog "consumed the full time budget"' \
  "(T2) same fields with curl exit 0 -> counted and pinned (so T1 is about the exit status, not the fields)"

# (T4) the documented opt-out restores the lenient rule.
newcase
l 10.0.0.1
p 10.0.0.1 yyyyy 10.001 10.001 10.001 10.001 10.001
px 10.0.0.1 28
RENV=GITHUB_ROAD_REQUIRE_COMPLETE_TRANSFER=0
run
t '[ "$(pinl)" = "10.0.0.1 " ] && [ "$RC" = 0 ] && ! haslog "consumed the full time budget"' \
  "(T4) GITHUB_ROAD_REQUIRE_COMPLETE_TRANSFER=0 restores the old lenient behaviour"

# (T5) the same rule on the git endpoint: a real pkt-line advertisement whose
# transfer stalled is NOT a git edge, so the address is demoted like a web-only
# one -- and the note says it was the budget, not the answer.
newcase
l 10.0.0.6 10.0.0.7
RENV=GITHUB_ROAD_GIT_HOSTS=$H
p 10.0.0.6 yyyyy 0.1 0.1 0.1 0.1 0.1
p 10.0.0.7 yyyyy 0.1 0.1 0.1 0.1 0.1
g 10.0.0.7 yyy
gx 10.0.0.7 28
run
t 'has "10.0.0.7 -> served x5/5 (median 0.100s) git x0/3" && has "none of the 2 reachable IP(s) serves the git protocol" && haslog "note $H: 1 candidate(s) answered but consumed the full time budget"' \
  "(T5) git advertisement cut off by GIT_MAX_TIME -> gitok=0 (demoted), with the budget note"

echo "---- $fails failure(s) ----"
[ "$fails" = 0 ] || exit 1
exit 0

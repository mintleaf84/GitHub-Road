#!/bin/sh
# test-selector.sh -- offline regression tests for select-github-ip.sh.
# No network: curl / getent / gh are stubbed from a temp bin dir and driven by a
# fixture table, so ranking is fully reproducible. Run: sh test-selector.sh
set -u
E="${ENGINE:-$(dirname "$0")/select-github-ip.sh}"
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
    *resolve?name*) [ -f "$STUB/doh.json" ] && cat "$STUB/doh.json"; exit 0 ;;
    */meta*)        [ -f "$STUB/meta.json" ] && cat "$STUB/meta.json"; exit 0 ;;
esac
h=${res%%:*}; ip=${res##*:}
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
        esac; exit 0 ;;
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
EOS
cat >"$T/bin/getent" <<'EOS'
#!/bin/sh
[ -f "$STUB/getent.txt" ] || exit 2
awk -v h="$2" '$1==h{for(f=2;f<=NF;f++)print $f "  - ADDR"}' "$STUB/getent.txt"
EOS
chmod +x "$T/bin/curl" "$T/bin/getent"

# --- case scaffolding -------------------------------------------------------
newcase() { rm -rf "$S"; mkdir -p "$S" "$S/home" "$T/fx/ctr"; rm -f "$T/fx/ctr"/*; : >"$T/fx/table"; rm -f "$T/fx/"*.json "$T/fx/getent.txt"; REQ=$H; RENV=; }
run() {
    env -i PATH="$T/bin:/bin:/usr/bin" HOME="$S/home" STUB="$T/fx" TMPDIR="$T" \
        GITHUB_ROAD_PIN="$S/pin" GITHUB_ROAD_LOG="$S/log" GITHUB_ROAD_HOST_STATE="$S/state" \
        GITHUB_ROAD_CANDIDATES_FILE="$S/cand" GITHUB_ROAD_GIT_RESOLVE_LIST="$S/gitres" \
        GITHUB_ROAD_HOSTS="$H" GITHUB_ROAD_REQUIRED_HOSTS="$REQ" $RENV \
        bash "$E" >"$S/out" 2>"$S/err"
    RC=$?
}
p() { printf 'probe %s %s %s text/html 500 %s\n' "$H" "$1" "$2" "$3" >>"$T/fx/table"; }
g() { printf 'git %s %s %s\n' "$H" "$1" "$2" >>"$T/fx/table"; }
l() { for x in "$@"; do printf '%s %s %s\n' "$H" "$x" "$NOW" >>"$S/cand"; done; }   # learned-tier candidate
pin1() { awk -v h="$H" '$1==h && $2 ~ /^[0-9.]+$/{print $2; exit}' "$S/pin" 2>/dev/null; }
pinl() { awk -v h="$H" '$1==h && $2 ~ /^[0-9.]+$/{printf "%s ", $2}' "$S/pin" 2>/dev/null; }
pinn() { awk -v h="$H" '$1==h && $2 ~ /^[0-9.]+$/{c++} END{print c+0}' "$S/pin" 2>/dev/null; }
has() { grep -qF -- "$1" "$S/out"; }   # -F: the probes print IPs, regex metacharacters would lie
t() { if eval "$1"; then echo "PASS $2"; else
    echo "FAIL $2"; fails=$((fails + 1))
    echo "--- engine stdout:"; tail -n 20 "$S/out" | sed 's/^/    /'
    echo "--- pin:"; sed 's/^/    /' "$S/pin" 2>/dev/null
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

echo "---- $fails failure(s) ----"
[ "$fails" = 0 ] || exit 1
exit 0

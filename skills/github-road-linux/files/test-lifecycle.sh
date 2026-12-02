#!/bin/sh
# test-lifecycle.sh -- github-road-linux 的「生命周期/激活」半边的离线测试。
#
#   跑法： sh skills/github-road-linux/files/test-lifecycle.sh      （必须退出 0）
#
# 完全离线：HOME 换成临时目录，crontab/git/curl/getent 用 PATH 上的桩，择优脚本用
# 一个确定性的假脚本（真实 select-github-ip.sh 要联网，属于另一个模块）。
# 所有测试脚本按各自的 shebang 调用（install/uninstall 是 bash，ensure-running/status/ghr 是 sh）。
#
#SRC: 测试里的 GITHUB_ROAD_INTERVAL=30 只是「短到能在几秒内验证、又长到不会在断言中途
#      重跑择优」的测试值。它**不是**真实默认：真实默认只有 github-road-daemon.sh 的 CONFIG
#      一份（那里有 #SRC），7b 节从它读期望值，测试自己也不复制任何默认值。
set -eu

TMPBASE="${TMPDIR:-/tmp/opencode}"
mkdir -p "$TMPBASE"
WORK="$(mktemp -d "$TMPBASE/ghr-lifecycle.XXXXXX")"
HERE="$(cd "$(dirname "$0")" && pwd)"
LOCKDIR=""

pass() { printf 'PASS %s\n' "$1"; }
die() {
    printf 'FAIL %s\n' "$1" >&2
    printf '     workdir 保留以便排查: %s\n' "$WORK" >&2
    KEEP_WORK=1
    exit 1
}

# ---------------------------------------------------------------- 清理与进程统计
our_daemons() { # 只统计「本测试 HOME 下」的 daemon，避免误伤真实机器上在跑的实例
    # 先一次 grep 找出 cmdline 里含这个文件名的 pid，再逐个核对（逐个 /proc 扫描每次都要
    # fork，实测是这里最慢）。判据与 ensure-running.sh 一致：argv[0] 是 shell，且某个 argv
    # 的本名正是本脚本 —— 否则 grep/touch 自己的命令行里也有这个文件名，会被误算。
    for p in $(grep -l -- 'github-road-daemon' /proc/[0-9]*/cmdline 2>/dev/null | cut -d/ -f3); do
        _want="${HOME_REAL_TEST:-}"
        [ -n "$_want" ] || continue
        [ -r "/proc/$p/environ" ] || continue          # grep/touch 可能已经退出了
        tr '\0' '\n' <"/proc/$p/environ" 2>/dev/null | grep -qxF "HOME=$_want" || continue
        args="$(tr '\0' '\n' <"/proc/$p/cmdline" 2>/dev/null)"
        first="$(printf '%s\n' "$args" | sed -n '1p')"
        case "${first##*/}" in bash|sh|dash) ;; *) continue ;; esac
        hit=0
        while IFS= read -r a; do
            if [ "${a##*/}" = "github-road-daemon.sh" ]; then hit=1; fi
        done <<EOA
$args
EOA
        [ "$hit" = 1 ] || continue
        printf '%s\n' "$p"
    done
}
on_exit() {
    for p in $(our_daemons 2>/dev/null || true); do kill -KILL "$p" 2>/dev/null || true; done
    # 兜底：/proc 扫描在进程 exec 的一瞬间可能读不到，再从 lock 里拿一次 pid。
    # 只认本测试的 HOME（$HOME_REAL_TEST），否则脚本早期失败会误杀真机上在跑的 daemon。
    if [ -n "${HOME_REAL_TEST:-}" ]; then
        lp="$(awk 'NR==1{print $1; exit}' "$HOME_REAL_TEST/.hermes/.github-road-daemon.lock" 2>/dev/null)"
        case "${lp:-}" in
            ''|*[!0-9]*) : ;;
            *) if kill -0 "$lp" 2>/dev/null; then kill -KILL "$lp" 2>/dev/null || true; fi ;;
        esac
    fi
    [ "${KEEP_WORK:-0}" = 1 ] || rm -rf "$WORK"
}
trap on_exit EXIT INT TERM

# ---------------------------------------------------------------- 隔离的 HOME
export HOME="$(mktemp -d "$WORK/home.XXXXXX")"
HOME_REAL_TEST="$HOME"
mkdir -p "$HOME/.hermes" "$HOME/.local/bin"
# 调用方环境里可能已经有 LD_PRELOAD（这台节点上跑测试的 shell 就带着旧安装的 libpin.so）。
# 本文件多处断言问的是「hook / gh-road-env.sh 有没有把它设上」，所以测试进程必须从空开始；
# 个别地方另外写了 env -u LD_PRELOAD，是因为那几条的语义就系在这个变量上，要显眼。
unset LD_PRELOAD

export GITHUB_ROAD_PIN="$HOME/.hermes/github-pin"
export GITHUB_ROAD_LOG="$HOME/.hermes/github-road.log"
export GITHUB_ROAD_SELECT="$WORK/fake-select.sh"
export GITHUB_ROAD_INTERVAL=30      #SRC: 见文件头
export CRON_DB="$WORK/cron.db"
export GITCFG="$WORK/gitconfig"
export FAKE_SELECT_COUNT="$WORK/select.count"
export FAKE_SELECT_MARKER="$WORK/select.marker"
RESOLVE_LIST="$HOME/.hermes/github-road-git-resolve.list"

# ---- 桩：crontab（只实现 -l 与 -） ----------------------------------------------
mkdir -p "$WORK/stubbin"
cat >"$WORK/stubbin/crontab" <<'EOS'
#!/bin/sh
DB="${CRON_DB:?}"
if [ "${CRON_L_FAILS:-0}" = 1 ]; then
    printf 'crontab: cannot open user crontab: No such file or directory\n' >&2
    exit 1
fi
case "${1:-}" in
    -l)
        if [ -f "$DB" ]; then cat "$DB"; exit 0; fi
        printf 'no crontab for %s\n' "$(id -un)" >&2
        exit 1 ;;
    -) cat >"$DB"; exit 0 ;;
    *) printf 'stub crontab: unsupported: %s\n' "$*" >&2; exit 2 ;;
esac
EOS
# ---- 桩：git（只实现 config --global --get-all/--add，含 git 的 "-host:port" 清除语义）
cat >"$WORK/stubbin/git" <<'EOS'
#!/bin/sh
CFG="${GITCFG:?}"
if [ "${1:-}" = "config" ]; then
    shift
    while [ "${1:-}" = "--global" ]; do shift; done
    case "${1:-}" in
        --get-all)
            [ -f "$CFG" ] || exit 1
            # git 的语义：值以 "-" 开头 = 移除该 host:port 的所有条目（任何 IP）。
            awk -F'\t' -v k="$2" '$1 == k {
                    if ($2 ~ /^-/) { c = substr($2, 2); for (v in act) if (index(v, c ":") == 1) delete act[v] }
                    else act[$2] = 1
                }
                END { for (v in act) print v }' "$CFG"
            exit 0 ;;
        --add)
            printf '%s\t%s\n' "$2" "$3" >>"$CFG"
            exit 0 ;;
    esac
fi
exit 0
EOS
# ---- 桩：curl/getent —— 本测试不该走网络；真走到了就明确失败（curl 的 6 = 解析不了）
printf '#!/bin/sh\nexit 6\n' >"$WORK/stubbin/curl"
printf '#!/bin/sh\nexit 2\n' >"$WORK/stubbin/getent"
chmod 755 "$WORK/stubbin/crontab" "$WORK/stubbin/git" "$WORK/stubbin/curl" "$WORK/stubbin/getent"
PATH="$WORK/stubbin:$PATH"
export PATH

# ---- 假择优脚本：确定性地写 pin + resolve list（真实脚本也会写这两样） ----------
# 它的 pin/日志语法必须跟真的 select-github-ip.sh 一致，否则 status.sh 的解析器就是在对着
# 一份过时的小语法做测试。对照（今天的真实输出了；行号会漂，认 token 不认行号）：
#   pin 头：  '# managed by github-road-linux; regenerated by select-github-ip.sh'
#            '# format: <hostname> <ip>   -- consumed by libpin.so (LD_PRELOAD, in order)'
#   pin 标记：'# stale since <ts> (age <N>h): no IP reached MIN_OK=<n>, keeping previous pins'
#   日志行：  '<date> <time> <action> <host>: …'
#            action ∈ pick | stale | fail | note | escalate: | revalidate: | wrote | error
#            status.sh 只按「第 3 列 ∈ {pick,stale,fail} + 第 4 列去掉尾随冒号 = host」计数，
#            句子怎么写它不看 —— 所以本文件的断言也只钉 action token 和 host，不钉整句
#            （selector 以后改措辞不会把这里悄悄弄坏）。
#   「usable」而不是「reachable」是语义本身：候选可以答出来，但把整个时间预算用完了，那种
#   不算能用（selector 的 note 行记录的就是它，本轮不 pin 这个地址）。
cat >"$WORK/fake-select.sh" <<'EOS'
#!/bin/sh
# 假 select-github-ip.sh：离线、确定性。写 2 个 IP 的 github.com（有失败转移）、
# 1 个 IP 的 api.github.com（用来测「深度=1」警告）、一条 stale 标记；
# 并按真实脚本的行为登记 git http.curloptResolve + 写 resolve list。
# 带 --revalidate 调用时也写一行模式说明（daemon 大多数 tick 就是这样调它的，日志窗口
# 必须长得像真实日志）；里面的数字只保证形状正确，不是实测值。
[ -f "$FAKE_SELECT_COUNT" ] || : >"$FAKE_SELECT_COUNT"
printf 'x\n' >>"$FAKE_SELECT_COUNT"
[ -n "${FAKE_SELECT_MARKER:-}" ] && printf 'ok\n' >"$FAKE_SELECT_MARKER"
mkdir -p "$(dirname "$GITHUB_ROAD_PIN")"
{
    printf '# managed by github-road-linux; regenerated by fake-select.sh\n'
    printf '# format: <hostname> <ip>   -- consumed by libpin.so (LD_PRELOAD, in order)\n'
    printf 'github.com 10.0.0.1\ngithub.com 10.0.0.2\n'
    printf 'api.github.com 10.0.0.3\n'
    printf '# stale since 2026-12-01 10:42:25 (age 8h): no IP reached MIN_OK=2, keeping previous pins\n'
    printf 'raw.githubusercontent.com 10.0.0.9\n'
} >"$GITHUB_ROAD_PIN"
printf 'github.com:443:10.0.0.1\ngithub.com:443:10.0.0.2\n' >"${GITHUB_ROAD_RESOLVE_LIST:-$HOME/.hermes/github-road-git-resolve.list}"
# 按真实脚本的格式写日志（"<date> <time> <action> <host> …"），status.sh 的按主机计数要能解析
l() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$GITHUB_ROAD_LOG"; }
l "select-github-ip start (pid $$)"
if [ "${1:-}" = "--revalidate" ]; then
    l "revalidate: candidates = 2 addresses currently in the pin file + 2 learned-pool alternates (cap GITHUB_ROAD_REVALIDATE_EXTRA=4/host); tiers used: pin file + learned pool ONLY -- no api.github.com/meta, no DoH, no local DNS"
fi
# note 行（在 pick 之前，与真实顺序一致）：有候选答出来了但把时间预算用完了 -> 不算 usable。
# status.sh 不计数这一类，section 5 有断言钉住「它不会被当成 pick/fail」。
l "note github.com: 1 candidate(s) answered but consumed the full time budget (curl exit 28; budgets MAX_TIME=10s / GIT_MAX_TIME=20s) -> treated as unusable (GITHUB_ROAD_REQUIRE_COMPLETE_TRANSFER=1)"
l "pick github.com -> 10.0.0.1 10.0.0.2 (best 5/5, median 0.412s, primaries written 2/2 eligible, backups 0)"
l "stale raw.githubusercontent.com: kept previous pins: 10.0.0.9 (stale for 8h)"
l "fail gist.github.com: no usable IP, no previous pins, DNS fallback"
l "wrote pin file $GITHUB_ROAD_PIN (4 entries)"
git config --global --add http.curloptResolve "github.com:443:10.0.0.1"
git config --global --add http.curloptResolve "github.com:443:10.0.0.2"
exit 0
EOS
chmod 755 "$WORK/fake-select.sh"

: >"$FAKE_SELECT_COUNT"

# ---- 小工具 -------------------------------------------------------------------
count_in() { grep -c -- "$1" "$2" 2>/dev/null || true; }   # 不匹配时 grep 返回 1，别让它中断测试
daemon_count() { our_daemons | grep -c . || true; }
assert_daemons() { # $1 = 期望数量；等它**稳定**（并发启动时会有短暂的 0/2）
    #SRC: 本机实测（2026-12-01）：单次读取会假失败——7 次跑里 flake 过 1 次
    #      （"re-exec 后出现了多个 daemon"），保留的日志里其实只有一个 pid。原因是
    #      daemon 自我 re-exec 的那一瞬间 /proc/<pid>/cmdline 会读到空 argv，
    #      daemon_count 因此短暂读到 0/2。单次判定 = 把一次采样当事实（违反
    #      ANTI_OVERFIT_RULES.md：证据要可复现）。改成要求连续 STABLE_READS 次读到
    #      期望值才算通过。
    # dimless: STABLE_READS=3 -> 连续覆盖 2 个采样间隔（2×0.1s），比"读到空 argv"那一次
    #      采样长；MAX_READS=60 是原来 30 的两倍，因为多了「连续」这个条件，窗口要能
    #      容纳一次不稳定的读数再补上 STABLE_READS 次稳定读数（上限 6s，与原来同量级）。
    local want="$1" n=0 streak=0 need=3 max_reads=60
    while [ "$n" -lt "$max_reads" ]; do
        if [ "$(daemon_count)" = "$want" ]; then
            streak=$((streak + 1))
            [ "$streak" -ge "$need" ] && return 0
        else
            streak=0
        fi
        sleep 0.1
        n=$((n + 1))
    done
    return 1
}
wait_for_daemon() { # 扫到 daemon 的 pid 为止（最多 ~3s）；/proc 的读取在进程 exec 的
    # 一瞬间可能读到空 argv（daemon re-exec 时就有这一刻），所以先等一下再判定。
    n=0
    while [ "$n" -lt 30 ]; do
        p="$(our_daemons | head -n 1)"
        if [ -n "$p" ]; then printf '%s\n' "$p"; return 0; fi
        sleep 0.1
        n=$((n + 1))
    done
    return 1
}
wait_dead() {
    n=0
    while [ "$n" -lt 100 ] && kill -0 "$1" 2>/dev/null; do sleep 0.1; n=$((n + 1)); done
    ! kill -0 "$1" 2>/dev/null
}
refresh_pin() { /bin/bash "$GITHUB_ROAD_SELECT" >/dev/null 2>&1; }
MARK='>>> github-road-linux >>>'

# =========================================================================
# 1. 模拟本机真实情况：.bashrc 有 Debian 的 PS1 守卫，且已有一段指向「别的路径」的 hook
# =========================================================================
printf '%s\n' '# ~/.bashrc（测试）' '[ -z "$PS1" ] && return' >"$HOME/.bashrc"
{
    printf '# %s\n' "$MARK"
    printf 'GITHUB_ROAD_HOME="%s/decoy-copy/files"\n' "$WORK"
    printf '# <<< github-road-linux <<<\n'
} >>"$HOME/.bashrc"
# 还有一份「用户自己的」crontab，含空行和注释，必须逐字保留
printf '%s\n' '* * * * * pidof sshd > /dev/null || /etc/init.d/ssh start' '' '# 这条注释必须原样保留' >"$CRON_DB"
cp "$CRON_DB" "$WORK/cron.orig"

bash "$HERE/install.sh" >"$WORK/out1" 2>&1 || die "install.sh 第一次就非 0 退出（见 out1）"
[ "$(count_in "$MARK" "$HOME/.bashrc")" = 1 ] || die "bashrc 里 hook 块数量 != 1"
grep -qF "$WORK/decoy-copy" "$HOME/.bashrc" && die "没有改写指向别的路径的 hook（仍然有 decoy 路径）"
grep -qF "GITHUB_ROAD_HOME=\"$HERE\"" "$HOME/.bashrc" || die "bashrc hook 没指向本次安装目录"
grep -qF "GITHUB_ROAD_HOME=\"$HERE\"" "$HOME/.profile" || die "~/.profile 里没有 hook"
grep -qF "已改写为 $HERE" "$WORK/out1" || die "没有说明把 hook 从别的路径改写过来（要说明改了哪个文件）"
pass "install #1: 按路径判重 + 改写别处的 hook + 同时装 ~/.profile"

# ~/.local/bin/ghr 装好，并且里面写死了本次安装的技能目录
[ -x "$HOME/.local/bin/ghr" ] || die "没有安装 ~/.local/bin/ghr"
grep -qF "GHR_FILES_DEFAULT=\"$HERE\"" "$HOME/.local/bin/ghr" || die "ghr 里没有写死技能目录"
grep -qF "PATH=\"$HOME/.local/bin" "$HOME/.bashrc" || die "bashrc hook 里没有把 ~/.local/bin 加进 PATH"
pass "install #1: 安装 ghr 并带上技能目录；PATH 由 hook 自己判重"

# 真实修复：非交互 bash 因为 PS1 守卫拿不到 shim；source ~/.profile 必须能拿到
#SRC: 这三处探针都必须从「LD_PRELOAD 为空」开始，否则测的是调用方的环境而不是 hook。
#      本机实测（2026-12-03）：跑测试的 shell 本身带着一条 LD_PRELOAD（旧安装留下的
#      libpin.so），于是 [ -n "$LD_PRELOAD" ] 恒真 —— 「非交互 bash 竟然加载了 shim」
#      在 CentOS 节点上是假失败。判据是 hook，不是 inherited 值。
if env -u LD_PRELOAD bash -c '. "$HOME/.bashrc" >/dev/null 2>&1; [ -n "${LD_PRELOAD:-}" ]'; then
    die "非交互 bash 竟然加载了 shim（测试的 PS1 守卫没生效？）"
fi
LP_SH="$(env -u LD_PRELOAD sh -c '. "$HOME/.profile" >/dev/null 2>&1; printf "%s" "${LD_PRELOAD:-}"')"
case "$LP_SH" in
    *libpin.so*) pass "~/.profile 的 hook 在非交互 sh 里也能激活 shim（.bashrc 的守卫挡住了那条路）" ;;
    *) die "source ~/.profile 后 LD_PRELOAD 仍为空" ;;
esac

# gh-road-env.sh：能被最普通的 sh source；.so 不存在时**不**激活（旧版会静默失效）
LP2="$(cd "$HERE" && env -u LD_PRELOAD sh -c '. ./gh-road-env.sh >/dev/null 2>&1; printf "%s" "${LD_PRELOAD:-}"')"
case "$LP2" in
    *libpin.so*) : ;;
    *) die "gh-road-env.sh 在 sh 里（cwd 就是 files/ 的用法）没有激活" ;;
esac
LP3="$(cd "$HERE" && GITHUB_ROAD_SO="$WORK/nope.so" env -u LD_PRELOAD sh -c '. ./gh-road-env.sh 2>/dev/null || printf "rc!=0"; printf "|LD=[%s]" "${LD_PRELOAD:-}"')"
case "$LP3" in
    'rc!=0|LD=[]') : ;;
    *) die "libpin.so 不存在时 gh-road-env.sh 竟然还是激活了（或没报错）: $LP3" ;;
esac
pass "gh-road-env.sh: sh 可 source（不依赖 BASH_SOURCE）；.so 缺失时明确失败且不设 LD_PRELOAD"

# crontab：原有条目逐字保留（含空行），并且先做了备份
crontab -l | sed "/# >>> github-road-linux >>>/,/# <<< github-road-linux <<</d" >"$WORK/cron.after"
cmp -s "$WORK/cron.orig" "$WORK/cron.after" || die "原有 crontab 没有被逐字保留（空行/注释被改了）"
[ "$(crontab -l | grep -c -- "$MARK")" = 1 ] || die "crontab 里的块数量 != 1"
ls "$HOME/.hermes"/crontab.before-* >/dev/null 2>&1 || die "没有生成 crontab 备份"
BK="$(ls "$HOME/.hermes"/crontab.before-* | head -n 1)"
cmp -s "$WORK/cron.orig" "$BK" || die "备份内容和原来的 crontab 不一致"
pass "crontab: 先备份再改，原有条目（含空行）逐字保留"

# 没有 cron 在跑 → 必须是动作（起 daemon），不是只警告
grep -qF '改用常驻 daemon' "$WORK/out1" || die "没有 cron 时没有改用 daemon"
grep -qE 'started pid=|ok running pid=' "$WORK/out1" || die "install.sh 没有报告 daemon 的启动结果"
assert_daemons 1 || die "install 之后 daemon 数量 != 1（实际 $(daemon_count)）"
pass "无 cron -> 拉起常驻 daemon（只有一个实例）"

# =========================================================================
# 2. 幂等：再装一次不重复追加
# =========================================================================
bash "$HERE/install.sh" >"$WORK/out2" 2>&1 || die "install.sh 第二次非 0 退出"
[ "$(count_in "$MARK" "$HOME/.bashrc")" = 1 ] || die "第二次安装后 bashrc 里 hook 块 != 1"
[ "$(count_in "$MARK" "$HOME/.profile")" = 1 ] || die "第二次安装后 profile 里 hook 块 != 1"
[ "$(count_in 'GITHUB_ROAD_HOME=' "$HOME/.bashrc")" = 1 ] || die "bashrc 里 GITHUB_ROAD_HOME 行 != 1"
[ "$(crontab -l | grep -c -- "$MARK")" = 1 ] || die "第二次安装后 crontab 里的块 != 1"
grep -qF '未改动' "$WORK/out2" || die "第二次安装没有说明「未改动」"
assert_daemons 1 || die "第二次安装后 daemon 数量 != 1"
pass "install 两次 = 幂等（shell hook / crontab / daemon 都不重复）"

# =========================================================================
# 3. crontab -l 失败时绝不能把用户的 crontab 换掉
# =========================================================================
cp "$CRON_DB" "$WORK/cron.before-fail"
CRON_L_FAILS=1 bash "$HERE/install.sh" >"$WORK/out3" 2>&1 && die "crontab -l 失败时 install 应该非 0 退出"
cmp -s "$WORK/cron.before-fail" "$CRON_DB" || die "crontab -l 失败却改动了 crontab"
grep -qiF '不动 crontab' "$WORK/out3" || die "没有说明「因为读取失败所以不动 crontab」"
pass "crontab -l 失败 -> 拒绝替换（原 crontab 一字未改）+ 非 0 退出"

# =========================================================================
# 4. ensure-running.sh：已在跑 / 死 pid + stale lock 复活 / 并发只有一个
# =========================================================================
sh "$HERE/ensure-running.sh" >"$WORK/er1" 2>/dev/null || die "ensure-running 对已存在的 daemon 返回非 0"
grep -q '^ok running pid=' "$WORK/er1" || die "ensure-running 没有报告 ok running pid="
grep -q 'interval=' "$WORK/er1" || die "ensure-running 没有报告 interval"
pass "ensure-running: 已在跑时只报告（ok running pid=… interval=…）"

p="$(wait_for_daemon)" || die "找不到本测试的 daemon"
kill -TERM "$p"
wait_dead "$p" || die "daemon 收到 TERM 后没退出"
grep -qF "[daemon] stopped (pid $p" "$GITHUB_ROAD_LOG" || die "TERM 时没有写 [daemon] stopped 记录"
grep -qF "[daemon] alive pid=" "$GITHUB_ROAD_LOG" || die "日志里没有 heartbeat"
# 本机实测的坏状态：lock 里留着一个已死的 pid（14063）。要能识别并复活。
printf '%s 30 %s\n' "$p" "$HERE/github-road-daemon.sh" >"$HOME/.hermes/.github-road-daemon.lock"
sh "$HERE/ensure-running.sh" >"$WORK/er2" 2>/dev/null || die "死 pid + stale lock 时 ensure-running 失败"
grep -q '^started pid=' "$WORK/er2" || die "死 pid + stale lock 时没有重新拉起（没报告 started pid=）"
newp="$(sed -n 's/^started pid=\([0-9]*\).*/\1/p' "$WORK/er2")"
[ -n "$newp" ] && [ "$newp" != "$p" ] || die "新 daemon 的 pid 不对"
kill -0 "$newp" || die "报告 started 的 pid 其实没活着"
assert_daemons 1 || die "复活之后 daemon 数量 != 1"
pass "ensure-running: 死 pid + stale lock -> 复活（并写 stopped/alive 记录）"

sh "$HERE/ensure-running.sh" >"$WORK/er3a" 2>/dev/null &
sh "$HERE/ensure-running.sh" >"$WORK/er3b" 2>/dev/null &
wait
assert_daemons 1 || die "并发两次 ensure-running 之后有 $(daemon_count) 个 daemon（应为 1）"
pass "两次并发 ensure-running 仍然只有一个 daemon"

# =========================================================================
# 4b. 改了 daemon 脚本 -> 自动 re-exec（本机没有 systemd，没有 restart 语义）
# =========================================================================
p="$(wait_for_daemon)" || die "这里应该有一个在跑的 daemon"
kill -TERM "$p"; wait_dead "$p" || die "daemon 没退出"
printf '' >"$HOME/.hermes/.github-road-daemon.lock"
GITHUB_ROAD_INTERVAL=2 sh "$HERE/ensure-running.sh" >/dev/null 2>&1 || die "起短周期 daemon 失败"
p2="$(wait_for_daemon)" || die "短周期 daemon 没起来"
# 只动 mtime、不改内容：下一轮必须换掉旧代码（exec 替换进程，pid 不变）
touch "$HERE/github-road-daemon.sh"
n=0
while [ "$n" -lt 40 ] && ! grep -qF '[daemon] re-exec' "$GITHUB_ROAD_LOG"; do sleep 0.25; n=$((n + 1)); done
grep -qF '[daemon] re-exec' "$GITHUB_ROAD_LOG" || die "改了脚本后没有 re-exec"
p3="$(wait_for_daemon)" || die "re-exec 之后扫不到 daemon"
[ "$p3" = "$p2" ] || die "re-exec 之后 pid 变了（应是 exec 原地替换）"
assert_daemons 1 || die "re-exec 后出现了多个 daemon"
pass "daemon: 脚本被修改后自动 re-exec（同一个 pid，不换实例），仍然只有一个实例"

# 恢复到后面的 status 测试要用的正常周期
p2="$(wait_for_daemon)" || die "这里应该有一个在跑的 daemon"
kill -TERM "$p2"; wait_dead "$p2" || die "daemon 没退出"
printf '' >"$HOME/.hermes/.github-road-daemon.lock"
sh "$HERE/ensure-running.sh" >/dev/null 2>&1 || die "按默认测试周期重启 daemon 失败"
refresh_pin

# =========================================================================
# 5. status.sh
# =========================================================================
refresh_pin
sh "$HERE/status.sh" >"$WORK/st_ok" 2>&1 || die "健康状态下 status.sh 非 0 退出（见 st_ok）"
grep -qF '[scheduler] OK daemon pid=' "$WORK/st_ok" || die "status 没有报告 daemon pid"
grep -qF '[daemon] alive pid=' "$WORK/st_ok" || die "status 没有引用最后一次 heartbeat"
grep -qF '[pin] host=github.com entries=2' "$WORK/st_ok" || die "status 没有按主机统计条目数"
grep -qF '只有 1 个 IP' "$WORK/st_ok" || die "status 没有对 depth=1 报警"
# 只钉 status.sh 的标记前缀 + host，不钉整句（pin 里那句 stale 标记怎么写都行，
# status.sh 认的是 '# stale since' 这个前缀，见它的 awk）。
grep -qF '[stale] raw.githubusercontent.com ' "$WORK/st_ok" || die "status 没有报告 stale 标记（前缀 [stale] + host）"
grep -qF '[shim] inactive' "$WORK/st_ok" || die "当前 shell 没加载 shim，status 应该指出"
# 日志计数：按 action token + host 断言（status.sh 的判据就是「第 3 列 ∈ pick/stale/fail」）。
grep -qE '\[log\] host=github\.com pick=[1-9][0-9]* stale=0 fail=0' "$WORK/st_ok" \
    || die "status 没有按主机统计成功次数，或把 note/revalidate 这类行错算进了 stale/fail"
grep -qE '\[log\] host=gist\.github\.com pick=0 stale=0 fail=[1-9]' "$WORK/st_ok" \
    || die "status 没有统计 fail 次数（gist 只出现在 'fail <host>:' 行里）"
grep -qE '\[log\] host=raw\.githubusercontent\.com pick=0 stale=[1-9][0-9]* fail=0' "$WORK/st_ok" \
    || die "stale 行的 host 带尾随冒号，导致同一主机被拆成两个键（应合并成 raw 这一行）"
# 语义本身也要钉住：selector 说的是一个地址「答出来了但把整个时间预算用完了」不算能用，
# 所以这个词是接口的一部分。措辞可以改，这个词变了就必须把 fixture 和断言一起同步。
grep -qF 'no usable IP' "$HERE/select-github-ip.sh" \
    || die "select-github-ip.sh 里已经没有 'no usable IP' 这个措辞了 —— 先 grep 'fail \$host:' 把假择优脚本对齐，再改这里"
if grep -qF 'no reachable IP' "$HERE/select-github-ip.sh"; then
    die "selector 又用回 'reachable'：它把「不通」和「通了但超时」混成一件事了（unusable 的语义就没了）"
fi
pass "status.sh: 调度器 / pin 每主机条目数 / depth 警告 / stale / shim 状态 / 按 action token 计数"

# 没有调度器 -> 非 0，并且明确说「跑 ensure-running.sh」；同时验证 status 只读
# 注意这里必须同时没有 daemon **和**没有 crontab 块：2026-12-03 起，cron 两档也算调度器
# （install.sh 检测到 crond 时故意不起 daemon），所以只剩「没有 daemon」已经不构成证据。
p="$(wait_for_daemon)" || die "这里应该有一个在跑的 daemon"
kill -TERM "$p"; wait_dead "$p" || die "daemon 没退出"
printf '' >"$HOME/.hermes/.github-road-daemon.lock"
cp "$CRON_DB" "$WORK/cron.with-block"          # 给后面的用例留一份「有块」的现场
cp "$WORK/cron.orig" "$CRON_DB"                # 只留无关条目，构造「两条路都没有」
snap_before="$(find "$HOME/.hermes" -printf '%p %s %T@\n' 2>/dev/null | sort | cksum)"
sh "$HERE/status.sh" >"$WORK/st_nosched" 2>&1 && die "没有调度器时 status.sh 应该非 0 退出"
grep -qiF 'NO SCHEDULER' "$WORK/st_nosched" || die "没有 NO SCHEDULER 提示"
grep -qF "sh $HERE/ensure-running.sh" "$WORK/st_nosched" || die "没有给出可执行的修法"
snap_after="$(find "$HOME/.hermes" -printf '%p %s %T@\n' 2>/dev/null | sort | cksum)"
[ "$snap_before" = "$snap_after" ] || die "status.sh 写了东西（不是只读）"
pass "status.sh: 无 daemon 且无 crontab 块 -> 非 0 + 修法；且完全只读"

# ---------------------------------------------------------------------------
# 5b. cron 也算调度器（本机 2026-12-03 的真实形态：crond 在跑、没有 daemon）
# SRC: 那天本机 status.sh 在 cron 明明跑完一整轮（日志 02:33:01 mode=full）的机器上打
#      NO SCHEDULER 并 exit 1。这三条用例分别钉住它的三个判据：块在不在、块指向谁、
#      日志里有没有近期轮次。
# ---------------------------------------------------------------------------
# 用例 a：块指向本目录 + 日志有近期轮次 -> 必须判 OK（旧版在这里就是那条假 NO SCHEDULER）
cat >"$CRON_DB" <<EOC
* * * * * pidof sshd > /dev/null || /etc/init.d/ssh start
# >>> github-road-linux >>>
*/1 * * * * GITHUB_ROAD_PIN='$GITHUB_ROAD_PIN' /bin/bash '$HERE/select-github-ip.sh' --revalidate >/dev/null 2>&1
3,33 * * * * GITHUB_ROAD_PIN='$GITHUB_ROAD_PIN' /bin/bash '$HERE/select-github-ip.sh' >/dev/null 2>&1
# <<< github-road-linux <<<
EOC
refresh_pin                       # 写一份新 pin + 新日志轮次（时间戳是「现在」）
sh "$HERE/status.sh" >"$WORK/st_cron_ok" 2>&1 && rc_cron=0 || rc_cron=1
[ "$rc_cron" = 0 ] || die "cron 在跑（块指向本目录 + 日志有近期轮次）时 status.sh 不该报错，见 st_cron_ok"
grep -qF '[scheduler] OK via cron' "$WORK/st_cron_ok" || die "没有把 cron 这一路认出来（缺 'OK via cron'）"
# 周期必须来自 crontab 里那条日程并标出来源，不能拿一个猜的阈值糊过去
grep -qE '\[scheduler\]   便宜复核周期 60s\(src=crontab:调度字段\(1m\)\)' "$WORK/st_cron_ok" \
    || die "cron 模式下没有从 crontab 字段推出周期/没有标 src，见 st_cron_ok"
# 只有「块」而没有轮次也不算在跑：把最后一轮的时间戳改成很久以前
printf '2000-01-01 00:00:00 select-github-ip end (pid 1, mode: revalidate, passes: 1, escalated: no, total wall 1s, exit 0)\n' >>"$GITHUB_ROAD_LOG"
sh "$HERE/status.sh" >"$WORK/st_cron_stale" 2>&1 && die "cron 装着但日志里只有 2000 年的轮次时应该非 0"
grep -qF 'crontab 装着但没在跑' "$WORK/st_cron_stale" || die "cron 不干活时没有说清是「装着但没在跑」"
# 块指向别的安装目录 -> 不能替本安装作保（本机 2026-12-03 就有两份安装并存）
cat >"$CRON_DB" <<EOC
# >>> github-road-linux >>>
*/5 * * * * /bin/bash '/somewhere/else/github-road-linux/files/select-github-ip.sh' --revalidate >/dev/null 2>&1
# <<< github-road-linux <<<
EOC
sh "$HERE/status.sh" >"$WORK/st_cron_other" 2>&1 && die "crontab 块指向别的目录时应该非 0"
grep -qF '不是本目录' "$WORK/st_cron_other" || die "块指向别的目录时没有指出这一点"
refresh_pin
cp "$WORK/cron.with-block" "$CRON_DB"
pass "status.sh: cron 两档被认成调度器（块/指向/轮次三条判据各一条）"

# pin 比 2×interval 还旧 -> 非 0
sh "$HERE/ensure-running.sh" >/dev/null 2>&1 || die "重启 daemon 失败"
refresh_pin
touch -m -d '2 hours ago' "$GITHUB_ROAD_PIN"
sh "$HERE/status.sh" >"$WORK/st_oldpin" 2>&1 && die "pin 过期时 status.sh 应该非 0 退出"
grep -qF '[pin] !!' "$WORK/st_oldpin" || die "没有对过期 pin 报警"
grep -qF 'host=github.com entries=2' "$WORK/st_oldpin" || die "旧 pin 下主机统计缺失"
refresh_pin
pass "status.sh: pin 比 2×interval 旧 -> 非 0 + 修法"

# git resolve 条目与列表一致性（由假择优写入）
sh "$HERE/status.sh" >"$WORK/st_res" 2>&1 || true
grep -qF '[resolve] match=yes' "$WORK/st_res" || die "resolve 条目一致时没有 match=yes"
printf 'github.com:443:10.9.9.9\n' >>"$RESOLVE_LIST"
sh "$HERE/status.sh" >"$WORK/st_res2" 2>&1 || true
grep -qF 'match=no' "$WORK/st_res2" || die "resolve 条目不一致时没有 match=no 警告"
printf 'github.com:443:10.0.0.1\ngithub.com:443:10.0.0.2\n' >"$RESOLVE_LIST"
pass "status.sh: git http.curloptResolve 与 resolve list 的一致性检查"

# =========================================================================
# 6. ghr
# =========================================================================
GHR="$HOME/.local/bin/ghr"
LP="$("$GHR" --no-retry sh -c 'printf %s "${LD_PRELOAD:-}"' 2>/dev/null)"
case "$LP" in *libpin.so*) : ;; *) die "ghr 没有给子命令设置 LD_PRELOAD" ;; esac
st=0; "$GHR" --no-retry sh -c 'exit 7' >/dev/null 2>&1 || st=$?
[ "$st" = 7 ] || die "ghr 没有把子命令的退出码原样交出去（得到 $st，应为 7）"
st=0; "$GHR" --no-retry definitely-not-a-command-xyz >/dev/null 2>&1 || st=$?
[ "$st" = 127 ] || die "ghr 没有传递 127（命令不存在），得到 $st"
# --no-retry 不该触发重选
n0="$(grep -c . "$FAKE_SELECT_COUNT" || true)"
"$GHR" --no-retry /bin/sh -c 'exit 3' >/dev/null 2>&1 || true
n1="$(grep -c . "$FAKE_SELECT_COUNT" || true)"
[ "$n0" = "$n1" ] || die "--no-retry 竟然还是跑了择优"
pass "ghr: 注入 LD_PRELOAD；退出码原样传递；--no-retry 不重试"

rm -f "$FAKE_SELECT_MARKER"
before="$(grep -c . "$FAKE_SELECT_COUNT" || true)"
cat >"$WORK/marker-cmd.sh" <<'EOS'
#!/bin/sh
test -f "$FAKE_SELECT_MARKER" || exit 5
exit 0
EOS
chmod 755 "$WORK/marker-cmd.sh"
"$GHR" /bin/sh "$WORK/marker-cmd.sh" >"$WORK/ghr_retry" 2>&1 || die "ghr 的「自愈一次后重试」没有让命令成功"
after="$(grep -c . "$FAKE_SELECT_COUNT" || true)"
[ "$after" -gt "$before" ] || die "ghr 没有触发重选（择优计数没变）"
pass "ghr: 命令失败 -> ensure-running + 重选一次 -> 重试一次"

# =========================================================================
# 7. install.sh --check
# =========================================================================
refresh_pin
bash "$HERE/install.sh" --check >"$WORK/chk_ok" 2>&1 || die "健康时 --check 非 0 退出（见 chk_ok）"
grep -qF 'not installed' "$WORK/chk_ok" && die "已安装却报 not installed"
grep -qF '结论：安装完好' "$WORK/chk_ok" || die "--check 没有给出「安装完好」"
pass "install.sh --check: 健康安装 -> 0"

# =========================================================================
# 7b. 两档节奏的 crontab：日程由参数算出来（不是硬编码）、两条永不共占同一分钟；
#     ensure-running 报告的周期是 daemon 写进 lock 的值，不是它自己的默认值。
# =========================================================================
# 为什么这一节要这样断言：这次的缺陷就是三个文件各写了一份「默认 900」，daemon 已经改成
# 300（两档节奏）而其它文件还在 900 —— 设计好的东西在 900s 的 tick 上跑，没有任何地方报错
# （/root/uspex-re/ANTI_OVERFIT_RULES.md R1：同一个数值两处定义 = 迟早漂开）。
# 所以断言分两类：
#   * 覆盖参数（600/3）：期望值由「interval/60、interval×full_every/60、相位=ceil(便宜步长/2)」
#     这条规则重算一遍（60 = cron 的最小粒度，是 crontab 的定义，见 install.sh 的
#     CRON_MINUTE_SECONDS 的 #SRC），并附一组手算的字面量做哨兵；
#   * 不设任何环境变量：期望值从 github-road-daemon.sh 里**声明的默认值**算出来 —— 默认值
#     只有那一份，测试也不复制它。
# 小工具：ensure-running 输出的字段 / crontab 里两条日程的调度字段 / 分钟字段展开
ofield() { sed -n "s/.* $1=\([^ ]*\).*/\1/p" "$2" | head -n 1; }
sched_of() { # $1 = cheap（带 --revalidate）| full（不带）
    crontab -l | awk -v sel="$GITHUB_ROAD_SELECT" -v want="$1" '
        /^[[:space:]]*#/ { next }
        index($0, sel) == 0 { next }
        { if ((index($0, "--revalidate") > 0) == (want == "cheap")) {
              printf "%s %s %s %s %s", $1, $2, $3, $4, $5 } }'
}
expand_minutes() { # crontab 的调度字段（或只给分钟字段）-> 展开它覆盖的分钟（每行一个）
    # 只取第一个字段（分钟）。少了这一步的旧版本把整串 "*/10 * * * *" 当成步长做算术，
    # 算术报错发生在管道子 shell 里，测试会「静默通过」而不是失败 —— 所以这里必须截字段。
    # 循环上限 60 = crontab 分钟字段的定义（0-59），不是可调参数。
    f="${1%% *}"
    case "$f" in
        '') : ;;
        '*') i=0; while [ "$i" -lt 60 ]; do printf '%s\n' "$i"; i=$((i + 1)); done ;;
        '*/'*) st="${f#*/}"; i=0; while [ "$i" -lt 60 ]; do printf '%s\n' "$i"; i=$((i + st)); done ;;
        *) printf '%s\n' "$f" | tr ',' '\n' ;;
    esac
}
disjoint() { # 两条日程是否共占同一分钟（cheap 那条的时字段永远是 *，所以分钟集合相交=真会撞）
    expand_minutes "$1" | LC_ALL=C sort -u >"$WORK/m1"
    expand_minutes "$2" | LC_ALL=C sort -u >"$WORK/m2"
    # 展开必须是可数的：任何一边展开成空集合都说明测试没看清 crontab，不能算「不相交」。
    n1="$(grep -c . "$WORK/m1" || true)"; n2="$(grep -c . "$WORK/m2" || true)"
    [ "$n1" -gt 0 ] && [ "$n2" -gt 0 ] || { printf '分钟集合为空（n1=%s n2=%s）\n' "$n1" "$n2" >&2; return 1; }
    shared="$(comm -12 "$WORK/m1" "$WORK/m2" | tr '\n' ' ')"
    [ -z "$shared" ] || { printf '共占的分钟: %s\n' "$shared" >&2; return 1; }
    return 0
}
# 按 install.sh 的推导规则重算期望值（只在测试用；不复制任何默认值）。
# 这里的 60 不是配置项，是 crontab 的定义：分钟字段的取值是 0-59（与 install.sh 的
# CRON_MINUTE_SECONDS 默认值说的是同一个事实，两边都不写第二份「可调」的数）。
expect_cheap_field() { printf '*/%s * * * *\n' "$(( $1 / 60 ))"; }   # $1 = interval(s)
expect_full_field() { # $1 = interval(s), $2 = full_every -> 期望的完整择优调度字段
    # 与 install.sh 的 write_cron_schedule 同一组算式：步长 = interval/60 × full_every，
    # 相位 = ceil(步长/2)。只在「步长 < 60 且整除 60」这一支里是精确的（本节的两个用例
    # 都在这一支）；落到别的支就显式报 TESTCASE-NOT-COVERED，不让测试假装通过。
    c=$(( $1 / 60 ))
    p=$(( c * $2 ))
    ph=$(( (c + 1) / 2 ))
    if [ "$p" -ge 60 ] || [ $(( 60 % p )) -ne 0 ]; then
        printf 'TESTCASE-NOT-COVERED (%s)\n' "$p"   # 让失败可读，不假装通过
        return
    fi
    m=$ph; out=""
    while [ "$m" -lt 60 ]; do out="$out${out:+,}$m"; m=$(( m + p )); done
    printf '%s * * * *\n' "$out"
}

# ---- (c) ensure-running：环境里没有 GITHUB_ROAD_INTERVAL 时，周期只能是 daemon 定的 ----
p="$(wait_for_daemon)" || die "这里应该有一个在跑的 daemon"
kill -TERM "$p"; wait_dead "$p" || die "daemon 收到 TERM 后没退出"
printf '' >"$HOME/.hermes/.github-road-daemon.lock"
env -u GITHUB_ROAD_INTERVAL -u GITHUB_ROAD_FULL_EVERY sh "$HERE/ensure-running.sh" \
    >"$WORK/er_nodefault" 2>/dev/null || die "不带 GITHUB_ROAD_INTERVAL 时起 daemon 失败（见 er_nodefault）"
rep_iv="$(ofield interval "$WORK/er_nodefault")"
rep_fe="$(ofield full_every "$WORK/er_nodefault")"
rep_src="$(ofield interval_src "$WORK/er_nodefault")"
lock_iv="$(awk 'NR==1{print $2; exit}' "$HOME/.hermes/.github-road-daemon.lock")"
lock_fe="$(awk 'NR==1{print $4; exit}' "$HOME/.hermes/.github-road-daemon.lock")"
# daemon 自己声明的默认值（唯一主人）。测试读它，而不是复制一个数字。
decl_iv="$(sed -n 's/^[A-Z_]*="\${GITHUB_ROAD_INTERVAL:-\([0-9][0-9]*\)}.*/\1/p' "$HERE/github-road-daemon.sh" | head -n 1)"
decl_fe="$(sed -n 's/^[A-Z_]*="\${GITHUB_ROAD_FULL_EVERY:-\([0-9][0-9]*\)}.*/\1/p' "$HERE/github-road-daemon.sh" | head -n 1)"
[ -n "$decl_iv" ] && [ -n "$decl_fe" ] || die "读不到 github-road-daemon.sh 声明的默认周期（测试口径失效）"
[ -n "$rep_iv" ] || die "ensure-running 没有报告 interval（见 er_nodefault）"
[ "$rep_iv" = "$lock_iv" ] || die "报告的 interval=$rep_iv != daemon 写进 lock 的 $lock_iv"
[ "$rep_iv" = "$decl_iv" ] || die "daemon 起的周期是 $rep_iv，与它自己声明的默认 $decl_iv 不一致（说明 ensure-running 又把值传下去了）"
[ "$rep_src" = "daemon-default" ] || die "没有如实说明周期来自 daemon 的默认值（interval_src=$rep_src）"
# daemon 自己的启动记录（日志）也必须与报告一致 —— 三方对齐才说明只有一个来源
log_iv="$(sed -n 's/.*\[daemon\] started (pid [0-9]*, interval \([0-9]*\)s.*/\1/p' "$GITHUB_ROAD_LOG" | tail -n 1)"
[ "$rep_iv" = "$log_iv" ] || die "报告的 interval=$rep_iv != daemon 日志里的 $log_iv"
[ -n "$rep_fe" ] && [ "$rep_fe" = "$lock_fe" ] || die "报告的 full_every 与 lock 第 4 字段不一致（$rep_fe vs $lock_fe）"
pass "ensure-running: 不带 GITHUB_ROAD_INTERVAL -> 报告的周期 = daemon 写进 lock 的值（不是自己的默认值）"

# ---- (a)(b) 覆盖参数 -> 两条日程都跟着变，并且互相错开 ------------------------------
# 先自检「不相交」这个判据本身（负控制）：如果它连明显的相撞都看不出来，下面两条
# disjoint 断言就是空的。
disjoint '*/10 * * * *' '0,10,20 * * * *' 2>/dev/null && die "disjoint 判据自己不对：明显相撞的两条被判为不相交"
disjoint '*/10 * * * *' '5,35 * * * *' || die "disjoint 判据自己不对：不相交的两条被判为相交"
GITHUB_ROAD_INTERVAL=600 GITHUB_ROAD_FULL_EVERY=3 bash "$HERE/install.sh" \
    >"$WORK/ins_600" 2>&1 || die "带覆盖参数（600/3）安装失败（见 ins_600）"
cs="$(sched_of cheap)"; fs="$(sched_of full)"
[ "$cs" = "$(expect_cheap_field 600)" ] || die "interval=600 的便宜日程 != */10（实际: [$cs]）"
[ "$fs" = "$(expect_full_field 600 3)" ] || die "interval=600 full_every=3 的完整日程 != 5,35（实际: [$fs]）"
[ "$fs" = "5,35 * * * *" ] || die "手算哨兵不符：600s×3 = 30 分钟一次、相位 ceil(10/2)=5 -> 5,35（实际 [$fs]）"
disjoint "$cs" "$fs" || die "interval=600/full_every=3 时两条 crontab 会撞在同一分钟"
grep -qF '便宜复核' "$WORK/ins_600" || die "没有说明便宜复核那条的日程和成本"
grep -qF '完整择优' "$WORK/ins_600" || die "没有说明完整择优那条的日程和成本"
# 正在跑的 daemon 是 300s，而这次按 env 写了 600s 的日程 -> 必须报告不一致并给修法
grep -qF '节奏不一致' "$WORK/ins_600" || die "crontab 与在跑的 daemon 周期不一致时没有说明"
pass "install: 两档日程由 GITHUB_ROAD_INTERVAL/GITHUB_ROAD_FULL_EVERY 算出来（600/3 -> */10 + 5,35），且永不共占同一分钟"

# ---- (a) 不设任何参数 -> 日程必须来自 daemon 声明的默认值（旧的 900 不许回来）--------
p="$(wait_for_daemon)" || die "这里应该有一个在跑的 daemon"
kill -TERM "$p"; wait_dead "$p" || die "daemon 收到 TERM 后没退出"
printf '' >"$HOME/.hermes/.github-road-daemon.lock"
env -u GITHUB_ROAD_INTERVAL -u GITHUB_ROAD_FULL_EVERY bash "$HERE/install.sh" \
    >"$WORK/ins_default" 2>&1 || die "不带参数安装失败（见 ins_default）"
cs2="$(sched_of cheap)"; fs2="$(sched_of full)"
[ "$cs2" = "$(expect_cheap_field "$decl_iv")" ] \
    || die "不设参数时的便宜日程不是按 daemon 声明的默认 $decl_iv 折算（期望 $(expect_cheap_field "$decl_iv")，实际 [$cs2]）"
[ "$fs2" = "$(expect_full_field "$decl_iv" "$decl_fe")" ] \
    || die "不设参数时的完整择优日程不是 $decl_iv×$decl_fe 折算（期望 $(expect_full_field "$decl_iv" "$decl_fe")，实际 [$fs2]）"
disjoint "$cs2" "$fs2" || die "默认节奏下两条 crontab 会撞在同一分钟（撞上的话完整择优会被 lock-busy skip 吃掉）"
grep -qF '来源：daemon-default' "$WORK/ins_default" || die "没有说明周期来自 daemon 的默认值"
grep -qF '这台机器上真正生效的是下面这个 daemon' "$WORK/ins_default" || die "没有说明这台机器上生效的是 daemon 而不是 crontab"
grep -qF '实际生效的节奏' "$WORK/ins_default" || die "没有报告 daemon 实际生效的节奏（含两档）"
pass "install: 不设参数时两档日程来自 github-road-daemon.sh 声明的默认（$decl_iv/$decl_fe -> $cs2 + $fs2）"

# 恢复后面的 uninstall 测试要用的状态：一个用测试周期的 daemon + 新鲜的 pin
p="$(ofield pid "$WORK/ins_default")"
case "$p" in ''|*[!0-9]*) p="$(wait_for_daemon)" ;; esac
kill -TERM "$p" 2>/dev/null; wait_dead "$p" || die "daemon 没退出"
printf '' >"$HOME/.hermes/.github-road-daemon.lock"
sh "$HERE/ensure-running.sh" >/dev/null 2>&1 || die "恢复测试周期的 daemon 失败"
refresh_pin
assert_daemons 1 || die "恢复之后 daemon 数量 != 1"

# =========================================================================
# 8. uninstall.sh：daemon、ghr、两个 hook、git resolve 全部撤销
# =========================================================================
bash "$HERE/uninstall.sh" >"$WORK/un" 2>&1 || die "uninstall.sh 非 0 退出"
grep -qF "$MARK" "$HOME/.bashrc" && die "uninstall 之后 .bashrc 里还有 hook"
grep -qF "$MARK" "$HOME/.profile" && die "uninstall 之后 .profile 里还有 hook"
grep -qF 'GITHUB_ROAD_HOME' "$HOME/.profile" && die ".profile 里还留着 GITHUB_ROAD_HOME"
[ ! -e "$GHR" ] || die "uninstall 之后 ~/.local/bin/ghr 还在"
assert_daemons 0 || die "uninstall 之后还有 daemon 在跑"
[ ! -s "$HOME/.hermes/.github-road-daemon.lock" ] || die "uninstall 之后 lock 里还留着 pid"
[ ! -f "$RESOLVE_LIST" ] || die "uninstall 之后 resolve list 还在"
[ -z "$(git config --global --get-all http.curloptResolve)" ] || die "git 的固定项没有被撤销干净"
grep -qF -- '-github.com:443' "$GITCFG" || die "没有用 git 文档里的清除写法 --add … \"-host:port\""
crontab -l | grep -qF 'pidof sshd' || die "uninstall 把用户自己的 crontab 条目也删了"
[ "$(crontab -l | grep -c -- "$MARK")" = 0 ] || die "uninstall 没移除 crontab 条目"
# 两档日程必须在同一个 marker 块里一起消失（只撤掉一条 = 节奏变成「只有便宜复核」，
# 正是这次要避免的半套状态），而用户自己的条目一个字都不变。
crontab -l | grep -qF -- '--revalidate' && die "uninstall 之后 crontab 里还留着「便宜复核」那条"
[ -z "$(crontab -l | grep -F "$GITHUB_ROAD_SELECT")" ] || die "uninstall 之后 crontab 里还留着跑择优的条目（两档没有一起撤）"
crontab -l >"$WORK/cron.after-un"
cmp -s "$WORK/cron.orig" "$WORK/cron.after-un" || die "uninstall 之后的 crontab 与用户原来的不一致（多行或少行）"
grep -qF 'stopped (pid' "$GITHUB_ROAD_LOG" || die "uninstall 停 daemon 时没有 stopped 记录"
pass "uninstall: 停 daemon + 清 lock + 移除两个 hook/ghr/crontab 条目 + 撤销 git 固定项"

bash "$HERE/install.sh" --check >"$WORK/chk_none" 2>&1 && die "卸载后 --check 应该非 0"
grep -qiF 'not installed' "$WORK/chk_none" || die "卸载后 --check 没有报 not installed（半安装状态没识别）"
pass "install.sh --check: 卸载后报 not installed（不是半安装）"

printf '\n所有生命周期测试通过。\n'
exit 0

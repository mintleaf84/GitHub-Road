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
#      重跑择优」；真实默认 900s（见 github-road-daemon.sh 的 #SRC）。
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
cat >"$WORK/fake-select.sh" <<'EOS'
#!/bin/sh
# 假 select-github-ip.sh：离线、确定性。写 2 个 IP 的 github.com（有失败转移）、
# 1 个 IP 的 api.github.com（用来测「深度=1」警告）、一条 stale 标记；
# 并按真实脚本的行为登记 git http.curloptResolve + 写 resolve list。
[ -f "$FAKE_SELECT_COUNT" ] || : >"$FAKE_SELECT_COUNT"
printf 'x\n' >>"$FAKE_SELECT_COUNT"
[ -n "${FAKE_SELECT_MARKER:-}" ] && printf 'ok\n' >"$FAKE_SELECT_MARKER"
mkdir -p "$(dirname "$GITHUB_ROAD_PIN")"
{
    printf '# managed by github-road-linux; regenerated by fake-select.sh\n'
    printf '# format: <hostname> <ip>\n'
    printf 'github.com 10.0.0.1\ngithub.com 10.0.0.2\n'
    printf 'api.github.com 10.0.0.3\n'
    printf '# stale since 2026-12-01 10:42:25: no reachable IP in last selection\n'
    printf 'raw.githubusercontent.com 10.0.0.9\n'
} >"$GITHUB_ROAD_PIN"
printf 'github.com:443:10.0.0.1\ngithub.com:443:10.0.0.2\n' >"${GITHUB_ROAD_RESOLVE_LIST:-$HOME/.hermes/github-road-git-resolve.list}"
# 按真实脚本的格式写日志（"<date> <time> <action> <host> …"），status.sh 的按主机计数要能解析
l() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$GITHUB_ROAD_LOG"; }
l "select-github-ip start (pid $$)"
l "pick github.com -> 10.0.0.1 10.0.0.2 (best 5/5)"
l "stale raw.githubusercontent.com: no reachable IP; kept previous pins: 10.0.0.9"
l "fail gist.github.com: no reachable IP, no previous pins, DNS fallback"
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
assert_daemons() { # $1 = 期望数量；等它稳定（并发启动时会有短暂的 0/2）
    n=0
    while [ "$n" -lt 30 ] && [ "$(daemon_count)" != "$1" ]; do sleep 0.1; n=$((n + 1)); done
    [ "$(daemon_count)" = "$1" ]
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
if bash -c '. "$HOME/.bashrc" >/dev/null 2>&1; [ -n "${LD_PRELOAD:-}" ]'; then
    die "非交互 bash 竟然加载了 shim（测试的 PS1 守卫没生效？）"
fi
LP_SH="$(sh -c '. "$HOME/.profile" >/dev/null 2>&1; printf "%s" "${LD_PRELOAD:-}"')"
case "$LP_SH" in
    *libpin.so*) pass "~/.profile 的 hook 在非交互 sh 里也能激活 shim（.bashrc 的守卫挡住了那条路）" ;;
    *) die "source ~/.profile 后 LD_PRELOAD 仍为空" ;;
esac

# gh-road-env.sh：能被最普通的 sh source；.so 不存在时**不**激活（旧版会静默失效）
LP2="$(cd "$HERE" && sh -c '. ./gh-road-env.sh >/dev/null 2>&1; printf "%s" "${LD_PRELOAD:-}"')"
case "$LP2" in
    *libpin.so*) : ;;
    *) die "gh-road-env.sh 在 sh 里（cwd 就是 files/ 的用法）没有激活" ;;
esac
LP3="$(cd "$HERE" && GITHUB_ROAD_SO="$WORK/nope.so" sh -c '. ./gh-road-env.sh 2>/dev/null || printf "rc!=0"; printf "|LD=[%s]" "${LD_PRELOAD:-}"')"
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
grep -qF '[stale]' "$WORK/st_ok" || die "status 没有报告 stale 标记"
grep -qF '[shim] inactive' "$WORK/st_ok" || die "当前 shell 没加载 shim，status 应该指出"
grep -qF '[log] host=github.com pick=' "$WORK/st_ok" || die "status 没有按主机统计日志里的成功次数"
grep -qF '[log] host=gist.github.com' "$WORK/st_ok" || die "status 没有统计 fail 次数（gist 只出现在 fail 行里）"
grep -qE '\[log\] host=raw\.githubusercontent\.com pick=[0-9]+ stale=[1-9]' "$WORK/st_ok" \
    || die "stale/fail 行里 host 带尾随冒号，导致同一主机被拆成两个键"
pass "status.sh: 调度器 / pin 每主机条目数 / depth 警告 / stale / shim 状态"

# 没有调度器 -> 非 0，并且明确说「跑 ensure-running.sh」；同时验证 status 只读
p="$(wait_for_daemon)" || die "这里应该有一个在跑的 daemon"
kill -TERM "$p"; wait_dead "$p" || die "daemon 没退出"
printf '' >"$HOME/.hermes/.github-road-daemon.lock"
snap_before="$(find "$HOME/.hermes" -printf '%p %s %T@\n' 2>/dev/null | sort | cksum)"
sh "$HERE/status.sh" >"$WORK/st_nosched" 2>&1 && die "没有调度器时 status.sh 应该非 0 退出"
grep -qiF 'NO SCHEDULER' "$WORK/st_nosched" || die "没有 NO SCHEDULER 提示"
grep -qF "sh $HERE/ensure-running.sh" "$WORK/st_nosched" || die "没有给出可执行的修法"
snap_after="$(find "$HOME/.hermes" -printf '%p %s %T@\n' 2>/dev/null | sort | cksum)"
[ "$snap_before" = "$snap_after" ] || die "status.sh 写了东西（不是只读）"
pass "status.sh: 无调度器 -> 非 0 + 修法；且完全只读"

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
grep -qF 'stopped (pid' "$GITHUB_ROAD_LOG" || die "uninstall 停 daemon 时没有 stopped 记录"
pass "uninstall: 停 daemon + 清 lock + 移除两个 hook/ghr/crontab 条目 + 撤销 git 固定项"

bash "$HERE/install.sh" --check >"$WORK/chk_none" 2>&1 && die "卸载后 --check 应该非 0"
grep -qiF 'not installed' "$WORK/chk_none" || die "卸载后 --check 没有报 not installed（半安装状态没识别）"
pass "install.sh --check: 卸载后报 not installed（不是半安装）"

printf '\n所有生命周期测试通过。\n'
exit 0

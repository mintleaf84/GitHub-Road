#!/bin/sh
# ensure-running.sh -- 幂等地保证「自愈调度器（github-road-daemon.sh）」在跑。
#
# 这是唯一一个「启动自愈」的入口：shell hook、cron、ghr、install.sh 都可以反复调它，
# 它不联网、不选 IP，只做进程检查 + 最多启动一个 daemon。
#
# 输出（机器可读，方便 status.sh / install.sh 解析）：
#   ok running pid=<pid> interval=<s> script=<path>   # 本来就在跑
#   started pid=<pid> interval=<s>                    # 这次把它拉起来的
#   FAIL <原因>                                       # 起不来
# 退出码：0 = 已在跑或已启动；3 = --check 且没在跑；1 = 启动失败。
#
#SRC: 本机实测（2026-12-01）：没有 cron 在跑（pgrep -x cron 空，/usr/sbin/cron 存在），
#      已装的 `*/30` crontab 条目从未执行；daemon 最后一次运行是 2026-10-30 05:52，
#      没有 stopped 记录，~/.hermes/.github-road-daemon.lock 里留着已死的 pid 14063，
#      日志空窗 32 天 → 「有 lock 文件」不等于「有 daemon 在跑」，必须核 pid + 命令行。
#SRC: pid 会被复用，所以 kill -0 之外还要读 /proc/<pid>/cmdline 确认它真是本 daemon。
#
# 环境变量（每一项的默认值、单位和出处都写在下面的 CONFIG 块里，这里只列名字）：
#   GITHUB_ROAD_LOG              日志路径（daemon 的 stdout/stderr 也接到这里）
#   GITHUB_ROAD_DAEMON_LOCK      daemon 的 lock 路径（与 github-road-daemon.sh / status.sh
#                                / uninstall.sh 同一个变量，必须一致，否则核不到 pid）
#   GITHUB_ROAD_INTERVAL         启动 daemon 时传给它的周期，s（默认 900 s）；
#                                也在 lock 里没有周期时作为兜底显示值
#   GITHUB_ROAD_START_POLL_TRIES 启动后确认「daemon 拿到锁并写下 pid」的重试次数（默认 20 次）
#   GITHUB_ROAD_START_POLL_STEP  每次重试之间等多久，s（默认 0.1 s）
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"   # 本脚本只被当作命令执行，不会被 source，$0 可靠

# ============================================================================
# CONFIG —— 本脚本所有可调参数都在这一块：单位（s = 秒，n = 次数）、#SRC: 出处，
# 以及可覆盖它的环境变量名。
# ============================================================================
DAEMON="$HERE/github-road-daemon.sh"    # DERIVED: 与被启动的脚本同目录
LOG="${GITHUB_ROAD_LOG:-$HOME/.hermes/github-road.log}"
LOCK="${GITHUB_ROAD_DAEMON_LOCK:-$HOME/.hermes/.github-road-daemon.lock}"
#SRC: 900s 与 github-road-daemon.sh 的默认值一致（封锁在分钟级抖动：10:20 失败/10:47 恢复；
#      1800s 太粗）。这里只是「没有别的来源时」的兜底显示值。
INTERVAL_FALLBACK="${GITHUB_ROAD_INTERVAL:-900}"     # s
#SRC: 写 pid 发生在任何网络探测之前（本机单轮择优实测 71s，但那是在 select 里），
#      所以 20×0.1s = 2s 足够判定「起没起来」；再长只是让调用方（shell hook / cron /
#      install.sh）白等。总预算 = TRIES × STEP。
START_POLL_TRIES="${GITHUB_ROAD_START_POLL_TRIES:-20}"    # n 次
START_POLL_STEP="${GITHUB_ROAD_START_POLL_STEP:-0.1}"     # s / 次

CHECK_ONLY=0
for a in "$@"; do
    case "$a" in
        --check) CHECK_ONLY=1 ;;
        -h|--help)
            printf 'usage: ensure-running.sh [--check]\n  --check  只报告是否在跑，不启动、不写文件\n'
            exit 0 ;;
    esac
done

# lock 第一行是 daemon 自己写的 "<pid> <interval> <script>"（见 github-road-daemon.sh）。
lock_field() { awk 'NR==1{print $'"$1"'; exit}' "$LOCK" 2>/dev/null || true; }

alive() { # $1=pid -> 0 表示确实是活着的本 daemon
    p="$1"
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$p" 2>/dev/null || return 1
    #SRC: lock 里残留死 pid（本机是 14063）+ pid 会被复用 → 必须核命令行。
    # 判据：argv[0] 是个 shell，且某个 argv 元素的本名就是本脚本 —— 只看「整行里含有
    # 这个文件名」会把 touch/sed 之类的瞬时进程误判成 daemon。
    if [ -r "/proc/$p/cmdline" ]; then
        args="$(tr '\0' '\n' <"/proc/$p/cmdline" 2>/dev/null)"
        first="$(printf '%s\n' "$args" | sed -n '1p')"
        case "${first##*/}" in bash|sh|dash|ksh|zsh) ;; *) return 1 ;; esac
        found=0
        while IFS= read -r a; do
            [ "${a##*/}" = "github-road-daemon.sh" ] && found=1
        done <<EOA
$args
EOA
        [ "$found" = 1 ]
        return
    fi
    ps -o args= -p "$p" 2>/dev/null | grep -q -- 'github-road-daemon'
}

cur="$(lock_field 1)"
if alive "$cur"; then
    it="$(lock_field 2)"; [ -n "$it" ] || it="$INTERVAL_FALLBACK"
    sc="$(lock_field 3)"; [ -n "$sc" ] || sc="$DAEMON"
    printf 'ok running pid=%s interval=%s script=%s\n' "$cur" "$it" "$sc"
    exit 0
fi

if [ "$CHECK_ONLY" = 1 ]; then
    printf 'not running (lock=%s pid=%s)\n' "$LOCK" "${cur:-none}"
    exit 3
fi

# 没在跑：清掉 stale lock，再把 daemon 拉起来（脱离终端，cron/hook 里调用也不会挂住）。
# #SRC: 两点必须同时成立：(a) 只能 truncate、不能 rm —— flock 是按 inode 加锁的，rm 之后
#       新进程会 lock 到新 inode，两个 daemon 会同时活着；(b) 只有当 lock 里的 pid 确实不
#       活着时才清 —— 并发的第二次 ensure-running 不能把刚被拉起来的 daemon 的 pid 抹掉
#       （实测两个 ensure-running 并发时会出现这个竞争）。
clear_stale_lock() {
    p="$(lock_field 1)"
    if [ -n "$p" ] && alive "$p"; then return 0; fi
    # 用 printf 而不是 `: >file`：`:` 是 special builtin，重定向失败会让非交互 shell 直接退出。
    printf '' >"$LOCK" 2>/dev/null || return 1
}
mkdir -p "$(dirname "$LOCK")" 2>/dev/null || { printf 'FAIL 无法创建 %s\n' "$LOCK" >&2; exit 1; }
clear_stale_lock || { printf 'FAIL 无法清空 stale lock %s\n' "$LOCK" >&2; exit 1; }
[ -f "$DAEMON" ] || { printf 'FAIL 缺少 %s\n' "$DAEMON" >&2; exit 1; }

GITHUB_ROAD_INTERVAL="${GITHUB_ROAD_INTERVAL:-$INTERVAL_FALLBACK}" \
    setsid nohup /bin/bash "$DAEMON" >>"$LOG" 2>&1 </dev/null &

# 等 daemon 拿到 flock 并写下自己的 pid（预算 = START_POLL_TRIES × START_POLL_STEP，
# 出处见 CONFIG）。
i=0
while [ "$i" -lt "$START_POLL_TRIES" ]; do
    if alive "$(lock_field 1)"; then
        p="$(lock_field 1)"
        # lock 里读不到周期时用 INTERVAL_FALLBACK（= 我们传给 daemon 的那个值）；
        # 这里不能直接写 $GITHUB_ROAD_INTERVAL：上面那行是命令前缀赋值，不会进到本 shell，
        # 调用方没设过它就会在 set -u 下直接报错。
        it="$(lock_field 2)"; [ -n "$it" ] || it="$INTERVAL_FALLBACK"
        printf 'started pid=%s interval=%s\n' "$p" "$it"
        exit 0
    fi
    i=$((i + 1))
    sleep "$START_POLL_STEP"
done
printf 'FAIL daemon 启动后没有拿到锁/写入 pid（看日志 %s）\n' "$LOG" >&2
exit 1

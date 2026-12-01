#!/bin/bash
# github-road-daemon.sh -- 没有 cron 守护进程的机器（容器 / proot / 无 systemd 的盒子）上
# 的常驻自愈 loop：那种机器上 install.sh 装的 crontab 条目「装了也不会执行」。
#
# 启动请用 ensure-running.sh（幂等、只有一个实例）：
#   sh files/ensure-running.sh          # 已在跑就报告，没跑就拉起来
# 停止：  kill -TERM <pid>              # pid 见 lock 文件第一行 / status.sh
#
# 单实例：flock。周期：GITHUB_ROAD_INTERVAL 秒。lock 第一行写 "<pid> <interval> <脚本路径>"，
# 供 ensure-running.sh / status.sh 读（flock 本身不看内容，但死 pid 会留着，所以要核命令行）。
#
# 环境变量（每一项的默认值与出处都写在下面的 CONFIG 块里，这里只列名字）：
#   GITHUB_ROAD_INTERVAL      循环周期，秒（默认 900 s）
#   GITHUB_ROAD_JITTER_PCT    周期抖动百分比 ±%（默认 10 %）
#   GITHUB_ROAD_SELECT        择优脚本路径（测试/自定义入口，默认同目录 select-github-ip.sh）
#   GITHUB_ROAD_LOG           日志路径（默认 ~/.hermes/github-road.log）
#   GITHUB_ROAD_DAEMON_LOCK   单实例 lock 路径（默认 ~/.hermes/.github-road-daemon.lock；
#                             ensure-running.sh / status.sh / uninstall.sh 读同一个变量）
# 本脚本调用择优脚本时会对它**设置** GITHUB_ROAD_QUIET=1 和 GITHUB_ROAD_LOG，
# 目的是让 select 的 stdout 进日志而不是进 daemon 的 stdout。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ============================================================================
# CONFIG —— 本脚本所有可调参数都在这一块：单位（s = 秒，% = 百分比，n = 计数）、
# #SRC: 出处，以及可覆盖它的环境变量名。标 DERIVED 的值由上面的常数算出来，
# 故意不再单独开一个开关（同一个决定两个开关 = 它们迟早会漂开）。
# ============================================================================
# GITHUB_ROAD_SELECT 是测试/自定义入口：生命周期测试用一个确定性的假 selector，
# 真实环境不设它就用同目录的 select-github-ip.sh。
SELECT="${GITHUB_ROAD_SELECT:-$HERE/select-github-ip.sh}"
SELF="$HERE/github-road-daemon.sh"        # DERIVED: 本脚本自己的路径（re-exec 与写 lock 都用它）
LOG="${GITHUB_ROAD_LOG:-$HOME/.hermes/github-road.log}"
LOCK="${GITHUB_ROAD_DAEMON_LOCK:-$HOME/.hermes/.github-road-daemon.lock}"
#SRC: 本机实测（2026-12-01）—— 默认周期从 1800s 改为 900s：封锁在分钟级抖动
#      （10:20 探测失败、10:47 又正常），1800s 根本追不上；而且这个 daemon 曾在
#      2026-10-30 05:52 无声死掉（日志里没有 stopped 记录），到 2026-12-01 才发现，
#      空窗 32 天、期间一次重选都没有 → 必须有 heartbeat，且周期不能比故障时间长一个量级。
#SRC: 一轮择优的真实成本（改完探测预算后实测，2026-12-01：94-97 个候选、PARALLEL=8、
#      链路处于封锁状态）= 228-292s。旧数字 71s 来自「--max-time 10 把同一批探测截断」
#      的旧代码，两者不可比。因此 900s 是「两次开始之间的间隔」，实际节奏 =
#      900 + 一轮耗时（约 1130-1190s），仍小于旧默认 1800s；要用更密的节奏就调
#      GITHUB_ROAD_INTERVAL，但必须大于最坏一轮耗时，否则等于连续两轮打架
#      （selector 自己有 .github-road-select.lock，重叠时后来者会跳过而不是并发探测）。
INTERVAL="${GITHUB_ROAD_INTERVAL:-900}"       # 循环周期，s
#SRC: ±10% 抖动（900*0.10=90s）：多台机器/多个会话同时唤醒会互相放大拥塞，90s 的偏移
#      量刚好覆盖一轮择优的实测耗时（71s），足以打散。
JITTER_PCT="${GITHUB_ROAD_JITTER_PCT:-10}"    # 周期抖动，±%（0 = 关闭抖动）
# 固定值（不是可调参数）：JITTER_PCT 是百分数，所以换算成秒要除以 100。
JITTER_SCALE=100                              #SRC: dimless: 百分数的分母，1% = 1/100
case "$INTERVAL" in ''|*[!0-9]*) echo "[daemon] ERROR: GITHUB_ROAD_INTERVAL 必须是整数秒: $INTERVAL" >&2; exit 1 ;; esac

command -v flock >/dev/null 2>&1 || { echo "[daemon] ERROR: flock not found" >&2; exit 1; }
[ -f "$SELECT" ] || { echo "[daemon] ERROR: $SELECT not found" >&2; exit 1; }
mkdir -p "$(dirname "$LOCK")"

logline() { printf '%s [daemon] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG" 2>/dev/null; }

# 打开 lock 但**不截断**（>>）：别的实例可能正持有锁并写着它的 pid，用 9>"$LOCK" 会先
# 把别人的 pid 抹掉，ensure-running.sh 就会误判「没有 daemon」。截断只在拿到锁之后做。
exec 9>>"$LOCK"
lock_held=0
if ! flock -n 9; then
    echo "[daemon] 另一个实例持有锁（pid=$(awk 'NR==1{print $1}' "$LOCK" 2>/dev/null)）- 退出" >&2
    exit 1   # 非 0：调用方（ensure-running.sh）要能区分「我没起来」和「已有实例」
fi
lock_held=1
# 拿到锁了：把 lock 内容重置成自己的信息（truncate 走另一个 fd，不影响 fd 9 的锁与偏移）。
printf '' >"$LOCK" 2>/dev/null
printf '%s %s %s\n' "$$" "$INTERVAL" "$SELF" >&9

cleanup() {
    # 只清自己写的那条：并发场景下新实例可能已经覆盖了 lock 内容。
    if [ "$lock_held" = 1 ]; then
        cur="$(awk 'NR==1{print $1}' "$LOCK" 2>/dev/null)"
        [ "${cur:-}" = "$$" ] && printf '' >"$LOCK" 2>/dev/null
    fi
}
on_stop() { logline "stopped (pid $$, signal $1)"; cleanup; exit 0; }
trap 'on_stop TERM' TERM
trap 'on_stop INT' INT
trap 'on_stop EXIT' EXIT

# 自我重启：本机没有 systemd/服务管理器，改完脚本没有 restart 语义；不 re-exec 的话
# 跑的还是旧代码（这个 daemon 之前一直跑的是旧逻辑，也没有任何停止记录）。
# 新实例启动时会重开 fd 9，中间有一瞬间释放 flock；如果那一刻有别的实例抢到锁，本实例
# 就退出（非 0），仍只有一个实例在跑。
mtime_of() { stat -c %Y "$1" 2>/dev/null || date -r "$1" +%s 2>/dev/null || true; }
self_mtime="$(mtime_of "$SELF")"

logline "started (pid $$, interval ${INTERVAL}s, jitter ±${JITTER_PCT}%, select=$SELECT)"
while :; do
    # heartbeat：每轮一行，status.sh 用它判断「调度器活着吗、上次干活是什么时候」。
    logline "alive pid=$$ t=$(date +%s)"

    cur_mtime="$(mtime_of "$SELF")"
    if [ -n "$cur_mtime" ] && [ -n "$self_mtime" ] && [ "$cur_mtime" != "$self_mtime" ]; then
        logline "re-exec (脚本已改动 mtime $self_mtime -> $cur_mtime)，新代码生效"
        trap - TERM INT EXIT
        exec /bin/bash "$SELF"
    fi

    # 抖动后的实际睡眠时长，也算给 heartbeat 用（下一轮能看到「下次该在什么时候」）。
    # 偏移量 = 周期 * JITTER_PCT / JITTER_SCALE；取值区间 [-off, +off]，
    # 所以 (RANDOM % span) - off，span = 2*off+1 是该区间里的整数个数（DERIVED，dimensionless）。
    off=$(( INTERVAL * JITTER_PCT / JITTER_SCALE ))
    if [ "$off" -gt 0 ]; then
        span=$(( 2 * off + 1 ))
        nap=$(( INTERVAL + (RANDOM % span) - off ))
    else
        nap=$INTERVAL
    fi

    # 把 select 和 sleep 都放后台，TERM trap 才能立刻生效（前台子进程会推迟 trap）。
    # 9>&- : 子进程不能继承 lock fd，否则这个 daemon 退出后锁还被孙进程（select）握着。
    GITHUB_ROAD_QUIET=1 GITHUB_ROAD_LOG="$LOG" bash "$SELECT" >>"$LOG" 2>&1 9>&- &
    child=$!
    wait "$child" 2>/dev/null
    child=""
    sleep "$nap" 9>&- &
    child=$!
    wait "$child" 2>/dev/null
    child=""
done

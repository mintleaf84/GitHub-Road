#!/bin/bash
# install.sh -- 安装 GitHub-Road 的 Linux 移植版（不需要 root）。
#
#   1. 编译 libpin.so（getaddrinfo shim）
#   2. 跑一次 select-github-ip.sh 生成 pin 文件（这一步最慢：一轮实测 228-292s，
#      见 --help；`--no-select` 可以跳过它，把选 IP 完全交给下一步的 daemon/cron）
#   3. 在 ~/.bashrc **和** ~/.profile 写一段幂等的激活 hook（按「路径」判重：
#      已有别的路径的 hook 就改写成本机这份，而不是回一句「already present」）
#   4. 装 ~/.local/bin/ghr：不依赖 shell hook 也能用 pin 跑命令
#   5. 装 crontab 自愈（改之前先备份；读不到现有 crontab 就不动它）
#   6. 没有 cron 守护进程在跑时，改走 ensure-running.sh 拉起常驻 daemon（并说明）
#   7. install.sh --check：只体检不改动，回答「装完到底有没有在生效」
#
# 本机实测（2026-12-01）——下面每条 #SRC 都指向这些事实：
#  * 没有 cron 在跑：`pgrep -x cron` 为空，但 /usr/sbin/cron 存在；已装的 `*/30`
#    条目从未执行过 → 自愈不能依赖 cron 是否存在。
#  * daemon 最后一次运行是 2026-10-30 05:52，日志里没有 stopped 记录，lock 里留着
#    已死的 pid 14063；日志空窗 32 天、一次重选都没有 → 08:57 pin 上的 IP 到 10:20 已失效。
#  * 封锁在分钟级抖动（10:20 失败、10:47 正常），单轮择优实测 71s → 周期取 900s。
#  * ~/.bashrc:5 是 Debian 的 `[ -z "$PS1" ] && return`，而 hook 装在 ~/.bashrc:110-118
#    → cron / CI / agent / 任何 `bash -c` 都不会加载 shim；且现存 hook 指向的是仓库里的
#    副本（/root/github-road-linux/skills/…）而不是安装目录（/root/.claude/skills/…）。
#  * 不需要 shim 的第二条通道已验证可用：`git -c http.curloptResolve="github.com:443:ip1,ip2"
#    fetch` 在默认解析器失败时 1s 内完成（git>=2.37，本机 2.43）。择优脚本会把条目记到
#    ~/.hermes/github-road-git-resolve.list，uninstall.sh 从那份列表撤销。
#
# 可重复执行。环境变量（每一项的默认值、单位和出处都写在下面的 CONFIG 块里）：
#   GITHUB_ROAD_PIN                 pin 文件路径（crontab 条目和 shell hook 都会写它）
#   GITHUB_ROAD_LOG                 日志路径（同上）
#   GITHUB_ROAD_SELECT              择优脚本路径（测试/自定义入口）
#   GITHUB_ROAD_CANDIDATES_FILE     已学习 IP 池路径（只用于 --check 后的统计报告，
#                                   与 select-github-ip.sh 同名同默认值）
#   GITHUB_ROAD_INTERVAL            自愈周期，s（默认 900 s；crontab 条目按它折算）
#   GITHUB_ROAD_DAEMON_LOCK         daemon 的 lock 路径（与 daemon / ensure-running /
#                                   status / uninstall 同一个变量）
#   GITHUB_ROAD_GHR_DIR             安装 ghr 的目录（默认 ~/.local/bin；uninstall.sh 读同一个
#                                   变量来撤销，两边必须一致）
#   GITHUB_ROAD_CHECK_STALE_FACTOR  --check 判 pin 过旧的倍数：N×周期（默认 2）
#   GITHUB_ROAD_CRON_MINUTE_SECONDS cron 的最小粒度，s（默认 60；周期小于它就退化成每分钟）
# 另外：本脚本会把这些写进生成的 shell hook / crontab 条目里（是**给它们设置**，不是它
# 自己读）：GITHUB_ROAD_HOME、GITHUB_ROAD_PIN、GITHUB_ROAD_LOG、GITHUB_ROAD_QUIET。
# 命令行 --no-select 跳过初始择优（这是模式开关，不是环境变量）。
set -eu

usage() {
    cat <<'EOF'
usage: install.sh [--check] [--no-select]
  (无参数)  安装 / 重新安装（可重复执行）
  --no-select
            跳过安装时的「初始择优」，把选 IP 完全交给 daemon/cron（下一个周期内会选）。
            要现在就有一个可用 pin，之后自己跑一次 fix-now.sh 即可。
  --check   只体检：文件在不在、hook 是否指向本目录、调度器活不活、pin 新不新；
            不改动任何东西。退出码 0=健康, 1=未安装, 2=装过但不健康。

耗时（别以为卡住了）：默认安装会先跑一轮择优，它要探测每台主机的全部候选 IP。
实测（链路退化、94-97 个候选、并发 8）= 228-292 秒一轮；链路正常时快得多。
等不了就加 --no-select：其余步骤（编译 shim、写 hook、装 ghr、装 crontab、拉起
daemon）都是秒级，选 IP 交给自愈的下一个周期。
EOF
}

MODE=install
# --no-select：不做初始择优。它和 --check 一样是「模式」而不是可调参数，所以在读
# CONFIG 之前就解析完（见 usage() 里为什么必须说清真实耗时）。
SELECT_FIRST=1
for a in "$@"; do
    case "$a" in
        --check) MODE=check ;;
        --no-select) SELECT_FIRST=0 ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'ERROR: 未知参数: %s\n' "$a" >&2; usage; exit 2 ;;
    esac
done

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ============================================================================
# CONFIG —— 本脚本所有可调参数都在这一块：单位（s = 秒，n = 倍数，mode = 文件权限）、
# #SRC: 出处，以及可覆盖它的环境变量名。参数解析在上面（--check 要在读配置之前就能报错）。
# ============================================================================
PIN_FILE="${GITHUB_ROAD_PIN:-$HOME/.hermes/github-pin}"
LOG_FILE="${GITHUB_ROAD_LOG:-$HOME/.hermes/github-road.log}"
# 只为「已学习池有多少个候选 IP」这条报告而读；名字和默认值与 select-github-ip.sh 一致。
CAND_FILE="${GITHUB_ROAD_CANDIDATES_FILE:-$HOME/.hermes/github-candidates}"
SELECT="${GITHUB_ROAD_SELECT:-$HERE/select-github-ip.sh}"   # 覆盖仅用于测试/自定义
SO="$HERE/libpin.so"          # DERIVED: 与本脚本同目录
SRC="$HERE/libpin.c"          # DERIVED: 同上
DAEMON="$HERE/github-road-daemon.sh"      # DERIVED
ENSURE="$HERE/ensure-running.sh"          # DERIVED
STATUS="$HERE/status.sh"                  # DERIVED
GHR_SRC="$HERE/ghr"                       # DERIVED
GHR_DIR="${GITHUB_ROAD_GHR_DIR:-$HOME/.local/bin}"  #SRC: 用户自己的 PATH 里唯一「任何 shell 都能看到」的标准位置，不需要 root；uninstall.sh 读同一个变量来撤销
GHR_MODE=755                              # mode: 可执行脚本（owner rwx + 其他人 rx）
GHR_DEST="$GHR_DIR/ghr"                   # DERIVED
BASHRC="$HOME/.bashrc"                    #SRC: Debian 的交互 shell 入口；它的 hook 在第 110-118 行而第 5 行是交互守卫 → 见文件头
PROFILE="$HOME/.profile"                  #SRC: login shell（含很多 CI/容器入口）走的那条路
MARK="github-road-linux"                  # hook / crontab 块的标记：与 uninstall.sh 必须是同一个字符串，所以不开放成环境变量（两边各改一次 = 撤不掉）
LOCK="${GITHUB_ROAD_DAEMON_LOCK:-$HOME/.hermes/.github-road-daemon.lock}"
#SRC: 900s = github-road-daemon.sh 的默认周期（分钟级抖动 + 单轮 71s + 32 天静默死亡）。
INTERVAL="${GITHUB_ROAD_INTERVAL:-900}"   # s
#SRC: 2× = 允许漏一轮（一轮择优实测 71s，机器忙/网络差时会拖慢），但不允许漏两轮。
CHECK_STALE_FACTOR="${GITHUB_ROAD_CHECK_STALE_FACTOR:-2}"   # n ×周期
#SRC: cron 的粒度是 1 分钟，所以 900s 的周期在 crontab 里就是 */15；小于 60s 只能每分钟。
CRON_MINUTE_SECONDS="${GITHUB_ROAD_CRON_MINUTE_SECONDS:-60}"   # s / cron 的最小时间单位

log() { printf '[install] %s\n' "$*"; }
note() { printf '[install] %s\n' "$*" >&2; }

# ---------------------------------------------------------------- 共用小工具
marker_in() { grep -q ">>> ${MARK} >>>" "$1" 2>/dev/null; }

# hook 块是否指向「这一份」文件（判重按路径，不按 marker）。
block_points_here() {
    [ -f "$1" ] || return 1
    sed -n "/# >>> ${MARK} >>>/,/# <<< ${MARK} <<</p" "$1" 2>/dev/null |
        grep -qF "GITHUB_ROAD_HOME=\"$HERE\""
}

target_of() { # 解析 symlink：sed -i/`> file` 会替换软链接本身，要改它指向的文件
    if [ -L "$1" ]; then
        t="$(readlink -f "$1" 2>/dev/null || true)"
        [ -n "$t" ] || { note "无法解析软链接: $1"; return 1; }
        printf '%s' "$t"
    else
        printf '%s' "$1"
    fi
}

# 把 shell hook 写进 $1（~/.bashrc 或 ~/.profile）。成功一律返回 0（改动了哪个文件
# 已经在里面打印），只有真出错返回 1。
install_hook() {
    hf="$1"
    tgt="$(target_of "$hf")" || return 1
    if marker_in "$hf"; then
        if block_points_here "$hf"; then
            log "$hf: hook 已存在且指向 $HERE - 未改动"
            return 0
        fi
        # 关键修复：已有 hook 指向别的路径（本机就是这种：它指向仓库副本），
        # 必须改写成本机这份，而不是回一句 "already present"。
        tmp="$(mktemp)"
        sed "/# >>> ${MARK} >>>/,/# <<< ${MARK} <<</d" "$tgt" >"$tmp"
        append_hook "$tmp"
        cat "$tmp" >"$tgt"   # 用 `>` 而不是 `sed -i`：保留原 inode/权限/软链接
        rm -f "$tmp"
        log "$hf: 原 hook 指向别处 -> 已改写为 $HERE"
        return 0
    fi
    append_hook "$tgt"
    log "$hf: 已追加激活 hook -> $HERE"
    return 0
}

append_hook() { # $1 = 要追加到的文件
    # 这段必须在 sh/dash 里也成立（~/.profile 常被 /bin/sh 读）。只在这台机器上文件
    # 真存在时才改环境；同时把 ~/.local/bin 加进 PATH，让 ghr 可用。
    {
        printf '\n# >>> %s >>>\n' "$MARK"
        printf '# 由 install.sh 生成；改路径请重跑 install.sh（见 files/gh-road-env.sh）\n'
        printf 'GITHUB_ROAD_HOME="%s"\n' "$HERE"
        printf 'GITHUB_ROAD_PIN="%s"\n' "$PIN_FILE"
        printf 'case ":${PATH:-}:" in *":%s:"*) ;; *) PATH="%s${PATH:+:$PATH}" ;; esac\n' \
            "$GHR_DIR" "$GHR_DIR"
        printf 'export GITHUB_ROAD_HOME GITHUB_ROAD_PIN PATH\n'
        printf 'if [ -f "$GITHUB_ROAD_HOME/libpin.so" ] && [ -f "$GITHUB_ROAD_PIN" ]; then\n'
        printf '    case ":${LD_PRELOAD:-}:" in\n'
        printf '        *":$GITHUB_ROAD_HOME/libpin.so:"*) ;;\n'
        printf '        *) LD_PRELOAD="$GITHUB_ROAD_HOME/libpin.so${LD_PRELOAD:+:$LD_PRELOAD}" ;;\n'
        printf '    esac\n'
        printf '    export LD_PRELOAD\n'
        printf 'fi\n'
        printf '# <<< %s <<<\n' "$MARK"
    } >>"$1"
}

cron_is_running() {
    if ps -e 2>/dev/null | grep -qiE '[c]rond?$'; then return 0; fi
    if command -v systemctl >/dev/null 2>&1 &&
       { systemctl is-active --quiet cron 2>/dev/null ||
         systemctl is-active --quiet crond 2>/dev/null; }; then return 0; fi
    return 1
}

# lock 第一行是 daemon 写的 "<pid> <interval> <path>"；没有就用配置/默认值。
effective_interval() {
    it="$(awk 'NR==1{print $2; exit}' "$LOCK" 2>/dev/null || true)"
    case "${it:-}" in ''|*[!0-9]*) it="$INTERVAL" ;; esac
    printf '%s' "$it"
}

pin_age_ok() { # $1 = 周期秒 -> 0 表示 pin 不比 CHECK_STALE_FACTOR×周期更旧
    [ -f "$PIN_FILE" ] || return 1
    mt="$(stat -c %Y "$PIN_FILE" 2>/dev/null || date -r "$PIN_FILE" +%s 2>/dev/null || echo 0)"
    now="$(date +%s)"
    # 倍数与出处在 CONFIG；周期没传就用 INTERVAL（同一个默认值，不再写第二份 900）。
    [ $(( now - mt )) -le $(( CHECK_STALE_FACTOR * ${1:-$INTERVAL} )) ]
}

# ------------------------------------------------------------------ --check
if [ "$MODE" = check ]; then
    installed=0
    for f in "$BASHRC" "$PROFILE"; do
        marker_in "$f" && installed=1
    done
    [ -x "$GHR_DEST" ] && installed=1
    if [ "$installed" = 0 ]; then
        printf '[check] not installed（未安装）：%s 和 %s 里没有 "%s" 的 hook，也没有 %s\n' \
            "$BASHRC" "$PROFILE" "$MARK" "$GHR_DEST"
        printf '[check] 提示：跑 install.sh 安装。（libpin.so / pin 文件即使还在，也不算已安装）\n'
        exit 1
    fi

    bad=0
    for f in "$BASHRC" "$PROFILE"; do
        if marker_in "$f"; then
            if block_points_here "$f"; then
                printf '[check] OK   hook %s -> %s\n' "$f" "$HERE"
            else
                printf '[check] !!   hook %s 指向别的路径（不是 %s）- 重跑 install.sh 会改写\n' "$f" "$HERE"
                bad=1
            fi
        else
            printf '[check] ..   %s 里没有 hook（.bashrc 有交互守卫，login shell 需要这个）\n' "$f"
        fi
    done
    for need in "$SO" "$SELECT" "$DAEMON" "$ENSURE" "$STATUS"; do
        if [ -f "$need" ]; then
            printf '[check] OK   文件 %s\n' "$need"
        else
            printf '[check] !!   缺少 %s\n' "$need"
            bad=1
        fi
    done
    if [ -x "$GHR_DEST" ]; then
        # ghr 是「复制 + 写死技能目录」装的，所以同样要按路径核对（与 hook 的判重口径一致）。
        if grep -qF "GHR_FILES_DEFAULT=\"$HERE\"" "$GHR_DEST"; then
            printf '[check] OK   %s -> %s\n' "$GHR_DEST" "$HERE"
        else
            printf '[check] !!   %s 里的技能目录不是 %s - 重跑 install.sh 会改写\n' "$GHR_DEST" "$HERE"
            bad=1
        fi
    else
        printf '[check] !!   缺少 %s（重跑 install.sh）\n' "$GHR_DEST"
        bad=1
    fi

    it="$(effective_interval)"
    sched=""
    if cron_is_running; then sched="cron"; fi
    if out="$(sh "$ENSURE" --check 2>&1)"; then
        printf '[check] OK   调度器 %s（%s）\n' "${sched:-daemon}" "$out"
    else
        if [ -n "$sched" ]; then
            printf '[check] OK   调度器 %s（daemon 未运行，属正常）\n' "$sched"
        else
            printf '[check] !!   没有任何调度器：cron 不在跑，daemon 也不在跑 -> sh %s\n' "$ENSURE"
            bad=1
        fi
    fi

    if pin_age_ok "$it"; then
        printf '[check] OK   pin %s（在 %s×%ss 内）\n' "$PIN_FILE" "$CHECK_STALE_FACTOR" "$it"
    else
        printf '[check] !!   pin 过期或不存在：%s（阈值 %s×%ss）-> sh %s 或 bash %s\n' \
            "$PIN_FILE" "$CHECK_STALE_FACTOR" "$it" "$ENSURE" "$HERE/fix-now.sh"
        bad=1
    fi

    if [ "$bad" = 0 ]; then
        printf '[check] 结论：安装完好。\n'
        exit 0
    fi
    printf '[check] 结论：装过但不健康（见上面 !! 行）。\n'
    exit 2
fi

# -------------------------------------------------------------------- 安装
FAIL=0        # 任何「真失败」都置 1；结尾统一按它决定退出码（成功必须是 0）
command -v gcc  >/dev/null || { echo "ERROR: gcc not found (needed once to build libpin.so)"; exit 1; }
command -v curl >/dev/null || { echo "ERROR: curl not found"; exit 1; }

# 1. build the shim -----------------------------------------------------------
log "building libpin.so"
gcc -shared -fPIC -O2 -Wall -o "$SO" "$SRC" -ldl
if ! env LD_PRELOAD="$SO" true >/dev/null 2>&1; then
    note "ERROR: libpin.so sanity check failed"
    exit 1
fi
log "libpin.so built and sanity-checked"

# 2. initial IP selection -----------------------------------------------------
# 真实成本见 usage()：一轮择优要探测每台主机的全部候选 IP，链路退化时实测 228-292s
# （出处在 select-github-ip.sh 的文件头）。这一步失败**不算安装失败**：hook、ghr、
# crontab、daemon 都已经装好了，自愈会在下一个周期自己补上 pin —— 所以这里只记录状态
# （NO_PIN），由结尾统一报告并给出下一步，而不是把安装判为失败。
if [ "$SELECT_FIRST" = 0 ]; then
    log "--no-select: 跳过初始择优，选 IP 完全交给 daemon/cron（下一个周期 ${INTERVAL}s 内会跑）"
else
    log "selecting initial GitHub IPs（要探测每台主机的全部候选 IP；链路退化时实测 228-292s"
    log "一轮，这不是卡住了；不想等就重跑 install.sh --no-select）"
    if ! GITHUB_ROAD_PIN="$PIN_FILE" GITHUB_ROAD_LOG="$LOG_FILE" bash "$SELECT"; then
        if [ -f "$PIN_FILE" ]; then
            note "警告: 择优失败（$SELECT），已沿用上一轮的 pin（$PIN_FILE）；先看 sh $STATUS"
        fi
    fi
fi
# 「现在到底有没有可用 pin」只在这里判一次：跳过择优、择优失败、以及「退出 0 但一条都没
# pin 上」是同一个结果，都必须说出来并给下一步。
NO_PIN=0
if ! { [ -f "$PIN_FILE" ] && grep -qvE '^[[:space:]]*(#|$)' "$PIN_FILE" 2>/dev/null; }; then
    if [ "$SELECT_FIRST" = 0 ]; then
        note "警告: $PIN_FILE 里没有任何可用地址（本次用 --no-select 跳过了初始择优）"
    else
        note "警告: 初始择优没有产出任何可用地址（$PIN_FILE）"
    fi
    NO_PIN=1
fi

# 3. shell hooks（bashrc + profile，按路径判重） ------------------------------
#SRC: 本机 .bashrc 的 hook 在第 110-118 行，而第 5 行是 `[ -z "$PS1" ] && return`
#      → 只装 .bashrc 等于「cron / CI / agent 里永远不生效」；.profile 是 login shell
#      （含很多 CI/容器入口）走的那条路，两边都要有。
for f in "$BASHRC" "$PROFILE"; do
    if ! install_hook "$f"; then note "ERROR: 处理 $f 失败（未改动它）"; FAIL=1; fi
done

# 4. ghr：不依赖 shell hook 的用法 --------------------------------------------
#SRC: 上面那条事实说明「靠 shell 加载 shim」在这类机器上不可靠；ghr 直接把
#      LD_PRELOAD/GITHUB_ROAD_PIN 套在子命令上，任何 shell 都能用。
if [ -f "$GHR_SRC" ]; then
    mkdir -p "$GHR_DIR"
    # 把这份技能目录写死进安装的副本：~/.local/bin/ghr 从此与本次安装的副本绑定。
    sed_here=${HERE//|/\\|}
    tmp="$GHR_DEST.tmp.$$"
    if sed "s|__GITHUB_ROAD_FILES_DIR__|$sed_here|" "$GHR_SRC" >"$tmp" && chmod "$GHR_MODE" "$tmp" && mv -f "$tmp" "$GHR_DEST"; then
        log "$GHR_DEST 已安装（用法：ghr <命令…>，ghr --doctor）"
    else
        rm -f "$tmp"
        note "ERROR: 无法安装 $GHR_DEST（权限？）"
        FAIL=1
    fi
else
    note "ERROR: 缺少 $GHR_SRC，无法安装 ghr"
    FAIL=1
fi

# 5. crontab auto-heal（改前备份；读不到就不动） ------------------------------
# 有 crontab(1) 就写这条：cron 不在跑时它是惰性的，但装了无害，且以后机器上出现 cron
# 就自动生效；真正「现在就有效」的自愈由下一步的 daemon 保证。
# Quote one value for the /bin/sh command line in crontab; cron also gives %
# special meaning, so escape it before the shell sees the quoted string.
cron_quote() {
    local s=${1//%/\\%}
    s=${s//\'/\'\\\'\'}
    printf "'%s'" "$s"
}
# cron 的最小粒度与出处见 CONFIG（CRON_MINUTE_SECONDS）：900s 的周期在 crontab 里就是
# */15；周期比一个 cron 单位还短时就只能每分钟。
if [ "$INTERVAL" -lt "$CRON_MINUTE_SECONDS" ]; then CRON_SCHED="* * * * *"; else CRON_SCHED="*/$(( INTERVAL / CRON_MINUTE_SECONDS )) * * * *"; fi
CRON_LINE="$CRON_SCHED GITHUB_ROAD_PIN=$(cron_quote "$PIN_FILE") GITHUB_ROAD_LOG=$(cron_quote "$LOG_FILE") GITHUB_ROAD_QUIET=1 /bin/bash $(cron_quote "$SELECT") >/dev/null 2>&1"

CRON_FAIL=0
if ! command -v crontab >/dev/null 2>&1; then
    log "这台机器没有 crontab(1)：跳过 crontab 自愈（后面用 daemon）"
elif ! CUR="$(crontab -l 2>/dev/null)"; then
    # 区分「用户根本没有 crontab」和「读取失败」：前者可以继续（下面新建），
    # 后者绝不能覆盖 —— 原来的 `|| true` + `crontab -` 会把用户的整份 crontab
    # 换成只剩 marker 块。
    if crontab -l 2>&1 | grep -qi 'no crontab for'; then
        CUR=""
        log "当前用户还没有 crontab：新建"
    else
        note "ERROR: crontab -l 失败：为避免覆盖你原有的 crontab，本次不动 crontab（保持原样）。"
        note "       （原内容保持原样；如需自愈请用 daemon：sh $ENSURE）"
        CRON_FAIL=1
    fi
else
    # 备份 + 逐字保留原内容（旧版把空行也 grep -v 掉了）。
    BK="$HOME/.hermes/crontab.before-$(date -u +%Y%m%dT%H%M%SZ)"
    mkdir -p "$(dirname "$BK")" 2>/dev/null || true
    if printf '%s\n' "$CUR" >"$BK" 2>/dev/null; then
        log "已备份当前 crontab -> $BK"
    else
        note "ERROR: 无法写备份 $BK：不动 crontab"
        CRON_FAIL=1
    fi
fi
if [ "$CRON_FAIL" = 0 ] && command -v crontab >/dev/null 2>&1; then
    NEW="$(printf '%s\n' "$CUR" | sed "/# >>> ${MARK} >>>/,/# <<< ${MARK} <<</d")"
    if {
            if [ -n "$NEW" ]; then printf '%s\n' "$NEW"; fi
            printf '# >>> %s >>>\n' "$MARK"
            printf '%s\n' "$CRON_LINE"
            printf '# <<< %s <<<\n' "$MARK"
        } | crontab -; then
        log "crontab 自愈条目已安装（$CRON_SCHED 重选一次 IP）"
    else
        note "ERROR: 写入 crontab 失败（你的 crontab 未改动，备份见 ~/.hermes/crontab.before-*）"
        CRON_FAIL=1
    fi
fi

# 6. cron 真的在跑吗？不在就跑起来，而不是只警告 ----------------------------
#SRC: 本机就是这种机器：/usr/sbin/cron 存在、crontab 条目也装好了，但没有任何 cron
#      进程在跑，那条目 3 年多没执行过一次。只警告等于什么都没发生。
if cron_is_running; then
    log "检测到 cron 守护进程 - crontab 条目会真的执行（不需要 daemon）"
else
    note "未检测到 cron/crond 在跑（本机实测如此）→ 改用常驻 daemon 自愈。"
    if out="$(sh "$ENSURE" 2>&1)"; then
        dpid="$(printf '%s\n' "$out" | sed -n 's/.*pid=\([0-9]*\).*/\1/p')"
        log "常驻 daemon：$out"
        log "以后停止它：kill -TERM ${dpid:-<pid>}   重开：sh $ENSURE   日志：$LOG_FILE"
    else
        note "ERROR: 常驻 daemon 起不来：$out"
        FAIL=1
    fi
fi

# 结果与退出码：成功必须 0，真失败必须非 0。旧版结尾的 `[ -f x ] && printf …` 在
# set -e 下会把一次成功的安装变成非 0（或在文件不存在时提前退出）。
# 「现在还没有可用 pin」（NO_PIN）**不**算这里的失败：安装该做的都做完了，缺的 pin 由
# fix-now.sh 或自愈的下一个周期补上 —— 它只改变结尾的报告，不改退出码。
rc=0
[ "$FAIL" = 0 ] || rc=1
[ "$CRON_FAIL" = 0 ] || rc=1

log "done."
# 「没有可用 pin」不是安装失败：hook / ghr / crontab / daemon 都装好了，自愈会在下一个
# 周期自己补上。但必须明确说出来并给出下一步，不能让人以为已经好了。
if [ "$NO_PIN" = 1 ]; then
    note "已安装但还没有可用的 pin（$PIN_FILE）-> 现在就要：bash $HERE/fix-now.sh"
    note "  或什么都不做：自愈会在下一个周期（${INTERVAL}s 内）自己重选；只想看现状：sh $STATUS"
fi
log "activate now:  source ~/.profile && source ~/.bashrc   （或开新 shell）"
log "verify:        ghr curl -sI https://github.com | head -1    或    sh $STATUS"
if [ -f "$PIN_FILE" ]; then
    sed 's/^/[pin] /' "$PIN_FILE"
fi
if [ -f "$CAND_FILE" ]; then
    printf '[learned] %s 个已验证候选 IP 已沉淀到 %s（每轮择优自动更新，可手工追加）\n' \
        "$(grep -vc '^#' "$CAND_FILE")" "$CAND_FILE"
fi
if [ "$rc" != 0 ]; then
    note "安装未完全成功：见上面 ERROR 行（未改动的部分保持原样）。"
    exit "$rc"
fi
exit 0

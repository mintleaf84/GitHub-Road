#!/bin/bash
# fix-now.sh -- 一次性修复 + 真正验证：重选 IP，然后检查「客户端实际会连到谁」。
#
# 退出码：0 = 验证通过（web 与 git 端点都由 pin 上的地址应答）；非 0 = 择优失败 /
#         没有 pin 上任何可用 IP / 验证不通过（包括没有 git 可验）。旧版会「跳过 git
#         检查」还报成功。
#         唯一需要说明的情形：已有择优进程在跑、等待到点 -> **本次没有重新择优**。
#         这时会用 [!!] 明确说出来（绝不装作重选过），退出码仍按验证结果给：验证通过
#         = 现在这份 pin 确实可用，这个事实不会因为「没重选」而改变。
#
# 环境变量（每一项的默认值、单位和出处都写在下面的 CONFIG 块里，这里只列名字）：
#   GITHUB_ROAD_PIN                     pin 文件路径（默认 ~/.hermes/github-pin）
#   GITHUB_ROAD_SELECT                  择优脚本路径（测试/自定义入口）
#   GITHUB_ROAD_SO                      libpin.so 路径（默认同目录 libpin.so，与 status.sh/ghr 同名）
#   GITHUB_ROAD_VERIFY_REPO             验证用的公开仓库（默认 octocat/Hello-World）
#   GITHUB_ROAD_VERIFY_CONNECT_TIMEOUT  验证请求的 curl 连接超时，s（默认 5 s）
#   GITHUB_ROAD_VERIFY_MAX_TIME         验证 web 根的 curl 总超时，s（默认 8 s）
#   GITHUB_ROAD_VERIFY_GIT_MAX_TIME     验证 git 端点的 curl 总超时，s（默认 10 s）
#   GITHUB_ROAD_VERIFY_GIT_PKT_BYTES    判定「是不是 git 服务宣告」时读取的字节数（默认 64 B）
#   GITHUB_ROAD_VERIFY_PREVIEW_BYTES    失败时打印响应前多少字节给人看（默认 120 B）
#   GITHUB_ROAD_VERIFY_MIN_DEPTH        pin 里每台主机少于几个 IP 就警告「无失败转移」（默认 2）
#   GITHUB_ROAD_SELECT_LOCK_WAIT        调用择优脚本时，为「已有一个择优在跑」最多再等多久（默认 120 s）
# 注意：这里的超时与 select-github-ip.sh 的 GITHUB_ROAD_CONNECT_TIMEOUT / GITHUB_ROAD_MAX_TIME
# 是**两套**参数（探测 vs 一次真实客户端请求），默认值不同，所以名字也不同。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ============================================================================
# CONFIG —— 本脚本所有可调参数都在这一块：单位（s = 秒，B = 字节）、#SRC: 出处，
# 以及可覆盖它的环境变量名。这里没有派生参数。
# ============================================================================
SO="${GITHUB_ROAD_SO:-$HERE/libpin.so}"
PIN_FILE="${GITHUB_ROAD_PIN:-$HOME/.hermes/github-pin}"
SELECT="${GITHUB_ROAD_SELECT:-$HERE/select-github-ip.sh}"
#SRC: 验证走的是「真实客户端路径」：git 的 smart-HTTP 端点 …/<repo>.git/info/refs?
#      service=git-upload-pack，它和 web 根是两条不同的代码路径（实测有 IP 只回根路径）。
#      octocat/Hello-World 是 GitHub 官方示例仓库，长期存在、匿名可读。
VERIFY_REPO="${GITHUB_ROAD_VERIFY_REPO:-octocat/Hello-World}"
#SRC: 直连正常时本机 <1s 完成，被拦时 5s 内就能判定失败；沿用现有超时（5s 连接 / 8s 总），
#      git 端点响应体更大，给 10s。
CONNECT_TIMEOUT="${GITHUB_ROAD_VERIFY_CONNECT_TIMEOUT:-5}"    # s
MAX_TIME="${GITHUB_ROAD_VERIFY_MAX_TIME:-8}"                  # s，web 根
GIT_MAX_TIME="${GITHUB_ROAD_VERIFY_GIT_MAX_TIME:-10}"         # s，git 端点
#SRC: law: git 的服务宣告是响应体的第一个 pkt-line —— "<4位十六进制长度># service=git-upload-pack"，
#      64 字节足够覆盖它，不需要把整份宣告下载下来。
VERIFY_GIT_PKT_BYTES="${GITHUB_ROAD_VERIFY_GIT_PKT_BYTES:-64}"   # B
#SRC: 失败时要让人一眼看出这个 IP 到底回了什么（stub "OK" / GitHub 的 HTML 错误页），
#      120 B 足够分辨这几种，又不会刷屏。
VERIFY_PREVIEW_BYTES="${GITHUB_ROAD_VERIFY_PREVIEW_BYTES:-120}"  # B
#SRC: 实测（2026-12-01）：pin 里两个 IP 时 curl/git 会自动失败转移到第二个，只有一个 IP
#      时直接失败 —— 所以「深度 < 2」必须警告，这正是 pin 保住会话的方式。
VERIFY_MIN_DEPTH="${GITHUB_ROAD_VERIFY_MIN_DEPTH:-2}"          # n 个 IP/主机
#SRC: 择优脚本的默认行为是「已有择优在跑就跳过并退出 0」（给 cron/daemon 用的），而
#      fix-now 要的就是「现在真的重选一次」，所以这里显式要等待语义。120s 是一个**故意**
#      选的值，不是随手写的：一轮择优在退化链路上实测 228-292s（见 select-github-ip.sh 的
#      成本注释），等满最坏情况会让这条「马上修好给我看」的命令挂住 5 分钟；120s 足够覆盖
#      链路正常时的一轮，等不到就明确说「本次没有重新择优」（见下面的 LOCK_BUSY_TOKEN），
#      而不是装作重选过。要等更久就调大这个值。
SELECT_LOCK_WAIT="${GITHUB_ROAD_SELECT_LOCK_WAIT:-120}"        # s，为上一个择优进程让路的上限
# 与 select-github-ip.sh 里同名常数是同一个字符串：lock 忙时 select 退出码仍是 0，
# 只有消息里带这个标记，所以只能靠它判断「这次到底有没有重选」。两边要一起改。
LOCK_BUSY_TOKEN="lock-busy"
# 失败提示里建议的重试参数：这是给**择优脚本**的 GITHUB_ROAD_GIT_PROBES 的建议值
# （比它的默认 3 更严），不是本脚本的行为参数；写在这里以免提示语里出现裸数字。
GIT_PROBES_RETRY_HINT=5

no_git=0
fail=0

[ -f "$SO" ] || { echo "libpin.so missing - run install.sh first" >&2; exit 1; }
[ -f "$SELECT" ] || { echo "找不到择优脚本: $SELECT" >&2; exit 1; }

# 1. 重选一次，并**保留**它的退出码（旧版直接丢弃）。 --------------------------
# 这里必须**显式**要求「等锁」：select 的默认行为是「已有择优在跑就跳过并退出 0」
# （那是给 cron/daemon 用的，调度器绝不能把一轮又一轮堆起来），而 fix-now 的全部意义
# 就是现在真的重选一次。等待预算见 CONFIG 的 SELECT_LOCK_WAIT。
# 等不到锁时 select 按设计退出 0 —— 退出码分不出「重选过」和「没重选」，所以只能核它
# 消息里的 lock-busy 标记；核到就直接说清楚，不能装作重试过了。
echo "[fix] 重新择优: $SELECT（最多再等 ${SELECT_LOCK_WAIT}s，让已在跑的择优结束）"
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
GITHUB_ROAD_LOCK_WAIT="$SELECT_LOCK_WAIT" /bin/bash "$SELECT" 2>&1 | tee "$TMPD/sel"
sel_rc=${PIPESTATUS[0]}
sel_skipped=0
if grep -qiF "$LOCK_BUSY_TOKEN" "$TMPD/sel" 2>/dev/null; then
    sel_skipped=1
    echo "[!!] 本次**没有**重新择优：已有择优进程在跑，等了 ${SELECT_LOCK_WAIT}s 仍没拿到锁。" >&2
    echo "     下面验证的是当前这份 pin（不是新选的）。等那个进程结束后再跑一次，" >&2
    echo "     或用更大的 GITHUB_ROAD_SELECT_LOCK_WAIT 再跑。" >&2
fi
if [ "$sel_rc" != 0 ]; then
    echo "[!!] 择优脚本本身失败（exit $sel_rc）：pin 可能还是旧的" >&2
    fail=1
fi

# 2. pin 摘要：每台主机几条、多深。#SRC: 实测两 IP 列表时 curl/git 会自动失败转移到第二个，
#    只有一个 IP 时直接失败 —— 「深度」就是保住会话的东西，所以 depth=1 必须警告。
echo "[fix] pin 摘要 ($PIN_FILE):"
if [ ! -f "$PIN_FILE" ] || [ "$(awk '!/^#/ && NF >= 2 { n++ } END { print n + 0 }' "$PIN_FILE")" = "0" ]; then
    echo "[!!] pin 里没有任何可用 IP：本次修复没有产出可用地址（DNS 回退）" >&2
    exit 1
fi
awk -v min_depth="$VERIFY_MIN_DEPTH" '!/^#/ && NF >= 2 { c[$1]++; if (c[$1] > mx[$1]) mx[$1] = c[$1]; s[$1] = s[$1] " " $2 }
     END {
         for (h in c) {
             printf "  %-28s %d 个 IP  深度=%d%s\n", h, c[h], c[h], (c[h] < min_depth ? "   <-- 只有 1 个，无失败转移" : "")
             if (c[h] < min_depth) warn = 1
         }
         if (warn) print "  [!!] 有主机只有 1 个 IP：一次抖动就会断；重试或加大 GITHUB_ROAD_TOP_K"
     }' "$PIN_FILE"

pinned_ips() { # $1 = host -> 该主机 pin 里的 IP，一行一个
    awk -v h="$1" '!/^#/ && $1 == h { print $2 }' "$PIN_FILE"
}

# 3. 通过 shim 直接请求 web 根，并核对「连到的 IP 是不是 pin 里的」。 ----------
# #SRC: 这一步是关键修复：旧版只看 HTTP 200，而 pin 完全没生效时（shim 没加载 / 走了代理）
#       也一样回 200，脚本照样报成功。%{remote_ip} 必须落在 pin 列表里，才算 pin 生效。
echo "[verify] through the shim (direct, proxy ignored):"
meta="$(
    env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY \
        LD_PRELOAD="$SO" GITHUB_ROAD_PIN="$PIN_FILE" \
        curl -s -o /dev/null --noproxy '*' \
        --connect-timeout "$CONNECT_TIMEOUT" --max-time "$MAX_TIME" \
        -w '%{http_code}|%{remote_ip}|%{content_type}|%{size_download}' \
        https://github.com
)" || true
IFS='|' read -r code rip ctype size <<META
$meta
META
printf '  https://github.com -> HTTP %s ip=%s type=%s bytes=%s\n' \
    "${code:-000}" "${rip:-}" "${ctype:-}" "${size:-0}"
if [ "${code:-000}" != "200" ]; then
    echo "[!!] web 根请求失败（期望 200）" >&2
    fail=1
elif [ -z "${rip:-}" ]; then
    echo "[!!] 拿不到 remote_ip，无法证明走的是 pin" >&2
    fail=1
elif ! pinned_ips github.com | grep -qxF "${rip}"; then
    echo "[!!] 连到的 ${rip} 不在 github.com 的 pin 列表里 -> pin 根本没生效：" >&2
    echo "     多半是 shim 没加载（非交互 shell 的 PS1 守卫）或走了代理/DNS" >&2
    echo "     用 ghr <命令> 或 source $HERE/gh-road-env.sh，再看 sh $HERE/status.sh" >&2
    fail=1
elif ! printf '%s' "${ctype:-}" | grep -q '^text/html'; then
    # 状态码 200 + 非 HTML = 负载均衡健康检查端点（实测存在这种 IP），不是 GitHub。
    echo "[!!] 200 但 Content-Type 是 ${ctype}（不是 text/html）-> pin 到了一个只会回 stub 的地址" >&2
    fail=1
fi

# 4. git 的 smart-HTTP 端点（GET / 200 不能证明 git 能用）。 -------------------
body="$TMPD/body"; hdr="$TMPD/hdr"; meta2="$TMPD/meta2"
echo "[verify] git smart-HTTP endpoint through the shim:"
env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY \
    LD_PRELOAD="$SO" GITHUB_ROAD_PIN="$PIN_FILE" \
    curl -s --noproxy '*' --connect-timeout "$CONNECT_TIMEOUT" --max-time "$GIT_MAX_TIME" \
    -D "$hdr" -o "$body" \
    -w '%{http_code}|%{remote_ip}|%{content_type}' \
    "https://github.com/${VERIFY_REPO}.git/info/refs?service=git-upload-pack" >"$meta2" || true
IFS='|' read -r gcode grip gctype <<META
$(cat "$meta2")
META
printf '  /info/refs?service=git-upload-pack -> HTTP %s ip=%s type=%s bytes=%s\n' \
    "${gcode:-000}" "${grip:-}" "${gctype:-}" "$(wc -c <"$body" | tr -d ' ')"
# 真正的服务宣告是 pkt-line："<4位十六进制长度># service=git-upload-pack"。
if [ "${gcode:-000}" != "200" ]; then
    echo "[!!] git 端点没返回 200" >&2
    fail=1
elif ! head -c "$VERIFY_GIT_PKT_BYTES" "$body" | grep -qE '^00[0-9a-f]{2}# service=git-upload-pack'; then
    echo "[!!] 200 但响应不是 git 服务宣告（前 ${VERIFY_GIT_PKT_BYTES} 字节如下）-> 这个 IP 不服务 git 协议：" >&2
    head -c "$VERIFY_PREVIEW_BYTES" "$body" | sed 's/^/    /' >&2
    echo "     (部分网络会伪造它) retry: GITHUB_ROAD_GIT_PROBES=$GIT_PROBES_RETRY_HINT bash $SELECT" >&2
    fail=1
elif [ -n "${grip:-}" ] && ! pinned_ips github.com | grep -qxF "${grip}"; then
    echo "[!!] git 端点连到的 ${grip} 不在 pin 列表里" >&2
    fail=1
fi

# 5. 真客户端路径：git 自己走一遍。（c）没有 git 绝不能静默跳过 —— 要说明并失败。
if ! command -v git >/dev/null 2>&1; then
    echo "[!!] 这台机器没有 git，无法验证最关键的一条（git over HTTPS）。这不是「跳过」，是失败：" >&2
    echo "     装了 git 之后重跑本脚本；或先用 status.sh 看其余各项。" >&2
    no_git=1
    fail=1
else
    echo "[verify] git ls-remote through the shim (repo: $VERIFY_REPO):"
    git_err="$TMPD/git_err"
    if env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY \
        LD_PRELOAD="$SO" GITHUB_ROAD_PIN="$PIN_FILE" \
        git -c http.proxy= -c https.proxy= -c credential.helper= \
        ls-remote --heads "https://github.com/${VERIFY_REPO}.git" >/dev/null 2>"$git_err"; then
        echo "  git ls-remote -> OK"
    else
        sed 's/^/  /' "$git_err" >&2
        echo "[!!] git 仍然失败：pin 上的地址能答 GET /，但不服务 git 端点" >&2
        echo "     retry: GITHUB_ROAD_GIT_PROBES=$GIT_PROBES_RETRY_HINT bash $SELECT" >&2
        fail=1
    fi
fi

# 结论。sel_skipped 不参与判定「成功/失败」：验证通过说明**当前** pin 确实可用，
# 这个事实不会因为「本次没重选」而改变；但必须把它说出来，不能装作重选过。
if [ "$fail" = 0 ]; then
    if [ "$sel_skipped" = 1 ]; then
        echo "[fix] 通过（但本次**没有**重新择优：锁被另一个择优进程占着，等了 ${SELECT_LOCK_WAIT}s）。"
        echo "      验证的是当前 pin：它现在可用。要换一批地址就等那个进程结束后再跑。"
    else
        echo "[fix] 通过：pin 生效、web 与 git 端点都由 pin 上的地址应答。"
    fi
    exit 0
fi
[ "$no_git" = 1 ] && echo "[fix] 结论：无 git 可验，按失败处理（见上）。" >&2
exit 1

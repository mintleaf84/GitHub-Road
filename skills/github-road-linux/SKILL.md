---
name: github-road-linux
description: 让普通用户（无需 root、无需自建代理）在中国大陆的 Linux 机器上稳定访问 GitHub。用 getaddrinfo 的 LD_PRELOAD shim 替代 hosts 改写（免 root），用"实测择优 + 常驻自愈"替代计划任务，每台主机 pin 多个 IP 供客户端失败转移，并补三层客户端接法：shim（curl/git）、git 原生 http.curloptResolve、以及可选的本地 CONNECT 代理（覆盖 gh 等 Go 程序）。当用户说"Linux 上 GitHub 打不开/连不上/DNS 指向的 IP 是黑洞/连接被 reset"、"gh api 能用但 git push 失败"、"需要 git push 到 GitHub 官网但 SSH 被墙"、或想把 GitHub-Road 用到服务器/集群节点上时使用。覆盖 HTTPS 网页、REST API 与 git over HTTPS 推送；SSH(22/443) 推送在这类网络下无法修复。
---

# 🛣️ github-road-linux：Linux（无 root）稳定访问 GitHub

> Windows 技能 [`GitHub-Road`](../GitHub-Road/SKILL.md) 的 Linux 等价实现，二者可共存。
> 机制替换：`C:\...\hosts` → `getaddrinfo` 的 `LD_PRELOAD` shim（免 root）；计划任务 → crontab（有 cron 时）+ 常驻 daemon（没有 cron 时）。

## 何时使用

- Linux 服务器 / 集群节点上 `github.com` 打不开：DNS 能解析，但连上就 reset、超时，或者 TLS 之后协议层坏掉。
- `gh api` 一切正常，但 `git push` / `git clone` 失败（两者走不同 IP 段，见"分层接法"）。
- `git@github.com`（SSH 22/443）被墙，想改走 HTTPS。
- 没有 root（改不了 `/etc/hosts`），也不想装代理软件。

## 原理与关键事实（都是本机实测，不是推测）

**封锁是按"主机 + 端点 + IP"的，且 IP 集合会轮换。** 实测到 2026-12-01：

| 观测 | 结果 |
|---|---|
| DNS 给的 `github.com`（20.205.243.166） | 连接超时 / `Failed to connect … after 31 s` |
| 换 IP `20.27.177.113` | 首页 200、git 端点 `info/refs` 正常 |
| 同一时刻 `api.github.com` | 200，0.37 s（一直在） |
| 抖动尺度 | 10:20 全失败，10:47 又通 → 分钟级 |
| 只 pin 1 个 IP 且它正好坏了 | 所有客户端**硬失败**（curl 000 / git 31 s 超时） |
| 同一命令 pin 两个 IP（坏的前、好的后） | 成功（客户端自动试下一个） |

推论，也是本技能的全部设计：**必须按真实端点探测**（首页 200 不代表 git 能用；一条正常的 git 探测实测要 6.75 s，所以 10 s 超时会把可用 IP 判成坏的）；**必须 pin 多个 IP**（1 个不够）；**必须能自愈**（30 分钟一次追不上分钟级抖动，所以还要有失败转移与回退路径）。

**"能连通"不等于"能用"**：候选里存在这种 IP——对任何路径都回 `200 + text/plain "OK"`（4 字节），证书有效，`curl -I` 全绿，但那不是 GitHub。所以判定按主机声明"必须提供什么"：路径 + 状态码 + `Content-Type` 前缀 + 响应体下限（`HOST_PROBE` 表），git 主机还要过 `info/refs?service=git-upload-pack` 的 pkt-line 头 + `application/x-git*`。

## 三层客户端接法（各覆盖谁）

| 层 | 覆盖 | 怎么生效 | 实测 |
|---|---|---|---|
| `libpin.so`（`LD_PRELOAD`） | 走 libc `getaddrinfo`/`gethostbyname` 的程序：curl、git、多数 CLI | shell 钩子（`~/.bashrc` + `~/.profile`），或 `ghr <命令>` 单条命令生效 | 只 pin 一个死 IP 时：旧版 `.so` → git 失败；新版 → 成功（真实 DNS 追加在 pin 之后） |
| `http.curloptResolve`（git 原生） | 只有 git（≥2.37），但**不依赖 shell 钩子**，非交互 shell/cron/CI 里都有效 | 择优脚本自动写 `git config --global`，每台主机一条 `<host>:443:ip1,ip2,ip3` | `git -c http.curloptResolve=… fetch` 1 s 成功，同时默认解析失败 |
| 本地 CONNECT 代理（可选，默认关） | **gh 等 Go 程序**（Go 不调 libc 解析器，shim 拦不到）、curl、git 全都能用 | `sh files/proxy.sh start`，然后 `HTTPS_PROXY=http://127.0.0.1:18080 gh …` 或 `git -c http.proxy=…` | pin=黑洞 → 502；pin=可用 IP → 200；`HTTPS_PROXY=… gh api meta` → 200；`git -c http.proxy=… ls-remote` → 6 s 成功 |

`gh` 为什么"看着没事"：它走 `api.github.com`，那是另一个 IP 段，`github.com` 被封时它常是通的。**别把 gh 当探针**——判断成败用 `curl -w '%{remote_ip}'` 或 `git ls-remote`。

逃生口（已核实可用但默认不启用，见"局限"）：`ssh.github.com:443`（官方文档，本机能握手，是否穿过本地中间盒未验证）；第三方镜像 `gh-proxy.com` / `ghfast.top`（实测支持 `git push`，代价是信任第三方、单文件 100 MB 上限）；小改动可用 REST Git/Contents API 提交。

## 前置条件

- Linux 普通用户即可，**无需 root**、无需代理软件。
- `bash`、`curl`（系统自带）、`gcc`（仅安装时编译一次）、`git`（≥2.37 才有 `http.curloptResolve`；旧版会自动跳过这一步）。
- `python3` 只在启用代理模式时才需要。
- 有 cron 守护进程时 crontab 自愈才有效；**没有也没关系**，安装会自动改用常驻 daemon（本机就是这种情况）。

## 安装（一次）

```bash
cd <本技能目录>/files
bash install.sh              # 会先做一次择优（一轮实测 228-292s），要等
bash install.sh --no-select  # 跳过初始择优，交给 daemon / 之后的 fix-now.sh
```

`install.sh` 会：编译 `libpin.so` → 生成 `~/.hermes/github-pin` → 在 `~/.bashrc` **和** `~/.profile` 写按路径判重的激活钩子（旧钩子指向别处会被改写） → 安装 `~/.local/bin/ghr` → 备份后再写 crontab（读不到现有 crontab 就不动它） → 若没有 cron 在跑，直接拉起 daemon（而不是只警告）。退出码可判定；`bash files/install.sh --check` 只体检不改动。

## 常用操作

| 目的 | 命令 |
|---|---|
| 看现在到底有没有在生效 | `sh files/status.sh`（调度器/pin 深度/stale/日志/git 固定项/shim 状态，有问题就给修法；非 0 = 有问题） |
| 立即重选并验证 | `bash files/fix-now.sh`（断言"成功的请求真的走了 pin 里的 IP" + 探 git 端点，不是探首页 200） |
| 用 pin 跑一条命令，失败就自愈再试一次 | `ghr git push` / `ghr curl -sI https://github.com/`（`ghr --doctor` = status） |
| 只在当前 shell 激活 shim | `source files/gh-road-env.sh` |
| 确保自愈进程在跑 | `sh files/ensure-running.sh`（幂等，死 pid + 陈旧 lock 也能复活） |
| 启用 / 停止 / 自测本地代理 | `sh files/proxy.sh start\|stop\|status\|test\|env` |
| 手动钉住候选 IP | `echo 'github.com 20.205.243.166 <epoch>' >> ~/.hermes/github-candidates` |
| 卸载 | `bash files/uninstall.sh`（停 daemon、清两个 shell 钩子、清 crontab、删 `ghr`、撤销 git 的 `http.curloptResolve`） |

## 择优策略（要点）

- **候选五个来源**：已验证学习池（带 `last_ok`，3 天未复验就丢）→ GitHub 自己公布的地址（`GET https://api.github.com/meta` 的 `web`/`git` CIDR，**github.com 被封时它仍可用**）→ 本地 DNS（用 `env -u LD_PRELOAD` 取，避免把自己的 pin 当 DNS 答案）→ 公共 DoH（AliDNS/Cloudflare/DNSPod，只接受 `Status=0`、`Type=1`）→ 硬编码兜底池。五档**交错取用**并保留 8 个"新鲜"名额，免得学习池把预算吃光（本机曾连续两个月学习池冻结在 38 条，兜底池形同废码）。
- **排序**：git 端点分 → 服务校验通过次数（主键）→ 成功样本的**中位**时延；当前 pin 有 +1 迟滞，避免每轮换一个"最佳"IP。
- **门槛**：主用条目要求 `MIN_OK=2`（实测 "5 次里 1 次通过" 被选为唯一 pin，两小时后它就死了）；`ok=1` 只能作后备追加；一个都不达门槛时**保留旧 pin 并标 stale**（这台机器上坏的往往正是 DNS），stale 超过 7 天才丢弃；某主机连续 10 轮全挂则暂停探测 7 天（`gist.github.com` 就是这样 43 轮全挂白烧预算）。
- **深度**：每台主机最多写 3 个 IP，好的在前——失败转移靠这个深度。
- **第二输出**：`http.curloptResolve`（`GITHUB_ROAD_GIT_RESOLVE=0` 可关）；写了什么记在 `~/.hermes/github-road-git-resolve.list`，卸载据此撤销。
- **可判定**：必需主机（默认 `github.com api.github.com`）没有任何可用 pin → 日志 `FAIL <host>` 且 exit 1；日志超 1 MiB 自动轮转；每轮记录实测耗时。
- **单实例**：cron / daemon / `ghr` / 手工都可能同时触发；一轮完整择优要 222-353 s，重叠会让彼此测到的连通性更差。所以 `select-github-ip.sh` 自带锁：默认"有人在跑就跳过"（cron 不堆积），`ghr` 与 `fix-now.sh` 显式等待（默认 120 s），等不到会明说"本次没有重新择优"。
- **两档节奏（这是应对"分钟级抖动"的真正手段）**：`select-github-ip.sh --revalidate` 只复验"现在正在用的地址"——当前 pin 里的每一条（含被标 stale 的，它们仍是 shim/git 实际拿去连的）+ 学习池里最多 `REVALIDATE_EXTRA=4` 个最近验证过的备选，**不走 DoH、不走 `/meta`、不查新 DNS**。本机实测：便宜档 70-97 s / 28 个候选，完整档 222-353 s / 94-97 个候选。排序、pin 格式、门槛、锁、退出码与完整档**完全相同**，只有候选集不同。便宜档复验不出可用地址的必需主机 → 日志 `escalate: revalidation exhausted for <host>` 并在同一进程里立刻跑一次完整档（实测 17s 便宜档 → 升级 → 275s 完整档 → exit 0）。daemon 每 tick 跑便宜档，每 `FULL_EVERY=6` 个 tick 才跑一次完整档。设计理由：16:17 完整档选的三个 `github.com` IP 到 16:2x 全部实测超时，而 17:32 的便宜档 70 s 内就换一个可用的回来——**追得上抖动的只有便宜档**。

## 调参

每个脚本顶部都是一个 CONFIG 块：命名常量 + 单位 + 覆盖用的环境变量 + `#SRC:` 出处，代码里没有散落的字面量。常用的几个：

```
GITHUB_ROAD_PROBES / GIT_PROBES        服务探测 / git 端点探测次数（默认 5 / 3）
GITHUB_ROAD_MAX_TIME / GIT_MAX_TIME    根路径 / git+下载路径的总超时，s（默认 10 / 20）
GITHUB_ROAD_REQUIRE_COMPLETE_TRANSFER  0 = 允许"用完超时才答"的样本算可用（默认 1 = 必须完整传完）
GITHUB_ROAD_MIN_OK / PIN_COUNT         主用门槛 / 每主机 IP 数（默认 2 / 3）
GITHUB_ROAD_PARALLEL                   并发探测数（默认 8；一轮耗时的主要旋钮）
GITHUB_ROAD_INTERVAL                   daemon 的**便宜复验**周期，s（默认 300；真实节奏 = 周期 + 该轮耗时）
GITHUB_ROAD_FULL_EVERY                 每 N 个 tick 才做一次完整择优（默认 6 -> 完整档约 1800 s）
GITHUB_ROAD_REVALIDATE_EXTRA           便宜档每主机额外复验的学习池备选数（默认 4；0 = 只复验当前 pin）
GITHUB_ROAD_GIT_RESOLVE                0 = 不写 git 的 http.curloptResolve
GITHUB_ROAD_PROXY_PORT                 本地代理端口（默认 18080，只绑 127.0.0.1）
```

## ⚠️ 局限（如实说明）

- **一轮择优是分钟级的事**：候选 ~95 个、每主机 5+3 次探测，实测 **228-292 s**（并发改小更慢、改大更容易被自己挤兑）。"几秒完成"是不成立的。
- **连接层的失败转移帮不了"连上之后停滞"**：实测把 `github.com` 指到一个只接受 TCP、从不回字节的监听上，`git` 与 `curl` 都在 75 s / 35 s 里毫无输出；`http.lowSpeedLimit=1000 http.lowSpeedTime=10` **不起作用**（两种配置都 75 s 不变，git 的 lowSpeed 只管传输进度，不管握手）。能把这种无限停滞变成**快速失败**的是代理模式的隧道空闲超时（`GITHUB_ROAD_PROXY_TUNNEL_IDLE_TIMEOUT=5` → 客户端 6 s 得到 `SSL_ERROR_SYSCALL`），快速失败之后 `ghr`/`fix-now.sh` 的重选自愈才有意义。
  择优侧同类坑已经修掉：早先 `probe()` 只看 `http_code`/`content-type`，**把 curl 的退出码丢掉**，于是一个被 `--max-time` 掐断的响应也算"成功"——日志里就有 `pick … (best 5/5, median 10.002s)`（上限正是 10 s），两小时后那三个 IP 全部实测超时。现在要求**传输在预算内完整结束**（curl 28 记为"用完预算"，不计入可用，并写一行 `note … consumed the full time budget …`），`GITHUB_ROAD_REQUIRE_COMPLETE_TRANSFER=0` 可退回旧行为。注意两点：判定变严只会让升级/换 IP 更勤，被拒的候选照样已经花掉那 10 s；`head -c` 故意截断 git 探测导致的 curl 23 是**允许**的（否则每台健康的 git 边缘都会被误判坏）。
- **完整择优追不上分钟级抖动**（一轮实测 222-353 s / 94-97 个候选），所以自愈分成两档：便宜复验只查"正在用的地址"（70-97 s），完整档负责发现新地址。这仍然只是**缓解**：便宜档只在已知的地址里换，如果整批候选都被封，它只会升级成一次完整档然后照样选不出来。别指望"选到的 IP 一直好"——真正保命的是多 IP 深度 + shim 追加真实 DNS + 需要时的代理层。
- **gh / Go 程序 shim 拦不到**（实测：把 `api.github.com` pin 成黑洞，curl 000 而 `gh api` 仍 200）。要覆盖它们只有代理模式。`dig`/`nslookup` 同理，别用它们判断成败。
- **只验 `upload-pack`（fetch）不验 `receive-pack`（push）**：公开仓库对匿名 push 一律 401，加这条会把所有候选判坏。push 这条路径**实测可用**（2026-12-01 20:2x，`git push --dry-run` 对私有仓库成功报出 `* [new branch]`，未改动远端），但它不在探测里，所以真出问题时用 `fix-now.sh` / `ghr git push` 复现。
- **一次升级式择优里有个短暂的偏差窗**：一个进程内若便宜档先重写了 pin、随后升级成完整档，那么到完整档结束（实测约 2 分钟）之前，`git` 用的 `http.curloptResolve` 还是上一轮的旧列表（两端只在每轮结束时一起更新）。旧列表是上一轮验证过的，实测期间 `git` 仍正常，但读 `~/.hermes/github-pin` 与 `git config` 对不上时，先看时间戳再看内容。
- **探测依赖两个公开仓库**（`git/git` 的 raw 文件、`octocat/Hello-World` 的 tarball）。它们改名会让对应主机"探测全失败 → 不 pin"，这是**失效安全**方向，恢复要改 `HOST_PROBE` 或用 `GITHUB_ROAD_HOSTS` 去掉该主机。
- **SSH 推送（22/443）无法用本方案修复**：这类网络对 GitHub 的 SSH 端口整体超时/重置，与换 IP 无关。请改用 HTTPS 远端；`ssh.github.com:443` 是另一条路，本机能握手但**是否穿过本地中间盒未验证**。
- **代理模式默认关闭**：只绑 127.0.0.1；TLS 走 CONNECT 隧道（它看不到明文），但**别把凭据放进经代理的明文 HTTP URL**；第三方镜像另有信任与大小限制。
- **别拿域名根路径当探针**（实测）：`https://raw.githubusercontent.com/` 与 `objects.githubusercontent.com/` 根路径分别返回 `000` / `404`，`codeload.github.com/` 返回 `301`——这些都不是故障，它们本来就不服务根路径（真实路径分别是文件路径、对象路径、`/<owner>/<repo>/tar.gz/...`）。要人肉验证就用 `git ls-remote`、`curl -w '%{remote_ip}'` 或 `sh files/status.sh`。
- **本机没有 cron 守护进程**：crontab 条目装了也不执行（技能会检测并改走 daemon）。`ps -o etimes=` 在这类容器里恒返回 `4294967295`，所以 `status.sh` 的运行时长来自 pidfile/日志心跳并标出来源，不信 `ps`。
- 若运营商升级为对 `github.com` 全量封锁（所有 IP 全 reset）：会保留旧 pin 并标 stale，然后需要代理层或更新候选池（把可用 IP 追加进 `~/.hermes/github-candidates` 即可，不必改脚本）。

## 📁 文件说明（files/）

| 文件 | 用途 |
|---|---|
| `libpin.c` / `.so` | `LD_PRELOAD` shim：`getaddrinfo` 与 `gethostbyname*`（含 `_r`）。**pin 在前、真实 DNS 在后**（所以 pin 全挂不会硬失败），按 (inode,size,mtime) 缓存并在变化时重读，线程安全。`GITHUB_ROAD_DEBUG=1` 每次解析一行调试。 |
| `select-github-ip.sh` | 择优核心：五档候选 → 按主机校验服务 + git 端点 → 成功率/中位时延/迟滞排序 → 写多 IP pin + 写 git `http.curloptResolve` → 沉淀学习池、stale/放弃/老化记账、单实例锁、失败时 exit 1。`--revalidate` 是同一根管线的便宜档：只复验当前 pin + 学习池里最近的几个备选，复验不出来就自动升级成完整档。 |
| `github-road-daemon.sh` | 常驻自愈：每 tick（默认 300 s ±10% 抖动）跑便宜复验，每 `GITHUB_ROAD_FULL_EVERY`（默认 6）个 tick 跑一次完整择优；每轮写 `[daemon] alive` 心跳（含 mode 与实测耗时），TERM/INT/EXIT 写 `stopped`，脚本被改则自我 re-exec，取不到锁非 0 退出。 |
| `ensure-running.sh` | 幂等地把 daemon 拉起来 / 报告它活着（核 `/proc` 命令行而不是只信 pid），清陈旧 lock。 |
| `status.sh` | 只读体检：调度器（含真实时长来源）、pin 年龄与每主机深度、stale、日志统计、git 固定项一致性、shim 是否激活；非 0 = 有问题。 |
| `ghr` | `ghr git push …`：带 pin 跑命令，失败则拉起自愈 + 重选一次 + 重试一次；`--doctor`、`--no-retry`。 |
| `proxy.sh` / `github-road-proxy.py` | 可选的本地 CONNECT 代理（默认关）：按 pin 文件顺序拨号、失败转移、不 pin 的域名默认正常解析（`ONLY_PINNED=1` 则拒绝）。`start/stop/status/env/test`。 |
| `fix-now.sh` | 立即重选 + 验证：断言远端 IP ∈ pin、探 git 端点 pkt-line、跑 `git ls-remote`；depth=1 会警告。 |
| `gh-road-env.sh` | 当前 shell 激活（sh/bash 都能 source，`.so` 不存在时明确失败而不是静默无效）。 |
| `install.sh` / `uninstall.sh` | 安装/卸载，含 `--check`、`--no-select`；卸载会停 daemon、清两处 shell 钩子、删 `ghr`、撤销 git 固定项。 |
| `test-selector.sh` / `test-lifecycle.sh` / `test-libpin.sh` / `test-proxy.sh` | 离线回归（无网络）：98 项断言（29 / 24 / 20 / 25）。改任何一块前先跑它们；`test-libpin.sh` 有负控制（跑改动前的 `libpin.c` 会失败 8 项）。 |

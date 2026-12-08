# OSD Agent 大集群扩容/缩容冒烟测试

覆盖「建集群 → DPU 扩容 → 上报 KVNS → 观测资源 → DPU 缩容 → 再观测资源」的完整链路。

本目录下只**新增**文件，未改动任何已有文件。

## 文件清单

| 文件 | 作用 |
|---|---|
| `kv-osd-agent-daemon.cc` | 常驻 OSD Agent 进程，stdin/stdout 文本协议，供脚本驱动 |
| `build-kv-osd-agent-daemon.sh` | 单独编译上面的工具（只依赖 C ABI 头 + `-ldl`，不引入 Ceph 头，无需改 CMake） |
| `kv-osd-agent-scale-smoke.sh` | 主编排脚本，一条命令跑完五个阶段 |
| `README-scale-smoke.md` | 本文 |

## 前置条件

- Linux + 已 CMake 构建完成的 Ceph 源码树（`ceph-mon` / `ceph` / `ceph-authtool` / `monmaptool` 可用）
- `libkv_agent.so` 已构建（默认找 `<agent>/build/lib/libkv_agent.so`）
- `python3`（脚本用它解析 ceph 的 JSON 输出）
- **会 kill 掉本机所有 `ceph-mon`**（`bootstrap_mon_osds.sh` 的行为），别在生产 mon 上跑

## 快速开始

```bash
cd <ceph>/src/agent/tools

# 1) 编译驱动进程（若 libkv_agent.so 还没构建，先在 agent 目录跑 cmake --build）
./build-kv-osd-agent-daemon.sh

# 2) 16 个 DPU 的完整链路
./kv-osd-agent-scale-smoke.sh --osd-count 16 --ceph-build-dir /root/ceph/build

# 3) 只想到这一步看结果，不想看清理
./kv-osd-agent-scale-smoke.sh --osd-count 8 --keep
```

常用参数：

```bash
--osd-count N        # 集群规模 = DPU 个数，默认 16（这就是需求里的 x）
--kvns-count N       # 上报几个 KVNS，默认 4
--mon-ip IP          # 不填则 bootstrap 自动探测
--osd-ip IP          # Agent 绑定 IP，默认等于 mon ip
--base-port P        # 第 i 个 agent 用 P+i，默认 6800
--sample-seconds N   # 资源采样窗口，默认 5
--start-batch N      # 每批并行拉起多少个 agent，默认 32
--start-delay N      # 批次间隔秒数，默认 1
--cmd-timeout N      # 单条 agent 命令超时，0=按规模自动
--boot-timeout N     # 全体 OSD 变 up 的超时，0=按规模自动
--stop-after pN      # 跑到第 N 阶段就停（p1..p5）
--keep               # 结束后不停 mon/agent
```

### 只建集群、不自动缩容

默认会把 P1–P5 全跑完，末尾 P5 会把 OSD 全部移出并删掉 root/pool。
如果只想「拉起集群 + 加入一个 KVNS」然后停在那里：

```bash
./kv-osd-agent-scale-smoke.sh \
  --osd-count 1000 --kvns-count 1 \
  --stop-after p4 --keep
```

`--stop-after p4` 表示做完扩容、上报 KVNS、采完资源就结束；`--keep` 保证退出时不杀
mon 和 agent（**两个都要给**，只给 `--stop-after` 仍会清理）。

## 千节点实操 Runbook

下面命令按顺序执行即可。全文假设 Ceph 构建目录是 `/root/ceph/build`，按实际替换。

### 0. 先验内存（必做）

1000 个 agent = 1000 个完整 `CephContext` 进程，这是唯一无法用参数绕开的限制。
先用 20 个探一下单进程水位：

```bash
cd <ceph>/src/agent/tools
ulimit -n 4096

./kv-osd-agent-scale-smoke.sh --osd-count 20 --stop-after p4 --keep \
    --ceph-build-dir /root/ceph/build

grep -A3 'scaleout 资源占用' /tmp/kv-osd-agent-scale-*/report.txt
```

输出形如：

```
---- scaleout 资源占用 ----
  role    procs          total        avg      cpu%
  agent      20       2048.0 MiB     102 MiB      1.20%
  mon         1       1024.0 MiB    1024 MiB      0.80%
```

`avg × 1000` 就是目标内存：102 MiB → 约 100 GiB；200 MiB → 约 200 GiB。

### 1. 拉起 1000 节点并加入同一个 KVNS

```bash
./kv-osd-agent-scale-smoke.sh \
  --osd-count 1000 \
  --kvns-count 1 \
  --kv-pool kvpool-scale \
  --kvns-prefix kvns \
  --start-batch 16 \
  --sample-seconds 10 \
  --ceph-build-dir /root/ceph/build \
  --stop-after p4 --keep
```

- `--kvns-count 1`：只上报一个 KVNS，名字是 `kvns-1`
- `--stop-after p4`：扩容 + 上报 + 采样后停止，**不执行自动缩容**
- `--keep`：退出时保留 mon 与 agent（必须和 `--stop-after` 同时给）
- `--start-batch 16`：每批 16 个并发认证；机器弱就降到 8

### 2. 核对结果

```bash
CONF=/root/ceph/build/ceph.conf
CEPH="ceph -c $CONF -n client.admin"

# 2.1 注册数量
$CEPH osd ls | wc -l                          # 期望 1000

# 2.2 全部 up
$CEPH osd tree | grep -c ' up '               # 期望 >= 1000

# 2.3 全部 up + in
$CEPH osd dump --format=json | python3 -c '
import json, sys
d = json.load(sys.stdin)
bad = [o["osd"] for o in d["osds"] if o.get("up") != 1 or o.get("in") != 1]
print("全部 up+in" if not bad else f"异常: {bad}")'

# 2.4 全部在同一个 KVNS 的 root 下
$CEPH osd ls-tree kvpool-scale-root | wc -l   # 期望 1000

# 2.5 该 KVNS 对应的 pool
$CEPH osd pool ls | grep kvpool-scale
#   kvpool-scale-kvns-1-12-pool

# 2.6 pool 绑定的 rule
$CEPH osd pool get kvpool-scale-kvns-1-12-pool crush_rule
#   crush_rule: kvpool-scale-rule

# 2.7 rule 指向的 root
$CEPH osd crush rule dump | grep -A5 kvpool-scale-rule
```

### 3. 命名规则对照

| 对象 | 名字 | 对应代码 |
|---|---|---|
| CRUSH root | `kvpool-scale-root` | `make_crush_root_name` |
| CRUSH rule | `kvpool-scale-rule` | `make_crush_rule_name` |
| ceph pool | `kvpool-scale-kvns-1-12-pool` | `make_ceph_pool_name` |

pool 名 = `<kvPool>-<kvns>-<kvPool 字节长度>-pool`。末尾的长度是为了区分
`(a-b, c)` 和 `(a, b-c)` 两种组合，`12` 即 `kvpool-scale` 的字节数。

### 4. 手工收尾（用了 `--keep` 就必须自己清）

```bash
# 4.1 停掉所有 agent
pkill -f kv-osd-agent-daemon

# 4.2 停 mon
kill "$(cat /root/ceph/build/manual-ceph/mon.a.pid)"

# 4.3 确认无残留
pgrep -af 'kv-osd-agent-daemon|ceph-mon'
```

也可以直接重跑 bootstrap——它会先 kill 所有 `ceph-mon` 并重建 `manual-ceph` 目录。

### 5. 预期耗时

| 阶段 | 工作量 | 估计 |
|---|---|---|
| P1 bootstrap | 2000 条 mon 命令（`osd new` ×1000 + `osd out` ×1000） | 3–10 分钟 |
| P2 扩容 | 1000 次 MON 认证 | 3–5 分钟 |
| P2 crush set | 1000 条 mon 命令 | 2–5 分钟 |
| P3 create_crush_root | `moveOsd` 内 2000 条 mon 命令 | 3–10 分钟 |
| P4 采样 | 10 秒 | 秒级 |

合计 **15–30 分钟**。中途看进度：`pgrep -c kv-osd-agent-daemon`。

### 6. 常见失败

| 现象 | 原因 | 处理 |
|---|---|---|
| `fd 上限不足` 直接退出 | `ulimit -n` 提不上去（容器硬限制） | 换机器，或降低 `--osd-count` |
| agent 大量卡在 `未在 120s 内就绪` | MON 被并发认证打满 | `--start-batch 8`，增大 `--start-delay` |
| agent 被 OOM killer 杀 | 内存不足 | 见第 0 步，降低规模或分散到多机 |
| `create-crush-root` 超时 | 规模大 + mon 慢 | 加大 `--cmd-timeout`，如 `--cmd-timeout 3600` |
| `ceph osd tree` 里有 OSD 是 `down` | agent 进程挂了 | 看 `agent-<i>.log` 尾部 |

## 大规模（> 1000 OSD）注意事项

代码已针对大集群做过一轮改造，但**单机跑 1000 个 agent 有物理上限**，先说清楚：

### 已改造的点

| 原实现 | 1000 节点的问题 | 现在 |
|---|---|---|
| 每 agent 2 个 fd | 需要 2000+ fd，默认 `ulimit -n` 是 1024，会 EMFILE | 启动时自动抬到 `2N+64`，抬不上去直接报错并给出命令 |
| 逐个启动 + 每个 `sleep 1` | 光启动就要 1000s | 分批并行启动，同批并发做 MON 认证，总耗时约等于最慢那台 |
| 每进程 3 个 awk 采样 | 6000 个子进程，十几分钟 | 整批只起 3 个 awk，1000 进程也一样 |
| `CMD_TIMEOUT=300` / `BOOT_TIMEOUT=180` 固定 | 建 root 要 2000 条 mon 命令，必然超时 | 默认按规模推算：`300+2N` / `300+5N` |
| bootstrap 结果 3×awk/OSD | 3000 个子进程 | 单次 awk + 单次 read |
| 端口不校验 | `base+i` 可能越界 | 启动前校验端口区间 |

### 仍然存在的限制

- **内存是硬墙**：每个 agent 是完整的 `CephContext` 进程，按 200 MiB 估算，1000 个约 200 GiB。
  单机跑不动就得分机器，脚本本身假设所有 agent 在本机（`--osd-ip` 用的是本机 IP）。
- **`create_crush_root` 是单线程串行**（被测代码 `moveOsd`，每个 OSD 两条 mon 命令），
  1000 个 OSD 大约 2000 条 mon 命令，耗时可能到分钟级；超时已放大，但**期间 agent 的
  其他异步操作全部排队**（单 worker）。
- **`ceph osd crush set` 是逐个执行**（P2 把 OSD 放回 CRUSH），1000 次约 1–3 分钟，
  脚本每 10% 打印一次进度。
- **MON 压力**：1000 个 agent 同时认证会把 MON 打满，`--start-batch` 就是给这个用的，默认 32；
  机器弱就调小到 8–16。
- **CRUSH 里会生成 1000 个 `dpu-N` host bucket**，OSD 移走后这些空桶不会自动清理。
  重复跑之前 `bootstrap` 会重建集群，所以不影响；单次运行内留着无害。


## 五个阶段

**P1 建集群** — 调 `bootstrap_mon_osds.sh` 拉起 mon 并注册 N 个 OSD。
脚本会把 bootstrap 在 `$RUN_DIR` 下打一份补丁副本再执行（原因见下），原文件不动。

**P2 DPU 扩容** — 逐个拉起 agent 进程（一个进程 = 一个 DPU = 一个 OSD），
等 MON 把它标 `up`，再用 `ceph osd crush set` 给它权重放回 CRUSH，校验每个都是 `up + in`。

**P3 上报 KV NS** — 通过 agent 的 C ABI 调 `create_crush_root` / `create_ceph_pool`，
然后校验 ceph 侧实际状态与上报内容一致：

- CRUSH root `<kvpool>-root` 存在
- root 下（含嵌套 bucket）的 OSD 集合 == 上报的 OSD 集合
- CRUSH rule `<kvpool>-rule` 存在且 `take` 的是该 root
- 每个 KVNS 对应的 pool `<kvpool>-<kvns>-<len>-pool` 存在且绑定到该 rule

**P4 扩容后观测** — 采集 `ceph -s` / `osd tree` / `osd df tree` / `health detail`，
并采样 agent 与 mon 的**整体**内存与 CPU（按角色汇总，不逐进程）。

**P5 DPU 缩容** — 逐个 `osd out` + `crush rm`，校验全部 `in=0` 且不再出现在任何 bucket 中；
再删 pool、删 root/rule（顺序不能反，rule 被 pool 引用时删不掉）；
**在 agent 进程仍存活时**再采一次资源，便于和扩容后对比。

## 产物

`--run-dir`（默认 `/tmp/kv-osd-agent-scale-<时间戳>`）下：

```
report.txt                      PASS/FAIL 清单 + ceph 状态摘录 + 资源汇总表
metrics.csv                     每阶段每角色一行: phase,role,proc_count,
                                total_rss_mib,total_cpu_pct,avg_rss_mib,sampled_at
bootstrap.log                   建集群日志
agent-<i>.log                   第 i 个 agent 的完整日志
ceph-status-<tag>.txt           ceph -s
ceph-osd-tree-<tag>.txt         osd tree
ceph-osd-df-<tag>.txt           osd df tree
ceph-health-<tag>.txt           health detail
crush-rules.txt / pools.txt     拓扑快照
bootstrap_mon_osds.patched.sh   补丁后的 bootstrap 副本
```

资源只做**整体汇总**，不逐进程记录。`scaleout` / `scalein` 两个阶段各出 agent 与 mon 两行，
report 里对应一张小表：

```
---- scaleout 资源占用 ----
  角色      进程数       合计内存         均值     合计CPU
  agent     1000   196608.0 MiB      196 MiB    12.35%
  mon          1     1024.0 MiB     1024 MiB     0.80%
```

## 几个必须知道的设计取舍

**为什么每个 agent 一个进程？**
`kv_agent_*` 是进程内 API，没有跨进程控制面；而「一个 DPU = 一个 OSD Agent 进程」正是要模拟的拓扑。
`kv-osd-agent-daemon` 在两者之间加了一层 stdin/stdout 文本协议。

**为什么用「同一 IP + 不同端口」而不是 127.0.0.1/2/3…？**
`KVOSDAgent::init()` 设了 `ms_bind_before_connect=true`，会用绑定的地址作为出站源 IP。
若绑 `127.0.0.x`，到外部 MON 的连接源地址是回环地址，直接连不通。
所以每个 agent 绑 `MON_IP:6800+i`。

**为什么要给 bootstrap 打补丁？**
上游脚本有几处笔误，直接跑必失败（本仓库不修改原文件，因此运行时生成副本）：

1. `[[ -d "PLUGIN_DIR" ]]` —— 少了 `$`，变成判断字面量目录，必然 die
2. `[[ -n "detected" ]]` / `printf '%s\n' "detected"` —— 少了 `$`，自动探测的 IP 会被丢掉
3. `printf ... &s ...` —— 格式串写错，结果文件里字段全变成字面量 `&s`，无法解析
4. `OSD_COUNT="${1:-$OSD_COUNT}"` —— 定义的是 `OSD_COUN`，不传参时 `set -u` 直接报未绑定变量

补丁逻辑会校验每个 pattern 是否存在，上游若已修复会打印 WARN 而不是静默跳过。

**为什么日志不看 `<log-dir>`？**
`kv_agent_init(..., const char* log_dir)` 的参数目前是被忽略的，内部硬编码 `/home/ibc_os_hs/agent_log`。
所以脚本不依赖 agent 的文件日志，而是把每个 daemon 的 stdout/stderr 重定向到 `agent-<i>.log`。

## 已知限制

- **未在真实 Ceph 集群上验证过**：作者环境无 Linux/Ceph，脚本只做了 `bash -n`、内嵌 Python 片段的 mock 单测、以及 bootstrap 补丁的实跑验证。首次在目标机执行建议先用 `--osd-count 2` 小规模跑通。
- 单机多进程不能替代多机：所有 agent 共享同一个内核与网卡，测出的是「进程数增长时单机的内存/CPU 曲线」，不是真实分布式集群的网络行为。
- `ceph osd crush set` 假定 OSD 处于 `default` root 下；若集群拓扑不同，P2 这一步需要调整。
- 端口基数 + 规模不能溢出 65535，`--osd-count` 很大时请调 `--base-port`。

## 常用命令速查

### 三种典型跑法

```bash
# A. 完整链路（扩容 + 上报 + 采样 + 缩容 + 再采样）
./kv-osd-agent-scale-smoke.sh --osd-count 16 --ceph-build-dir /root/ceph/build

# B. 只建集群 + 加入一个 KVNS，不缩容（保持运行）
./kv-osd-agent-scale-smoke.sh \
    --osd-count 1000 --kvns-count 1 --stop-after p4 --keep \
    --ceph-build-dir /root/ceph/build

# C. 小规模验证跑通（首次务必先跑这个）
./kv-osd-agent-scale-smoke.sh --osd-count 2 --ceph-build-dir /root/ceph/build
```

### 看进度

```bash
# 当前拉起了多少个 agent
pgrep -c kv-osd-agent-daemon

# 集群里有多少 OSD 是 up
ceph -c /root/ceph/build/ceph.conf osd tree | grep -c ' up '

# 本次运行的产物目录
ls -dt /tmp/kv-osd-agent-scale-* | head -1
```

### 排错

```bash
# 某个 agent 为什么没起来
tail -50 /tmp/kv-osd-agent-scale-*/agent-0.log

# 结果清单（PASS/FAIL + 资源汇总）
cat /tmp/kv-osd-agent-scale-*/report.txt

# 资源明细（CSV）
column -s, -t /tmp/kv-osd-agent-scale-*/metrics.csv

# 建集群阶段的日志
tail -50 /tmp/kv-osd-agent-scale-*/bootstrap.log

# 集群是否还在
/root/ceph/build/bin/ceph -c /root/ceph/build/ceph.conf osd tree
```

### 清理

```bash
pkill -f kv-osd-agent-daemon
kill "$(cat /root/ceph/build/manual-ceph/mon.a.pid)" 2>/dev/null

# 确认干净
pgrep -af 'kv-osd-agent-daemon|ceph-mon'
```


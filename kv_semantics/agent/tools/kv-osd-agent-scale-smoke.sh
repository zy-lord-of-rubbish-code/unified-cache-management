#!/usr/bin/env bash
#
# MIT License
#
# Copyright (c) 2026 Huawei Technologies Co., Ltd. All rights reserved.
#
# kv-osd-agent-scale-smoke.sh -- OSD Agent 大集群扩容/缩容冒烟测试
#
# 覆盖的验收链路:
#   P1 用 bootstrap_mon_osds.sh 拉起一个 N 个 OSD 的本地 mon 集群 (N 可配)
#   P2 DPU 扩容: 逐个拉起 OSD Agent 进程, 每个 agent 代表一个 DPU/OSD,
#      等待 MON 把它标 up, 再把它放回 CRUSH 使其 up + in
#   P3 模拟上报 KV NS: 通过 agent 的 C ABI 创建 CRUSH root / rule / ceph pool,
#      校验 ceph 侧的 root、rule、pool 绑定与上报内容一致
#   P4 采集监控面: ceph -s / osd tree / osd df, 以及每个 agent 与 mon 的
#      RSS、CPU、线程数
#   P5 DPU 缩容: 逐个 osd out + crush rm, 删 pool、删 root/rule,
#      再采一次资源占用用于对比
#
# 用法:
#   ./kv-osd-agent-scale-smoke.sh --osd-count 16 --mon-ip 192.168.1.10 \
#       --ceph-build-dir /root/ceph/build
#
# 注意: bootstrap_mon_osds.sh 会先 kill 掉本机所有 ceph-mon, 再在
#       <build-dir>/manual-ceph 下重建一个测试集群. 不要在有生产 mon 的机器上跑.
#
set -Eeuo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
agent_dir=$(cd "$here/.." && pwd)
stamp=$(date +%Y%m%d-%H%M%S)

# ------------------------------- 默认参数 -------------------------------
OSD_COUNT=16
BASE_PORT=6800
OSD_IP=""
MON_IP=""
CEPH_BUILD_DIR=""
AGENT_LIB="$agent_dir/build/lib/libkv_agent.so"
DAEMON_BIN="$agent_dir/build/bin/kv-osd-agent-daemon"
KV_POOL="kvpool-scale"
KVNS_PREFIX="kvns-scale"
KVNS_COUNT=4
HEARTBEAT_INTERVAL=5
BOOT_DELAY=0
SAMPLE_SECONDS=5
READY_TIMEOUT=120
BOOT_TIMEOUT=0      # 0 = 按规模自动推算
CMD_TIMEOUT=0       # 0 = 按规模自动推算
POLL_INTERVAL=0     # 0 = 按规模自动推算
START_BATCH=32      # 每批并行拉起多少个 agent
START_DELAY=1       # 批次之间的间隔秒数
STOP_AFTER=""       # p1|p2|p3|p4|p5, 空=跑完全部阶段
RUN_DIR=""
KEEP_CLUSTER=0
KEEP_ON_FAILURE=1

usage() {
    cat <<'EOF'
kv-osd-agent-scale-smoke.sh -- OSD Agent 大集群扩容/缩容冒烟测试

Usage: ./kv-osd-agent-scale-smoke.sh [options]

  --osd-count N         集群规模 / DPU 个数, 默认 16
  --mon-ip IP           MON 地址, 留空则由 bootstrap 自动探测
  --osd-ip IP           Agent 绑定的本机 IP, 默认等于 --mon-ip
  --base-port P         端口基数, 第 i 个 agent 用 P+i, 默认 6800
  --ceph-build-dir DIR  已构建的 Ceph 目录, 默认当前目录
  --library PATH        libkv_agent.so 路径
  --daemon-bin PATH     kv-osd-agent-daemon 路径
  --kv-pool NAME        上报的 KV Pool 名, 默认 kvpool-scale
  --kvns-prefix NAME    KVNS 名前缀, 默认 kvns-scale
  --kvns-count N        上报多少个 KVNS, 默认 4
  --heartbeat N         osd_mon_heartbeat_interval 秒, 默认 5
  --sample-seconds N    资源采样窗口, 默认 5
  --boot-timeout N      单个 OSD 变 up 的超时, 默认 180
  --start-batch N       每批并行拉起多少个 agent, 默认 32
  --start-delay N       批次间隔秒数, 默认 1
  --stop-after P        跑到指定阶段就停: p1|p2|p3|p4|p5
                        (只建集群不缩容: --stop-after p4 --keep)
  --run-dir DIR         产物目录
  --keep                结束后保留集群(mon 与 agent 都不停)
  --no-keep-on-failure  失败时也清理
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --osd-count) OSD_COUNT=$2; shift 2 ;;
        --mon-ip) MON_IP=$2; shift 2 ;;
        --osd-ip) OSD_IP=$2; shift 2 ;;
        --base-port) BASE_PORT=$2; shift 2 ;;
        --ceph-build-dir) CEPH_BUILD_DIR=$2; shift 2 ;;
        --library) AGENT_LIB=$2; shift 2 ;;
        --daemon-bin) DAEMON_BIN=$2; shift 2 ;;
        --kv-pool) KV_POOL=$2; shift 2 ;;
        --kvns-prefix) KVNS_PREFIX=$2; shift 2 ;;
        --kvns-count) KVNS_COUNT=$2; shift 2 ;;
        --heartbeat) HEARTBEAT_INTERVAL=$2; shift 2 ;;
        --sample-seconds) SAMPLE_SECONDS=$2; shift 2 ;;
        --boot-timeout) BOOT_TIMEOUT=$2; shift 2 ;;
        --cmd-timeout) CMD_TIMEOUT=$2; shift 2 ;;
        --start-batch) START_BATCH=$2; shift 2 ;;
        --start-delay) START_DELAY=$2; shift 2 ;;
        --stop-after) STOP_AFTER=$2; shift 2 ;;
        --run-dir) RUN_DIR=$2; shift 2 ;;
        --keep) KEEP_CLUSTER=1; shift ;;
        --no-keep-on-failure) KEEP_ON_FAILURE=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; usage; exit 2 ;;
    esac
done

[[ "$OSD_COUNT" =~ ^[1-9][0-9]*$ ]] || { echo "--osd-count must be a positive integer" >&2; exit 2; }
[[ "$KVNS_COUNT" =~ ^[0-9]+$ ]] || { echo "--kvns-count must be a non-negative integer" >&2; exit 2; }
[[ "$SAMPLE_SECONDS" =~ ^[1-9][0-9]*$ ]] || { echo "--sample-seconds must be >= 1" >&2; exit 2; }
[[ "$BASE_PORT" =~ ^[0-9]+$ ]] || { echo "--base-port must be a port number" >&2; exit 2; }
[[ "$START_BATCH" =~ ^[1-9][0-9]*$ ]] || { echo "--start-batch must be >= 1" >&2; exit 2; }
case "$STOP_AFTER" in
    ""|p1|p2|p3|p4|p5) ;;
    *) echo "--stop-after must be one of: p1 p2 p3 p4 p5" >&2; exit 2 ;;
esac

# 端口区间必须在合法范围内: 第 i 个 agent 用 BASE_PORT+i
if (( BASE_PORT + OSD_COUNT - 1 > 65535 )); then
    echo "--base-port + --osd-count 超出端口范围 ($((BASE_PORT + OSD_COUNT - 1)) > 65535)" >&2
    exit 2
fi

# 规模相关超时: 固定值在 1000 节点下必然不够.
#   create_crush_root 对每个 OSD 发 2 条 mon 命令(moveOsd), 单线程串行;
#   boot 阶段还有逐台 MON 认证. 这里按每 OSD 的经验值放大.
[[ "$BOOT_TIMEOUT" =~ ^[0-9]+$ ]] || { echo "--boot-timeout must be >= 0" >&2; exit 2; }
[[ "$CMD_TIMEOUT" =~ ^[0-9]+$ ]] || { echo "--cmd-timeout must be >= 0" >&2; exit 2; }
(( BOOT_TIMEOUT > 0 )) || BOOT_TIMEOUT=$(( 300 + OSD_COUNT * 5 ))
(( CMD_TIMEOUT > 0 )) || CMD_TIMEOUT=$(( 300 + OSD_COUNT * 2 ))
(( POLL_INTERVAL > 0 )) || POLL_INTERVAL=$(( OSD_COUNT > 200 ? 5 : 2 ))

[[ -n "$RUN_DIR" ]] || RUN_DIR="${TMPDIR:-/tmp}/kv-osd-agent-scale-$stamp"

# ------------------------------- 输出工具 -------------------------------
PASS_COUNT=0
FAIL_COUNT=0
declare -a FAIL_LINES=()

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

phase() {
    printf '\n========== %s ==========\n' "$*" >&2
    log "$*"
}

die() {
    log "FATAL: $*"
    exit 1
}

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS  %-48s %s\n' "$1" "${2:-}" | tee -a "$REPORT"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    FAIL_LINES+=("$1 ${2:-}")
    printf 'FAIL  %-48s %s\n' "$1" "${2:-}" | tee -a "$REPORT"
}

check() {  # check <name> <0|1 ok> [detail]
    if [[ "$2" == "1" ]]; then pass "$1" "${3:-}"; else fail "$1" "${3:-}"; fi
}

# ------------------------------- 前置检查 -------------------------------
# 每个 agent 占 2 个 fd (请求 fifo 写端 + 响应 fifo 读端), 1000 个就要 2000+,
# 而多数发行版默认 ulimit -n 是 1024, 不提升会在第 ~500 个 agent 处 EMFILE.
ensure_fd_limit() {
    local need=$(( OSD_COUNT * 2 + 64 ))
    local current
    current=$(ulimit -n)
    if [[ "$current" == "unlimited" ]]; then
        log "fd 上限: unlimited (需要 >= $need)"
        return 0
    fi
    if (( current < need )); then
        log "fd 上限 $current 不足(需要 >= $need), 尝试提升"
        ulimit -n "$need" 2>/dev/null || true
        current=$(ulimit -n)
        if (( current < need )); then
            die "fd 上限不足: 当前 $current, 需要 $need.
      请先在本 shell 执行: ulimit -n $need
      或降低规模: --osd-count N"
        fi
    fi
    log "fd 上限: $current (需要 >= $need)"
}

preflight() {
    phase "P0 前置检查"

    command -v python3 >/dev/null 2>&1 || die "需要 python3 解析 ceph 的 JSON 输出"
    command -v pgrep >/dev/null 2>&1 || die "需要 pgrep"
    [[ -f "$here/bootstrap_mon_osds.sh" ]] || die "找不到 bootstrap_mon_osds.sh"
    [[ -f "$AGENT_LIB" ]] || die "找不到 libkv_agent.so: $AGENT_LIB (先构建 kv_agent)"

    ensure_fd_limit

    # 每个 agent 是一个完整 CephContext 的进程, 单机内存是硬约束.
    local est_mib=$(( OSD_COUNT * 200 ))
    if (( est_mib >= 32768 )); then
        log "警告: $OSD_COUNT 个 agent 按 200 MiB/进程估算约 $((est_mib / 1024)) GiB 常驻内存,"
        log "      单机可能放不下. 若失败请降低 --osd-count 或分散到多台机器运行."
    fi

    if [[ ! -x "$DAEMON_BIN" ]]; then
        log "未找到 $DAEMON_BIN, 尝试现场编译"
        bash "$here/build-kv-osd-agent-daemon.sh" "$(dirname "$DAEMON_BIN")" \
            || die "编译 kv-osd-agent-daemon 失败"
    fi
    [[ -x "$DAEMON_BIN" ]] || die "kv-osd-agent-daemon 不可执行: $DAEMON_BIN"

    mkdir -p "$RUN_DIR"
    REPORT="$RUN_DIR/report.txt"
    METRICS="$RUN_DIR/metrics.csv"
    : >"$REPORT"
    echo "phase,role,proc_count,total_rss_mib,total_cpu_pct,avg_rss_mib,sampled_at" >"$METRICS"

    log "run dir     : $RUN_DIR"
    log "osd count   : $OSD_COUNT"
    log "kv pool     : $KV_POOL (kvns x $KVNS_COUNT)"
    log "agent lib   : $AGENT_LIB"
    log "daemon      : $DAEMON_BIN"
    if [[ -n "$STOP_AFTER" ]]; then
        log "stop after  : $STOP_AFTER"
        if [[ "$KEEP_CLUSTER" -eq 0 ]]; then
            log "注意: 指定了 --stop-after 但没加 --keep, 脚本退出时仍会杀掉集群与 agent"
        fi
    fi
}

# ------------------------------- P1 cluster -------------------------------
BOOTSTRAP_RESULT=""
CEPH_BIN=""
CEPH_CONF=""
ADMIN_KEYRING=""
BUILD_DIR=""

patch_bootstrap() {
    # 仓库里的 bootstrap_mon_osds.sh 有几处笔误 (详见 README). 为了不改动原文件,
    # 这里在 run-dir 下生成一份修正副本再执行.
    local src="$here/bootstrap_mon_osds.sh"
    local dst="$RUN_DIR/bootstrap_mon_osds.patched.sh"

    python3 - "$src" "$dst" <<'PY'
import pathlib
import sys

src_path, dst_path = sys.argv[1], sys.argv[2]
# 显式指定 utf-8: 构建容器里常见 LANG=C, 默认编码会是 ascii, 读中文注释会崩.
text = pathlib.Path(src_path).read_text(encoding="utf-8")

replacements = [
    # 变量未加 $, 会把字面量 "PLUGIN_DIR" 当路径判断, 必然失败
    ('[[ -d "PLUGIN_DIR" ]]', '[[ -d "$PLUGIN_DIR" ]]'),
    # 同上, 字符串字面量恒为真, 且输出的是字面量
    ('[[ -n "detected" ]]', '[[ -n "$detected" ]]'),
    ("printf '%s\\n' \"detected\"", "printf '%s\\n' \"$detected\""),
    # 变量名笔误: 定义的是 OSD_COUN
    ('OSD_COUNT="${1:-$OSD_COUNT}"', 'OSD_COUNT="${1:-$OSD_COUN}"'),
]

for old, new in replacements:
    if old not in text:
        print(f"WARN: pattern not found, upstream may have changed: {old}", file=sys.stderr)
    text = text.replace(old, new)

# printf 里的 &s 应为 %s
fixed = text.replace('= &s\\n', '= %s\\n')
if fixed == text:
    print("WARN: no '&s' printf format found to fix", file=sys.stderr)
text = fixed

pathlib.Path(dst_path).write_text(text, encoding="utf-8")
print(f"patched bootstrap -> {dst_path}")
PY

    chmod +x "$dst"
    printf '%s' "$dst"
}

bootstrap_cluster() {
    phase "P1 创建本地集群 ($OSD_COUNT OSDs)"

    local patched
    patched=$(patch_bootstrap)

    local build_dir=${CEPH_BUILD_DIR:-$(pwd -P)}
    log "执行 bootstrap: osd_count=$OSD_COUNT mon_ip=${MON_IP:-auto} build_dir=$build_dir"
    bash "$patched" "$OSD_COUNT" "$MON_IP" "$build_dir" 2>&1 | tee "$RUN_DIR/bootstrap.log"

    BOOTSTRAP_RESULT="$build_dir/manual-ceph/bootstrap_result.txt"
    [[ -f "$BOOTSTRAP_RESULT" ]] || die "bootstrap 未生成结果文件: $BOOTSTRAP_RESULT"

    BUILD_DIR="$build_dir"
    CEPH_BIN="$BUILD_DIR/bin/ceph"
    CEPH_CONF="$BUILD_DIR/ceph.conf"
    ADMIN_KEYRING="$BUILD_DIR/manual-ceph/ceph.client.admin.keyring"

    [[ -x "$CEPH_BIN" ]] || die "找不到 ceph 客户端: $CEPH_BIN"
    [[ -f "$CEPH_CONF" ]] || die "找不到 ceph.conf: $CEPH_CONF"
    [[ -f "$ADMIN_KEYRING" ]] || die "找不到 admin keyring: $ADMIN_KEYRING"

    export LD_LIBRARY_PATH="$BUILD_DIR/lib:$BUILD_DIR/external/lib:${LD_LIBRARY_PATH:-}"
    export CEPH_DEV=1

    local cfg_mon
    cfg_mon=$(awk -F' = ' '$1=="mon_host"{print $2}' "$BOOTSTRAP_RESULT")
    [[ -n "$cfg_mon" ]] || die "结果文件里没有 mon_host"

    # 单次 awk + 单次 read 解析, 避免 3×N 个子进程 (1000 OSD 时是 3000 个)
    OSD_IDS=()
    OSD_KEYS=()
    OSD_UUIDS=()
    local -A id_map=() key_map=() uuid_map=()
    local k v
    while IFS=$'\t' read -r k v; do
        case "$k" in
            osd_id_*) id_map[${k#osd_id_}]="$v" ;;
            osd_key_*) key_map[${k#osd_key_}]="$v" ;;
            osd_uuid_*) uuid_map[${k#osd_uuid_}]="$v" ;;
        esac
    done < <(awk -F' = ' '/^osd_(id|key|uuid)_[0-9]+ /{print $1 "\t" $2}' "$BOOTSTRAP_RESULT")

    local n id key uuid
    for ((n = 1; n <= OSD_COUNT; n++)); do
        id=${id_map[$n]:-}
        key=${key_map[$n]:-}
        uuid=${uuid_map[$n]:-}
        [[ -n "$id" && -n "$key" && -n "$uuid" ]] || die "结果文件缺少第 $n 个 OSD 的信息"
        OSD_IDS+=("$id")
        OSD_KEYS+=("$key")
        OSD_UUIDS+=("$uuid")
    done

    MON_HOST="$cfg_mon"
    if [[ -z "$MON_IP" ]]; then
        MON_IP=$(printf '%s' "$cfg_mon" | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n1)
    fi
    [[ -n "$MON_IP" ]] || die "无法从 mon_host 解析 IP: $cfg_mon"
    OSD_IP=${OSD_IP:-$MON_IP}

    log "mon_host=$MON_HOST  mon_ip=$MON_IP  osd_ip=$OSD_IP"
    log "osd ids: ${OSD_IDS[*]}"

    # 稳定性检查: mon 可达 + 注册的 OSD 数量与预期一致
    local listed_count
    listed_count=$(ceph_cli osd ls 2>/dev/null | grep -c '[0-9]' || true)
    check "P1 mon 可访问且 osd 已注册" \
        "$([[ "$listed_count" -ge "$OSD_COUNT" ]] && echo 1 || echo 0)" \
        "ceph osd ls => $listed_count (expect >= $OSD_COUNT)"
}

ceph_cli() {
    "$CEPH_BIN" -c "$CEPH_CONF" -n client.admin -k "$ADMIN_KEYRING" "$@"
}

# ------------------------------- P2 扩容 -------------------------------
declare -a AGENT_PID=()
declare -a AGENT_REQ_FD=()
declare -a AGENT_RESP_FD=()
declare -a AGENT_ADDR=()

spawn_agent() {
    local idx=$1
    local osd_id=${OSD_IDS[$idx]}
    local port=$((BASE_PORT + idx))
    local addr="$OSD_IP:$port"
    local req="$RUN_DIR/agent-$idx.req"
    local resp="$RUN_DIR/agent-$idx.resp"
    local logf="$RUN_DIR/agent-$idx.log"

    rm -f "$req" "$resp"
    mkfifo "$req" "$resp"

    "$DAEMON_BIN" \
        --library "$AGENT_LIB" \
        --mon-host "$MON_HOST" \
        --osd-id "$osd_id" \
        --osd-key "${OSD_KEYS[$idx]}" \
        --osd-uuid "${OSD_UUIDS[$idx]}" \
        --addrs "$addr" \
        --heartbeat-interval "$HEARTBEAT_INTERVAL" \
        --boot-beacon-delay "$BOOT_DELAY" \
        --cmd-timeout "$CMD_TIMEOUT" \
        <"$req" >"$resp" 2>"$logf" &

    AGENT_PID[$idx]=$!
    AGENT_ADDR[$idx]="$addr"

    # 打开请求写端(阻塞到子进程打开读端, 子进程 exec 时即打开, 很快),
    # 再打开响应读端. 这里刻意不等 READY: 让一批 agent 并行做 MON 认证,
    # 总耗时从"每台累加"变成"取最慢的那台".
    local w r
    exec {w}>"$req"
    exec {r}<"$resp"
    AGENT_REQ_FD[$idx]=$w
    AGENT_RESP_FD[$idx]=$r
}

await_agent_ready() {
    local idx=$1
    local r=${AGENT_RESP_FD[$idx]:-}
    local osd_id=${OSD_IDS[$idx]}
    local logf="$RUN_DIR/agent-$idx.log"

    local line=""
    if ! IFS= read -r -t "$READY_TIMEOUT" -u "$r" line; then
        log "agent $idx (osd.$osd_id) 未在 ${READY_TIMEOUT}s 内就绪, 日志尾部:"
        tail -n 20 "$logf" >&2 || true
        die "agent osd.$osd_id 启动失败"
    fi
    [[ "$line" == READY* ]] || die "agent osd.$osd_id 返回了意外响应: $line"
}

daemon_cmd() {
    local idx=$1
    shift
    local message="$*"
    local w=${AGENT_REQ_FD[$idx]:-}
    local r=${AGENT_RESP_FD[$idx]:-}
    [[ -n "$w" && -n "$r" ]] || die "agent $idx 未启动"

    printf '%s\n' "$message" >&"$w"
    local line=""
    if ! IFS= read -r -t "$CMD_TIMEOUT" -u "$r" line; then
        die "agent $idx 对 '$message' 无响应 (超时 ${CMD_TIMEOUT}s)"
    fi
    printf '%s\n' "$line"
}

daemon_ok() {  # daemon_ok <idx> <cmd...> → 返回 0 当 agent 返回码为 0
    local idx=$1
    shift
    local line code
    line=$(daemon_cmd "$idx" "$@")
    code=$(awk '{print $2}' <<<"$line")
    if [[ "$code" != "0" ]]; then
        log "agent $idx: '$*' -> $line"
        return 1
    fi
    return 0
}

osd_flags() {  # 输出 "id up in" 每行一条
    ceph_cli osd dump --format=json | python3 -c '
import json, sys
data = json.load(sys.stdin)
for osd in data.get("osds", []):
    print(osd["osd"], osd.get("up", 0), osd.get("in", 0))
'
}

wait_all_up() {
    local deadline=$((SECONDS + BOOT_TIMEOUT))
    local want=" ${OSD_IDS[*]} "

    while ((SECONDS < deadline)); do
        local up_count=0 total=0
        while read -r id up _in; do
            [[ "$want" == *" $id "* ]] || continue
            total=$((total + 1))
            [[ "$up" == "1" ]] && up_count=$((up_count + 1))
        done < <(osd_flags)

        if [[ "$total" -ge "${#OSD_IDS[@]}" && "$up_count" -eq "${#OSD_IDS[@]}" ]]; then
            return 0
        fi
        printf '\r  waiting: %d/%d up' "$up_count" "${#OSD_IDS[@]}" >&2
        sleep "$POLL_INTERVAL"
    done
    printf '\n' >&2
    return 1
}

scale_out() {
    phase "P2 DPU 扩容 ($OSD_COUNT 个 agent, batch=$START_BATCH)"

    # 分批并行拉起: 同批 agent 并发完成 MON 认证, 批次之间留间隔避免冲击 MON.
    # 1000 节点若逐个 sleep 1 光启动就要 1000s.
    local i j batch_start=0
    for ((i = 0; i < OSD_COUNT; i++)); do
        spawn_agent "$i"
        if (( (i + 1) % START_BATCH == 0 || i == OSD_COUNT - 1 )); then
            for ((j = batch_start; j <= i; j++)); do
                await_agent_ready "$j"
            done
            batch_start=$((i + 1))
            log "agent 就绪 $((i + 1))/$OSD_COUNT"
            if (( i < OSD_COUNT - 1 )); then sleep "$START_DELAY"; fi
        fi
    done

    log "等待所有 OSD 变为 up ..."
    if wait_all_up; then
        pass "P2 所有 OSD 变 up" "count=$OSD_COUNT"
    else
        fail "P2 所有 OSD 变 up" "超时 ${BOOT_TIMEOUT}s"
        die "扩容未完成, 终止后续阶段 (见 $RUN_DIR/agent-*.log)"
    fi

    # up 之后放回 CRUSH: bootstrap 里每个 OSD 被 'osd out' 过, weight 为 0,
    # 所以此时 in=false. 这里给它们建各自的 host bucket 并设置权重.
    log "将 OSD 放回 CRUSH (weight=1.0, host=dpu-N) ..."
    local progress_step=$(( OSD_COUNT / 10 ))
    (( progress_step > 0 )) || progress_step=1
    for ((i = 0; i < OSD_COUNT; i++)); do
        local osd_id=${OSD_IDS[$i]}
        ceph_cli osd crush set "osd.$osd_id" 1.0 root=default "host=dpu-$osd_id" \
            >/dev/null 2>&1 || log "WARN: crush set osd.$osd_id 失败"
        if (( (i + 1) % progress_step == 0 )); then
            log "  crush set: $((i + 1))/$OSD_COUNT"
        fi
    done

    sleep 2
    local in_ok=1
    local detail=""
    while read -r id up in_flag; do
        [[ " ${OSD_IDS[*]} " == *" $id "* ]] || continue
        if [[ "$up" != "1" || "$in_flag" != "1" ]]; then
            in_ok=0
            detail+="osd.$id(up=$up,in=$in_flag) "
        fi
    done < <(osd_flags)
    check "P2 所有 OSD 为 up + in" "$in_ok" "${detail:-all up in}"

    ceph_cli osd tree >"$RUN_DIR/osd-tree-after-scaleout.txt" 2>&1 || true
}

# ------------------------------- P3 KVNS -------------------------------
pool_name_for() {
    local kv_pool=$1
    local kvns=$2
    printf '%s-%s-%s-pool' "$kv_pool" "$kvns" "${#kv_pool}"
}

crush_root_name() { printf '%s-root' "$1"; }
crush_rule_name() { printf '%s-rule' "$1"; }

report_kvns() {
    phase "P3 模拟上报 KV NS"

    local ids_csv
    ids_csv=$(IFS=,; printf '%s' "${OSD_IDS[*]}")

    local root rule
    root=$(crush_root_name "$KV_POOL")
    rule=$(crush_rule_name "$KV_POOL")

    local ok=1
    daemon_ok 0 create-crush-root "$KV_POOL" "$ids_csv" \
        || { ok=0; log "create-crush-root 失败"; }
    check "P3 创建 CRUSH root ($root)" "$ok"

    local k ns
    local ns_ok=1
    for ((k = 1; k <= KVNS_COUNT; k++)); do
        ns="$KVNS_PREFIX-$k"
        if ! daemon_ok 0 create-pool "$KV_POOL" "$ns"; then
            ns_ok=0
            log "create-pool $KV_POOL/$ns 失败"
        fi
    done
    check "P3 上报 $KVNS_COUNT 个 KVNS" "$ns_ok"

    verify_kvns_topology
}

verify_kvns_topology() {
    local root rule
    root=$(crush_root_name "$KV_POOL")
    rule=$(crush_rule_name "$KV_POOL")

    # 1) CRUSH root 存在, 且包含全部 OSD
    local root_report
    root_report=$(ceph_cli osd crush dump --format=json | python3 -c '
import json, sys

root_name = sys.argv[1]
data = json.load(sys.stdin)

target = [b for b in data.get("buckets", []) if b.get("name") == root_name]
if not target:
    print("MISSING 0")
    sys.exit(0)
print("FOUND", target[0].get("id"))
' "$root")

    if [[ "$root_report" == FOUND* ]]; then
        local root_id
        root_id=$(awk '{print $2}' <<<"$root_report")
        pass "P3 CRUSH root 存在" "$root (id=$root_id)"
    else
        fail "P3 CRUSH root 存在" "$root 未找到"
        return
    fi

    # 2) root 下(含嵌套)的 OSD 集合 == 上报的 OSD 集合
    local members
    members=$(ceph_cli osd crush dump --format=json | python3 -c '
import json, sys

root_name = sys.argv[1]
data = json.load(sys.stdin)
buckets = {b["id"]: b for b in data.get("buckets", [])}
target = next((b for b in data.get("buckets", []) if b.get("name") == root_name), None)
if target is None:
    print("")
    sys.exit(0)

found = set()
stack = [target["id"]]
while stack:
    bid = stack.pop()
    for item in buckets.get(bid, {}).get("items", []):
        if item.get("id") is None:
            continue
        if item["id"] >= 0:
            found.add(int(item["id"]))
        else:
            stack.append(item["id"])
print(",".join(str(x) for x in sorted(found)))
' "$root")

    local expected
    expected=$(printf '%s\n' "${OSD_IDS[@]}" | sort -n | paste -sd, -)
    if [[ "$members" == "$expected" ]]; then
        pass "P3 root 内含全部上报 OSD" "members=$members"
    else
        fail "P3 root 内含全部上报 OSD" "expected=$expected actual=${members:-<none>}"
    fi

    # 3) CRUSH rule 存在且绑定到该 root
    local rule_ok
    rule_ok=$(ceph_cli osd crush rule dump --format=json | python3 -c '
import json, sys

rule_name = sys.argv[1]
root_name = sys.argv[2]
data = json.load(sys.stdin)
rules = data if isinstance(data, list) else data.get("rules", [])
for r in rules:
    if r.get("rule_name") != rule_name:
        continue
    for step in r.get("steps", []):
        if step.get("op") == "take" and step.get("item_name") == root_name:
            print("1")
            sys.exit(0)
    print("0")
    sys.exit(0)
print("missing")
' "$rule" "$root")
    check "P3 CRUSH rule 存在且指向 $root" "$([[ "$rule_ok" == "1" ]] && echo 1 || echo 0)" "rule=$rule"

    # 4) 每个 KVNS 对应的 ceph pool 存在且绑定到该 rule
    local k ns pool actual_pool_rule pool_ok=1 detail=""
    for ((k = 1; k <= KVNS_COUNT; k++)); do
        ns="$KVNS_PREFIX-$k"
        pool=$(pool_name_for "$KV_POOL" "$ns")
        if ! ceph_cli osd pool get "$pool" crush_rule >/dev/null 2>&1; then
            pool_ok=0
            detail+="$pool(缺失) "
            continue
        fi
        actual_pool_rule=$(ceph_cli osd pool get "$pool" crush_rule 2>/dev/null | awk '{print $2}')
        if [[ "$actual_pool_rule" != "$rule" ]]; then
            pool_ok=0
            detail+="$pool(rule=$actual_pool_rule) "
        fi
    done
    check "P3 KVNS pool 命名与 rule 绑定一致" "$pool_ok" "${detail:-$KVNS_COUNT pools ok}"

    ceph_cli osd crush rule dump >"$RUN_DIR/crush-rules.txt" 2>&1 || true
    ceph_cli osd pool ls detail >"$RUN_DIR/pools.txt" 2>&1 || true
}

# ------------------------------- P4 度量 -------------------------------
CLK_TCK=$(getconf CLK_TCK 2>/dev/null || true)
[[ "$CLK_TCK" =~ ^[1-9][0-9]*$ ]] || CLK_TCK=100

# 一次性扫描一批进程的 /proc, 输出 "<pid> <rss_kb> <threads> <ticks>"。
# 关键点: 每批只起 3 个 awk 进程, 而不是每进程 3 个. 1000 个 agent 时
# 后者是 3000 个子进程/次采样, 前者是 3 个.
scan_procs() {
    local -a pids=("$@")
    local -a stat_files=() status_files=()
    local pid
    for pid in "${pids[@]}"; do
        [[ -r "/proc/$pid/stat" ]] && stat_files+=("/proc/$pid/stat")
        [[ -r "/proc/$pid/status" ]] && status_files+=("/proc/$pid/status")
    done

    local -A tick_map=() rss_map=() th_map=()
    local key value
    if (( ${#stat_files[@]} > 0 )); then
        while read -r key value; do tick_map[$key]=$value; done < <(
            # 从 /proc/<pid>/stat 的路径里取 pid: 先去掉末段文件名, 再按 / 或 \ 切.
            awk '{sub(/^.*\) /, ""); p = FILENAME; sub(/[\/\\][^\/\\]*$/, "", p);
                  n = split(p, a, /[\/\\]/); print a[n], $12 + $13}' \
                "${stat_files[@]}" 2>/dev/null
        )
    fi
    if (( ${#status_files[@]} > 0 )); then
        while read -r key value; do rss_map[$key]=$value; done < <(
            awk '/^VmRSS:/{p = FILENAME; sub(/[\/\\][^\/\\]*$/, "", p);
                  n = split(p, a, /[\/\\]/); print a[n], $2}' \
                "${status_files[@]}" 2>/dev/null
        )
        while read -r key value; do th_map[$key]=$value; done < <(
            awk '/^Threads:/{p = FILENAME; sub(/[\/\\][^\/\\]*$/, "", p);
                  n = split(p, a, /[\/\\]/); print a[n], $2}' \
                "${status_files[@]}" 2>/dev/null
        )
    fi

    for pid in "${pids[@]}"; do
        printf '%s %s %s %s\n' "$pid" "${rss_map[$pid]:-0}" "${th_map[$pid]:-0}" \
            "${tick_map[$pid]:-0}"
    done
}

sample_resources() {  # sample_resources <phase>
    local label=$1
    local -a roles=() pids=()

    local i pid
    for ((i = 0; i < OSD_COUNT; i++)); do
        pid=${AGENT_PID[$i]:-}
        [[ -n "$pid" ]] || continue
        kill -0 "$pid" 2>/dev/null || continue
        roles+=("agent")
        pids+=("$pid")
    done

    local mon_pids
    mon_pids=$(pgrep -x ceph-mon 2>/dev/null || true)
    for pid in $mon_pids; do
        roles+=("mon")
        pids+=("$pid")
    done

    if (( ${#pids[@]} == 0 )); then
        log "$label: 没有可采样的进程"
        return 0
    fi

    local -A before=() after=()
    local key rss threads ticks
    while read -r key rss threads ticks; do
        before[$key.rss]=$rss
        before[$key.t]=$ticks
    done < <(scan_procs "${pids[@]}")

    sleep "$SAMPLE_SECONDS"

    while read -r key rss threads ticks; do
        after[$key.rss]=$rss
        after[$key.t]=$ticks
    done < <(scan_procs "${pids[@]}")

    # 只做整体汇总: 按角色(agent / mon)累加, 不逐进程记录
    local -A cnt=() rss_sum=() pct_sum=()
    local idx role delta pct k_rss k_t
    for idx in "${!pids[@]}"; do
        pid=${pids[$idx]}
        role=${roles[$idx]}
        k_rss="${pid}.rss"
        k_t="${pid}.t"
        [[ -n "${after[$k_rss]:-}" ]] || continue   # 采样窗口内进程消失

        delta=$(( ${after[$k_t]:-0} - ${before[$k_t]:-0} ))
        (( delta < 0 )) && delta=0
        # 100 倍定点, 避免浮点计算
        pct=$(( delta * 10000 / (CLK_TCK * SAMPLE_SECONDS) ))

        cnt[$role]=$(( ${cnt[$role]:-0} + 1 ))
        rss_sum[$role]=$(( ${rss_sum[$role]:-0} + ${after[$k_rss]:-0} ))
        pct_sum[$role]=$(( ${pct_sum[$role]:-0} + pct ))
    done

    local now_iso c total_kb total_pct mib_x10 avg_mib
    now_iso=$(date +%Y-%m-%dT%H:%M:%S)

    {
        echo "---- $label 资源占用 ----"
        # 表头用 ASCII: 中文是多字节, printf 按字节补空格会错位
        printf '  %-6s %6s %14s %10s %9s\n' "role" "procs" "total" "avg" "cpu%"
    } >>"$REPORT"

    for role in agent mon; do
        c=${cnt[$role]:-0}
        (( c > 0 )) || continue
        total_kb=${rss_sum[$role]:-0}
        total_pct=${pct_sum[$role]:-0}
        mib_x10=$(( total_kb * 10 / 1024 ))
        avg_mib=$(( total_kb / (c * 1024) ))

        printf '  %-6s %8d %10d.%d MiB %7d MiB %6d.%02d%%\n' \
            "$role" "$c" $(( mib_x10 / 10 )) $(( mib_x10 % 10 )) "$avg_mib" \
            $(( total_pct / 100 )) $(( total_pct % 100 )) >>"$REPORT"

        printf '%s,%s,%d,%d.%d,%d.%02d,%d,%s\n' \
            "$label" "$role" "$c" $(( mib_x10 / 10 )) $(( mib_x10 % 10 )) \
            $(( total_pct / 100 )) $(( total_pct % 100 )) "$avg_mib" "$now_iso" >>"$METRICS"

        log "$label/$role: 进程=${c}, 合计内存=$(( mib_x10 / 10 )).$(( mib_x10 % 10 )) MiB, 均值=${avg_mib} MiB, 合计CPU=$(( total_pct / 100 )).$(printf '%02d' $(( total_pct % 100 )))%"
    done
}

collect_ceph_state() {  # collect_ceph_state <tag>
    local tag=$1
    ceph_cli -s >"$RUN_DIR/ceph-status-$tag.txt" 2>&1 || true
    ceph_cli osd tree >"$RUN_DIR/ceph-osd-tree-$tag.txt" 2>&1 || true
    ceph_cli osd df tree >"$RUN_DIR/ceph-osd-df-$tag.txt" 2>&1 || true
    ceph_cli health detail >"$RUN_DIR/ceph-health-$tag.txt" 2>&1 || true
    ceph_cli mon stat >"$RUN_DIR/ceph-mon-stat-$tag.txt" 2>&1 || true
}

measure_scale_out() {
    phase "P4 扩容后资源占用"
    collect_ceph_state "scaleout"
    sample_resources "scaleout"

    {
        echo
        echo "---- ceph -s (scale-out) ----"
        cat "$RUN_DIR/ceph-status-scaleout.txt"
        echo
        echo "---- ceph osd df tree (scale-out) ----"
        cat "$RUN_DIR/ceph-osd-df-scaleout.txt"
    } >>"$REPORT"
}

# ------------------------------- P5 缩容 -------------------------------
scale_in() {
    phase "P5 DPU 缩容"

    local i
    local out_ok=1
    for ((i = 0; i < OSD_COUNT; i++)); do
        daemon_ok "$i" osd-out || { out_ok=0; log "osd-out osd.${OSD_IDS[$i]} 失败"; }
    done
    check "P5 全部 OSD osd out" "$out_ok"

    local rm_ok=1
    for ((i = 0; i < OSD_COUNT; i++)); do
        daemon_ok "$i" crush-rm || { rm_ok=0; log "crush-rm osd.${OSD_IDS[$i]} 失败"; }
    done
    check "P5 全部 OSD 从 CRUSH 移除" "$rm_ok"

    # 校验: 所有 OSD in=0, 且不再出现在任何 bucket 里
    local in_zero=1 detail=""
    while read -r id _up in_flag; do
        [[ " ${OSD_IDS[*]} " == *" $id "* ]] || continue
        if [[ "$in_flag" != "0" ]]; then
            in_zero=0
            detail+="osd.$id(in=$in_flag) "
        fi
    done < <(osd_flags)
    check "P5 全部 OSD 状态为 out" "$in_zero" "${detail:-all out}"

    local still_member
    still_member=$(ceph_cli osd crush dump --format=json | python3 -c '
import json, sys
expected = set(int(x) for x in sys.argv[1].split(",") if x.strip())
data = json.load(sys.stdin)
found = set()
for b in data.get("buckets", []):
    for item in b.get("items", []):
        if item.get("id") is not None and item["id"] >= 0:
            found.add(int(item["id"]))
print(",".join(str(x) for x in sorted(expected & found)))
' "$(IFS=,; printf '%s' "${OSD_IDS[*]}")")
    check "P5 CRUSH 中不再包含这些 OSD" "$([[ -z "$still_member" ]] && echo 1 || echo 0)" \
        "残留=${still_member:-无}"

    # 删 pool 必须在删 rule 之前, 否则 rule 被 pool 引用会 EBUSY
    local k ns del_ok=1
    for ((k = 1; k <= KVNS_COUNT; k++)); do
        ns="$KVNS_PREFIX-$k"
        daemon_ok 0 delete-pool "$KV_POOL" "$ns" || { del_ok=0; log "delete-pool $ns 失败"; }
    done
    check "P5 删除全部 KVNS pool" "$del_ok"

    local ids_csv
    ids_csv=$(IFS=,; printf '%s' "${OSD_IDS[*]}")
    if daemon_ok 0 delete-crush-root "$KV_POOL" "$ids_csv"; then
        pass "P5 删除 CRUSH root/rule"
    else
        fail "P5 删除 CRUSH root/rule"
    fi

    local root rule
    root=$(crush_root_name "$KV_POOL")
    rule=$(crush_rule_name "$KV_POOL")
    local gone
    gone=$(ceph_cli osd crush dump --format=json | python3 -c '
import json, sys

names = {sys.argv[1], sys.argv[2]}
data = json.load(sys.stdin)
left = [b.get("name") for b in data.get("buckets", []) if b.get("name") in names]
rules = data.get("rules") or []
left += [r.get("rule_name") for r in rules if r.get("rule_name") in names]
print(",".join(x for x in left if x))
' "$root" "$rule")
    check "P5 root/rule 已从 CRUSH 消失" "$([[ -z "$gone" ]] && echo 1 || echo 0)" \
        "残留=${gone:-无}"

    collect_ceph_state "scalein"
    sample_resources "scalein"

    {
        echo
        echo "---- ceph -s (scale-in) ----"
        cat "$RUN_DIR/ceph-status-scalein.txt"
    } >>"$REPORT"

    # 缩容后仍然让 agent 进程存活一段时间再退出, 这样上面的采样才有效
    log "缩容后 agent 仍然存活, 资源采样已完成"
}

# ------------------------------- 收尾 -------------------------------
cleanup() {
    local exit_code=$?
    set +e

    if [[ "$exit_code" -ne 0 && "$KEEP_ON_FAILURE" -eq 0 ]]; then
        KEEP_CLUSTER=0
    fi
    if [[ "$exit_code" -ne 0 && "$KEEP_ON_FAILURE" -eq 1 ]]; then
        log "失败且 keep-on-failure 生效, 保留集群与 agent 进程供排查"
        return
    fi

    phase "P6 收尾"

    local i
    for ((i = 0; i < OSD_COUNT; i++)); do
        local w=${AGENT_REQ_FD[$i]:-}
        if [[ -n "$w" ]]; then
            # daemon 可能已经退出, 写已关闭的 fifo 会触发 SIGPIPE, 必须兜住
            { printf 'quit\n' >&"$w"; } 2>/dev/null || true
        fi
    done
    sleep 1
    for ((i = 0; i < OSD_COUNT; i++)); do
        local pid=${AGENT_PID[$i]:-}
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null
        fi
    done
    wait 2>/dev/null

    if [[ "$KEEP_CLUSTER" -eq 0 ]]; then
        if [[ -f "$BUILD_DIR/manual-ceph/mon.a.pid" ]]; then
            local mon_pid
            mon_pid=$(cat "$BUILD_DIR/manual-ceph/mon.a.pid" 2>/dev/null || true)
            if [[ -n "$mon_pid" ]] && kill -0 "$mon_pid" 2>/dev/null; then
                log "停止 ceph-mon (pid $mon_pid)"
                kill "$mon_pid" 2>/dev/null || true
            fi
        fi
    else
        log "按 --keep 要求保留集群"
    fi
}
trap cleanup EXIT

# ------------------------------- 主流程 -------------------------------
final_summary() {
    phase "结果汇总"
    {
        echo
        echo "================ SUMMARY ================"
        echo "PASS: $PASS_COUNT   FAIL: $FAIL_COUNT"
        if [[ "$FAIL_COUNT" -gt 0 ]]; then
            echo "失败项:"
            local line
            for line in "${FAIL_LINES[@]}"; do
                echo "  - $line"
            done
        fi
        echo "metrics : $METRICS"
        echo "run dir : $RUN_DIR"
        echo "========================================="
    } | tee -a "$REPORT"

    [[ "$FAIL_COUNT" -eq 0 ]]
}

# --stop-after 用: 打印汇总后提前收尾
stop_here() {
    local rc=0
    final_summary || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        log "已按 --stop-after=$STOP_AFTER 提前结束 (已完成阶段全部通过)"
    else
        log "已按 --stop-after=$STOP_AFTER 提前结束, 但存在失败项"
    fi
    return "$rc"
}

main() {
    preflight
    bootstrap_cluster
    if [[ "$STOP_AFTER" == "p1" ]]; then stop_here || return $?; return 0; fi

    scale_out
    if [[ "$STOP_AFTER" == "p2" ]]; then stop_here || return $?; return 0; fi

    report_kvns
    if [[ "$STOP_AFTER" == "p3" ]]; then stop_here || return $?; return 0; fi

    measure_scale_out
    if [[ "$STOP_AFTER" == "p4" ]]; then stop_here || return $?; return 0; fi

    scale_in
    final_summary
}

main "$@"

#!/usr/bin/env bash
#
# MIT License
#
# Copyright (c) 2026 Huawei Technologies Co., Ltd. All rights reserved.
#
# 单独编译 kv-osd-agent-daemon, 不修改 CMakeLists.txt.
# 该工具只依赖 kv_agent 的 C ABI 头文件 (不引入任何 Ceph 头), 运行时用 dlopen
# 加载 libkv_agent.so, 因此编译命令只需要 -I<agent>/include 和 -ldl.
#
# 用法:
#   ./build-kv-osd-agent-daemon.sh [输出目录]
#   CXX=g++-13 ./build-kv-osd-agent-daemon.sh
#
set -Eeuo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
agent_dir=$(cd "$here/.." && pwd)
out_dir=${1:-$agent_dir/build/bin}
cxx=${CXX:-c++}

mkdir -p "$out_dir"

"$cxx" -std=c++17 -O2 -Wall -Wextra \
    -I"$agent_dir/include" \
    -o "$out_dir/kv-osd-agent-daemon" \
    "$here/kv-osd-agent-daemon.cc" \
    -ldl

echo "built: $out_dir/kv-osd-agent-daemon"

/**
 * MIT License
 *
 * Copyright (c) 2026 Huawei Technologies Co., Ltd. All rights reserved.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */
// -*- mode:C++; tab-width:8; c-basic-offset:2; indent-tabs-mode:t -*-
// vim: ts=8 sw=2 smarttab

/*
 * kv-osd-agent-daemon —— 常驻的 OSD Agent 进程, 供大集群冒烟脚本驱动.
 *
 * 为什么需要它:
 *   kv_agent_* 是进程内 API, 没有跨进程控制面. 而"一个 DPU = 一个 OSD Agent
 *   进程"是这个测试要模拟的拓扑, 所以每个 agent 必须独立成进程, 又必须能被
 *   shell 脚本驱动去执行 create_pool / osd_out 等操作. 本工具在两者之间加一层
 *   极简的 stdin/stdout 文本协议.
 *
 * 与已有 kv-osd-agent-smoke.c 的关系:
 *   那个工具是"一次性生命周期"冒烟: create -> init -> start -> sleep -> destroy.
 *   本工具是"常驻 + 受控": init 之后停在命令循环里, 直到收到 quit.
 *   两者都通过 dlopen 加载 libkv_agent.so, 走同一份 C ABI, 因此本工具同时也
 *   验证了 ABI 在独立进程中的可用性.
 *
 * 关键实现细节:
 *   1) agent 内部的 AGENT_LOG 走 std::cout (AgentLogger::log), 会污染协议流.
 *      因此在创建 agent 之前把 fd1 重定向到 fd2(stderr), 另存一份原始 stdout
 *      作为协议通道. 这样 agent 日志进 log 文件, 协议流保持干净.
 *   2) 所有 _async 调用都用一个 互斥量+条件变量 同步等回调; 回调在 agent 的
 *      worker 线程里执行, 等待方是主线程, 不存在重入.
 */

#include <dlfcn.h>

#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <mutex>
#include <sstream>
#include <string>
#include <vector>

#include <unistd.h>

#include "KVAgent.h"

namespace
{

// ---------------------------------------------------------------------------
// 动态加载的 ABI
// ---------------------------------------------------------------------------

using kv_agent_get_abi_version_fn = uint32_t (*)(void);
using kv_agent_create_fn = kv_agent_handle* (*)(void);
using kv_agent_init_fn = int32_t (*)(kv_agent_handle*, const kv_osd_agent_config*, uint32_t,
                                     size_t, const char*);
using kv_agent_is_initialized_fn = int32_t (*)(kv_agent_handle*);
using kv_agent_is_online_fn = int32_t (*)(kv_agent_handle*);
using kv_agent_start_heartbeat_fn = int32_t (*)(kv_agent_handle*);
using kv_agent_stop_heartbeat_fn = int32_t (*)(kv_agent_handle*);
using kv_agent_destroy_fn = void (*)(kv_agent_handle*);
using kv_agent_set_timeout_down_callback_fn = int32_t (*)(kv_agent_handle*, void (*)(void));
using kv_agent_create_crush_root_fn = int32_t (*)(kv_agent_handle*, char*, uint32_t, int32_t*,
                                                  uint32_t, kv_agent_async_cb, void*);
using kv_agent_delete_crush_root_fn = int32_t (*)(kv_agent_handle*, char*, uint32_t, int32_t*,
                                                  uint32_t, kv_agent_async_cb, void*);
using kv_agent_create_ceph_pool_fn = int32_t (*)(kv_agent_handle*, char*, uint32_t, char*, uint32_t,
                                                 kv_agent_async_cb, void*);
using kv_agent_delete_ceph_pool_fn = int32_t (*)(kv_agent_handle*, char*, uint32_t, char*, uint32_t,
                                                 kv_agent_async_cb, void*);
using kv_agent_osd_out_fn = int32_t (*)(kv_agent_handle*, kv_agent_async_cb, void*);
using kv_agent_osd_crush_rm_fn = int32_t (*)(kv_agent_handle*, kv_agent_async_cb, void*);
using kv_agent_is_crush_root_empty_fn = int32_t (*)(kv_agent_handle*, char*, uint32_t, bool*,
                                                    kv_agent_async_cb, void*);

struct AgentApi {
    void* module = nullptr;

    kv_agent_get_abi_version_fn get_abi_version = nullptr;
    kv_agent_create_fn create = nullptr;
    kv_agent_init_fn init = nullptr;
    kv_agent_is_initialized_fn is_initialized = nullptr;
    kv_agent_is_online_fn is_online = nullptr;
    kv_agent_start_heartbeat_fn start_heartbeat = nullptr;
    kv_agent_stop_heartbeat_fn stop_heartbeat = nullptr;
    kv_agent_destroy_fn destroy = nullptr;
    kv_agent_set_timeout_down_callback_fn set_timeout_down_callback = nullptr;
    kv_agent_create_crush_root_fn create_crush_root = nullptr;
    kv_agent_delete_crush_root_fn delete_crush_root = nullptr;
    kv_agent_create_ceph_pool_fn create_ceph_pool = nullptr;
    kv_agent_delete_ceph_pool_fn delete_ceph_pool = nullptr;
    kv_agent_osd_out_fn osd_out = nullptr;
    kv_agent_osd_crush_rm_fn osd_crush_rm = nullptr;
    kv_agent_is_crush_root_empty_fn is_crush_root_empty = nullptr;
};

bool resolve_symbol(void* module, const char* name, void** target)
{
    dlerror();
    *target = dlsym(module, name);
    const char* error = dlerror();
    if (error != nullptr) {
        std::cerr << "dlsym(" << name << ") failed: " << error << std::endl;
        return false;
    }
    return true;
}

bool load_api(const std::string& library, AgentApi* api)
{
    api->module = dlopen(library.c_str(), RTLD_NOW | RTLD_LOCAL);
    if (api->module == nullptr) {
        std::cerr << "dlopen(" << library << ") failed: " << dlerror() << std::endl;
        return false;
    }

    // 逐个人工展开而不是用宏表: 便于编译器做类型检查, 出错信息也直白.
    if (!resolve_symbol(api->module, "kv_agent_get_abi_version",
                        reinterpret_cast<void**>(&api->get_abi_version)) ||
        !resolve_symbol(api->module, "kv_agent_create",
                        reinterpret_cast<void**>(&api->create)) ||
        !resolve_symbol(api->module, "kv_agent_init",
                        reinterpret_cast<void**>(&api->init)) ||
        !resolve_symbol(api->module, "kv_agent_is_initialized",
                        reinterpret_cast<void**>(&api->is_initialized)) ||
        !resolve_symbol(api->module, "kv_agent_is_online",
                        reinterpret_cast<void**>(&api->is_online)) ||
        !resolve_symbol(api->module, "kv_agent_start_heartbeat",
                        reinterpret_cast<void**>(&api->start_heartbeat)) ||
        !resolve_symbol(api->module, "kv_agent_stop_heartbeat",
                        reinterpret_cast<void**>(&api->stop_heartbeat)) ||
        !resolve_symbol(api->module, "kv_agent_destroy",
                        reinterpret_cast<void**>(&api->destroy)) ||
        !resolve_symbol(api->module, "kv_agent_set_timeout_down_callback",
                        reinterpret_cast<void**>(&api->set_timeout_down_callback)) ||
        !resolve_symbol(api->module, "kv_agent_create_crush_root_async",
                        reinterpret_cast<void**>(&api->create_crush_root)) ||
        !resolve_symbol(api->module, "kv_agent_delete_crush_root_async",
                        reinterpret_cast<void**>(&api->delete_crush_root)) ||
        !resolve_symbol(api->module, "kv_agent_create_ceph_pool_async",
                        reinterpret_cast<void**>(&api->create_ceph_pool)) ||
        !resolve_symbol(api->module, "kv_agent_delete_ceph_pool_async",
                        reinterpret_cast<void**>(&api->delete_ceph_pool)) ||
        !resolve_symbol(api->module, "kv_agent_osd_out_async",
                        reinterpret_cast<void**>(&api->osd_out)) ||
        !resolve_symbol(api->module, "kv_agent_osd_crush_rm_async",
                        reinterpret_cast<void**>(&api->osd_crush_rm)) ||
        !resolve_symbol(api->module, "kv_agent_is_crush_root_empty_async",
                        reinterpret_cast<void**>(&api->is_crush_root_empty))) {
        dlclose(api->module);
        api->module = nullptr;
        return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// 异步调用同步化
// ---------------------------------------------------------------------------

struct AsyncWaitCtx {
    std::mutex mtx;
    std::condition_variable cv;
    int32_t result = -EIO;
    bool done = false;
};

void AsyncWaitCb(int32_t result, void* user_data)
{
    auto* ctx = static_cast<AsyncWaitCtx*>(user_data);
    if (ctx == nullptr) { return; }
    std::lock_guard<std::mutex> guard(ctx->mtx);
    ctx->result = result;
    ctx->done = true;
    ctx->cv.notify_one();
}

int32_t Await(AsyncWaitCtx& ctx, unsigned timeout_seconds)
{
    std::unique_lock<std::mutex> lock(ctx.mtx);
    if (!ctx.cv.wait_for(lock, std::chrono::seconds(timeout_seconds), [&ctx] { return ctx.done; })) {
        return -ETIMEDOUT;
    }
    return ctx.result;
}

// ---------------------------------------------------------------------------
// 参数解析
// ---------------------------------------------------------------------------

struct Options {
    std::string library = "libkv_agent.so";
    std::string mon_host;
    std::string osd_key;
    std::string osd_uuid;
    std::string addrs;
    std::string log_dir;
    int32_t osd_id = -1;
    uint32_t dpu_id = 0;
    uint32_t heartbeat_interval = 10;
    uint32_t boot_beacon_delay = 0;
    unsigned command_timeout = 300;
};

void usage(const char* program)
{
    std::fprintf(stderr,
                 "usage: %s --library <so> --mon-host <hosts> --osd-id <id> "
                 "--osd-key <cephx-key> --osd-uuid <uuid> --addrs <ip:port[,ip:port...]> "
                 "[--dpu-id <id>] [--heartbeat-interval <seconds>] "
                 "[--boot-beacon-delay <seconds>] [--log-dir <dir>] [--cmd-timeout <seconds>]\n"
                 "\n"
                 "protocol (one command per line on stdin, replies on stdout):\n"
                 "  status | create-crush-root <pool> <ids> | delete-crush-root <pool> <ids>\n"
                 "  create-pool <pool> <ns> | delete-pool <pool> <ns>\n"
                 "  osd-out | crush-rm | root-empty <pool> | quit\n"
                 "  <ids> is a comma separated osd id list, or '-' for empty\n",
                 program);
}

bool parse_options(int argc, char** argv, Options* opts)
{
    for (int i = 1; i < argc; ++i) {
        const std::string key = argv[i];
        if (key == "--help" || key == "-h") { return false; }
        if (i + 1 >= argc) { return false; }
        const std::string value = argv[++i];
        if (key == "--library") {
            opts->library = value;
        } else if (key == "--mon-host") {
            opts->mon_host = value;
        } else if (key == "--osd-key") {
            opts->osd_key = value;
        } else if (key == "--osd-uuid") {
            opts->osd_uuid = value;
        } else if (key == "--addrs") {
            opts->addrs = value;
        } else if (key == "--log-dir") {
            opts->log_dir = value;
        } else if (key == "--osd-id") {
            opts->osd_id = static_cast<int32_t>(std::strtol(value.c_str(), nullptr, 10));
        } else if (key == "--dpu-id") {
            opts->dpu_id = static_cast<uint32_t>(std::strtoul(value.c_str(), nullptr, 10));
        } else if (key == "--heartbeat-interval") {
            opts->heartbeat_interval = static_cast<uint32_t>(std::strtoul(value.c_str(), nullptr, 10));
        } else if (key == "--boot-beacon-delay") {
            opts->boot_beacon_delay = static_cast<uint32_t>(std::strtoul(value.c_str(), nullptr, 10));
        } else if (key == "--cmd-timeout") {
            opts->command_timeout = static_cast<unsigned>(std::strtoul(value.c_str(), nullptr, 10));
        } else {
            return false;
        }
    }
    return !opts->mon_host.empty() && opts->osd_id >= 0 && !opts->osd_key.empty() &&
           !opts->osd_uuid.empty() && !opts->addrs.empty() && opts->heartbeat_interval > 0 &&
           opts->command_timeout > 0;
}

std::vector<int32_t> parse_id_list(const std::string& text)
{
    std::vector<int32_t> ids;
    if (text.empty() || text == "-") { return ids; }
    std::stringstream stream(text);
    std::string token;
    while (std::getline(stream, token, ',')) {
        if (token.empty()) { continue; }
        char* end = nullptr;
        const long value = std::strtol(token.c_str(), &end, 10);
        if (end == token.c_str() || *end != '\0') { continue; }
        ids.push_back(static_cast<int32_t>(value));
    }
    return ids;
}

}  // namespace

int main(int argc, char** argv)
{
    Options opts;
    if (!parse_options(argc, argv, &opts)) {
        usage(argv[0]);
        return EXIT_FAILURE;
    }

    // 先把协议通道从 stdout 上摘下来, 再把 fd1 指向 stderr.
    // 之后 agent 的任何 std::cout 日志都会进 stderr(由调用方重定向到文件),
    // 只有本文件的 protocol 行会走 proto 通道.
    std::fflush(stdout);
    const int proto_fd = ::dup(STDOUT_FILENO);
    if (proto_fd < 0) {
        std::fprintf(stderr, "dup(stdout) failed: %s\n", std::strerror(errno));
        return EXIT_FAILURE;
    }
    std::fflush(stderr);
    if (::dup2(STDERR_FILENO, STDOUT_FILENO) < 0) {
        std::fprintf(stderr, "dup2(stderr, stdout) failed: %s\n", std::strerror(errno));
        return EXIT_FAILURE;
    }
    FILE* proto = ::fdopen(proto_fd, "w");
    if (proto == nullptr) {
        std::fprintf(stderr, "fdopen(proto) failed: %s\n", std::strerror(errno));
        return EXIT_FAILURE;
    }
    // 协议行必须逐条可见, 关闭缓冲.
    std::setvbuf(proto, nullptr, _IONBF, 0);

    AgentApi api;
    if (!load_api(opts.library, &api)) { return EXIT_FAILURE; }

    const uint32_t abi = api.get_abi_version();
    if (abi != KV_OSD_AGENT_ABI_VERSION) {
        std::fprintf(stderr, "ABI mismatch: library=%u caller=%u\n", abi, KV_OSD_AGENT_ABI_VERSION);
        return EXIT_FAILURE;
    }

    kv_agent_handle* agent = api.create();
    if (agent == nullptr) {
        std::fprintf(stderr, "kv_agent_create failed\n");
        return EXIT_FAILURE;
    }

    kv_osd_agent_config config{};
    config.dpu_id = opts.dpu_id;
    config.mon_host = opts.mon_host.c_str();
    config.osd_id = opts.osd_id;
    config.osd_keyring = opts.osd_key.c_str();  // 原始 CephX secret, 不是 keyring 文件路径
    config.osd_uuid = opts.osd_uuid.c_str();
    config.osd_mon_heartbeat_interval = opts.heartbeat_interval;
    config.boot_beacon_delay = opts.boot_beacon_delay;
    config.addrs = opts.addrs.c_str();

    int32_t result =
        api.init(agent, &config, KV_OSD_AGENT_ABI_VERSION, sizeof(config), opts.log_dir.c_str());
    if (result < 0) {
        std::fprintf(stderr, "kv_agent_init failed: %d\n", result);
        api.destroy(agent);
        return EXIT_FAILURE;
    }
    result = api.start_heartbeat(agent);
    if (result < 0) {
        std::fprintf(stderr, "kv_agent_start_heartbeat failed: %d\n", result);
        api.destroy(agent);
        return EXIT_FAILURE;
    }

    std::fprintf(stderr, "agent ready: osd.%d addrs=%s\n", opts.osd_id, opts.addrs.c_str());
    std::fprintf(proto, "READY %d\n", opts.osd_id);

    std::string line;
    while (std::getline(std::cin, line)) {
        std::istringstream stream(line);
        std::string command;
        stream >> command;
        if (command.empty()) { continue; }

        AsyncWaitCtx ctx;
        int32_t rc = -EINVAL;

        if (command == "quit" || command == "exit") {
            std::fprintf(proto, "BYE\n");
            break;
        }

        if (command == "status") {
            const int32_t online = api.is_online(agent);
            const int32_t initialized = api.is_initialized(agent);
            std::fprintf(proto, "RESULT 0 online=%d initialized=%d\n", online, initialized);
            continue;
        }

        std::string arg1;
        std::string arg2;
        stream >> arg1 >> arg2;

        if (command == "create-crush-root" || command == "delete-crush-root") {
            if (arg1.empty() || arg2.empty()) {
                std::fprintf(proto, "RESULT %d\n", -EINVAL);
                continue;
            }
            std::vector<int32_t> ids = parse_id_list(arg2);
            int32_t* ids_ptr = ids.empty() ? nullptr : ids.data();
            const uint32_t ids_len = static_cast<uint32_t>(ids.size());
            if (command == "create-crush-root") {
                rc = api.create_crush_root(agent, arg1.data(), static_cast<uint32_t>(arg1.size()),
                                           ids_ptr, ids_len, AsyncWaitCb, &ctx);
            } else {
                rc = api.delete_crush_root(agent, arg1.data(), static_cast<uint32_t>(arg1.size()),
                                           ids_ptr, ids_len, AsyncWaitCb, &ctx);
            }
            if (rc != 0) {
                std::fprintf(proto, "RESULT %d dispatch_failed\n", rc);
                continue;
            }
            std::fprintf(proto, "RESULT %d\n", Await(ctx, opts.command_timeout));
            continue;
        }

        if (command == "create-pool" || command == "delete-pool") {
            if (arg1.empty() || arg2.empty()) {
                std::fprintf(proto, "RESULT %d\n", -EINVAL);
                continue;
            }
            if (command == "create-pool") {
                rc = api.create_ceph_pool(agent, arg1.data(), static_cast<uint32_t>(arg1.size()),
                                          arg2.data(), static_cast<uint32_t>(arg2.size()),
                                          AsyncWaitCb, &ctx);
            } else {
                rc = api.delete_ceph_pool(agent, arg1.data(), static_cast<uint32_t>(arg1.size()),
                                          arg2.data(), static_cast<uint32_t>(arg2.size()),
                                          AsyncWaitCb, &ctx);
            }
            if (rc != 0) {
                std::fprintf(proto, "RESULT %d dispatch_failed\n", rc);
                continue;
            }
            std::fprintf(proto, "RESULT %d\n", Await(ctx, opts.command_timeout));
            continue;
        }

        if (command == "root-empty") {
            if (arg1.empty()) {
                std::fprintf(proto, "RESULT %d\n", -EINVAL);
                continue;
            }
            bool is_empty = false;
            // is_crush_root_empty 的实现里 worker 直接持有这个指针, 因此必须
            // 保证它在回调期间存活 —— 这里的栈变量会一直等到 Await 返回.
            rc = api.is_crush_root_empty(agent, arg1.data(), static_cast<uint32_t>(arg1.size()),
                                         &is_empty, AsyncWaitCb, &ctx);
            if (rc != 0) {
                std::fprintf(proto, "RESULT %d dispatch_failed\n", rc);
                continue;
            }
            const int32_t waited = Await(ctx, opts.command_timeout);
            std::fprintf(proto, "RESULT %d empty=%d\n", waited, is_empty ? 1 : 0);
            continue;
        }

        if (command == "osd-out") {
            rc = api.osd_out(agent, AsyncWaitCb, &ctx);
            if (rc != 0) {
                std::fprintf(proto, "RESULT %d dispatch_failed\n", rc);
                continue;
            }
            std::fprintf(proto, "RESULT %d\n", Await(ctx, opts.command_timeout));
            continue;
        }

        if (command == "crush-rm") {
            rc = api.osd_crush_rm(agent, AsyncWaitCb, &ctx);
            if (rc != 0) {
                std::fprintf(proto, "RESULT %d dispatch_failed\n", rc);
                continue;
            }
            std::fprintf(proto, "RESULT %d\n", Await(ctx, opts.command_timeout));
            continue;
        }

        std::fprintf(proto, "RESULT %d unknown_command=%s\n", -EINVAL, command.c_str());
    }

    api.destroy(agent);
    if (api.module != nullptr) { dlclose(api.module); }
    return EXIT_SUCCESS;
}

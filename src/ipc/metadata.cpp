#include "ipc/share.h"
#include "ipc/local_transport.h"
#include "ipc/session_protocol.h"
#include <array>
#include <chrono>
#include <cstdio>
#include <thread>
#include <future>
#ifdef _WIN32
#include <windows.h>
#else
#include <sys/socket.h>
#include <unistd.h>
#ifdef __APPLE__
#include <sys/un.h>
#endif
#endif

namespace {
using namespace termole::ipc;
std::atomic_bool stop{false};
std::thread listener;

std::string endpoint(uint32_t pid)
{
    return "meta-" + std::to_string(pid);
}

bool expected_peer(termole::ipc::LocalHandle handle, uint32_t pid)
{
#ifdef _WIN32
    ULONG owner = 0;
    return GetNamedPipeServerProcessId(handle, &owner) && owner == pid;
#elif defined(__APPLE__)
    pid_t owner = 0;
    socklen_t length = sizeof(owner);
    return !getsockopt(handle, SOL_LOCAL, LOCAL_PEERPID, &owner, &length) &&
           static_cast<uint32_t>(owner) == pid;
#else
    ucred peer{};
    socklen_t length = sizeof(peer);
    return !getsockopt(handle, SOL_SOCKET, SO_PEERCRED, &peer, &length) &&
           peer.uid == geteuid() && static_cast<uint32_t>(peer.pid) == pid;
#endif
}

// This endpoint only emits fixed-size discovery metadata. No screen or input
// operations are exposed through the old IPC protocol.
using Packet = std::array<uint8_t, TERMOLE_IPC_HEADER_SIZE + 13>;
constexpr uint8_t metadata = 0x31;
Packet encode(share_identity id)
{
    Packet bytes{};
    termole_ipc_write_header(bytes.data(), {13, metadata, TERMOLE_IPC_VERSION});
    termole_ipc_store_u32(bytes.data() + 8, id.pid);
    termole_ipc_store_u32(bytes.data() + 12, static_cast<uint32_t>(id.instance));
    termole_ipc_store_u32(bytes.data() + 16, static_cast<uint32_t>(id.instance >> 32));
    bytes[20] = id.pipe_io;
    return bytes;
}
}

bool metadata_start(share_identity id)
try {
    if (listener.joinable()) return false;
    stop = false;
    std::promise<bool> startup;
    auto result = startup.get_future();
    listener = std::thread([id, startup = std::move(startup)]() mutable {
        bool started = false;
        auto ready = [&] { started = true; startup.set_value(true); };
        try {
            std::string error;
            const auto packet = encode(id);
            auto serve = [&](termole::ipc::LocalHandle handle) {
                uint8_t ack;
                if (send_bytes(handle, packet)) read_bytes(handle, {&ack, 1});
                return !stop.load();
            };
            if (!run_local_listener(endpoint(id.pid), serve, stop, ready, error))
                std::fprintf(stderr, "termole: metadata listener: %s\n", error.c_str());
        } catch (...) {
            std::fputs("termole: metadata listener failed\n", stderr);
        }
        if (!started) startup.set_value(false);
    });
    if (result.get()) return true;
    listener.join();
    return false;
} catch (...) { metadata_stop(); return false; }

void metadata_stop()
{
    stop = true;
    if (listener.joinable()) listener.join();
}

bool metadata_query(uint32_t pid, share_identity *out)
try {
    std::string error;
    termole::ipc::LocalHandle handle = invalid_handle;
    for (int i = 0; i < 25; ++i) {
        handle = connect_local(endpoint(pid), error);
        if (handle != invalid_handle) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    if (handle == invalid_handle) return false;
    Packet packet{};
    const bool ok = expected_peer(handle, pid) && read_bytes(handle, packet);
    const uint8_t ack = TERMOLE_IPC_OK;
    if (ok) send_bytes(handle, {&ack, 1});
    close_local(handle);
    termole_ipc_header header{};
    if (!ok || !termole_ipc_read_header(packet.data(), &header) ||
        header.version != TERMOLE_IPC_VERSION || header.type != metadata || header.size != 13 ||
        termole_ipc_load_u32(packet.data()+8) != pid || packet[20] > 1) return false;
    out->pid = pid;
    out->instance = termole_ipc_load_u32(packet.data()+12) |
        (static_cast<uint64_t>(termole_ipc_load_u32(packet.data()+16)) << 32);
    out->pipe_io = packet[20] != 0;
    return true;
} catch (...) { return false; }

#include "StockfishBridge.h"
#include "StockfishIO.h"
#include "SearcherCore.h"

// This translation unit deliberately includes NO Stockfish engine header. The
// engine-side searcher (searcher/SearcherCore.cpp) is compiled with the
// engine's SIMD flags; on Apple this file is compiled by SwiftPM without them.
// Keeping engine types out of here means the two can never disagree about a
// layout. See SearcherCore.h.

#include <chrono>
#include <atomic>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <string>

#if defined(__APPLE__)
    // Apple keeps the existing pthread engine thread + QoS pinning (load-bearing
    // for the recorded Microhang fix). Everywhere else uses std::thread.
    #include <pthread.h>
#else
    #include <thread>
    #include <system_error>  // std::system_error from a failed std::thread construction
#endif

// HISTORY: until 2026-12 this bridge ran Stockfish's own UCI loop and swapped
// the process-global `std::cin` / `std::cout` stream buffers to reach it, so
// only one engine could be live per process (a second engine's swap clobbered
// the first: the 2026-07-01 crash, after which `sf_create` waited for the
// previous engine to be destroyed). Each engine is now a SwiftStockfishCore
// session that runs UCI commands itself and writes through a callback; no
// stdio is touched, and sessions are independent.
//
// Two ways to create one:
//   * `sf_create` keeps the old contract: at most one such engine per process;
//     a second call blocks until the first is destroyed. Existing callers rely
//     on that serialization (restart overlap, back-to-back tests), so it stays.
//   * `sf_create_searcher` creates an independent searcher that never waits:
//     any number may be live at once, alongside an `sf_create` engine. All of
//     them share one read-only NNUE network.
//
// Both kinds run the same code: one session thread per engine pops commands
// from an in-memory queue and executes them; output is delivered synchronously
// from the session thread or the search thread.

namespace {

// Process-wide gate for `sf_create` engines only: held from sf_create until
// the END of sf_destroy. A condvar (not a bare mutex) because acquire and
// release happen on different threads.
std::mutex              gLifecycleMutex;
std::condition_variable gLifecycleCV;

// Sessions (searchers) alive in this process, exclusive and independent alike.
std::atomic<std::size_t> gSessionsLive{0};

bool                    gEngineLive = false;

void acquire_exclusive_slot() {
    std::unique_lock<std::mutex> lock(gLifecycleMutex);
    gLifecycleCV.wait(lock, [] { return !gEngineLive; });
    gEngineLive = true;
}

void release_exclusive_slot() {
    {
        std::lock_guard<std::mutex> lock(gLifecycleMutex);
        gEngineLive = false;
    }
    gLifecycleCV.notify_all();
}

struct SFEngineImpl {
    SwiftStockfishIO::CommandQueue inputQueue;
#if defined(__APPLE__)
    pthread_t engineThread = 0;
#else
    std::thread engineThread;
#endif
    SFOutputCallback callback  = nullptr;
    const void*      context   = nullptr;
    std::mutex       callbackMutex;
    bool             exclusive = false;
    std::mutex       writeMutex;
    std::string      argv0;
};

// Splits one engine message into lines and hands each to the host callback,
// exactly as the old std::cout streambuf did: the '\n' (and a '\r' before it)
// is dropped, and empty lines are not delivered.
void deliver_output(const char* text, std::size_t length, void* ctx) {
    auto impl = static_cast<SFEngineImpl*>(ctx);
    SFOutputCallback cb = nullptr;
    const void* cbCtx = nullptr;
    {
        std::lock_guard<std::mutex> lock(impl->callbackMutex);
        cb    = impl->callback;
        cbCtx = impl->context;
    }
    if (!cb)
        return;

    std::string line;
    auto        flush = [&] {
        if (!line.empty() && line.back() == '\r')
            line.pop_back();
        if (!line.empty())
            cb(line.c_str(), cbCtx);
        line.clear();
    };

    for (std::size_t i = 0; i < length; ++i)
    {
        if (text[i] == '\n')
            flush();
        else
            line.push_back(text[i]);
    }
    flush();
}

// The session thread body, shared by the Apple (pthread) and non-Apple
// (std::thread) arms. Builds the searcher HERE, so its search threads are
// created by this thread (their QoS is set where Stockfish creates them, not
// inherited: see below), then executes commands
// until `quit`, or until the queue is shut down (EOF reads as `quit`).
// One sf_send_command string may hold several '\n'-separated lines; each runs
// in order, as the old getline-based input did. Lines after a `quit` are
// dropped.
void runEngine(SFEngineImpl* impl) {
    // Only exclusive engines may load Syzygy tablebases: the load waits for
    // every searcher in the process, which would stall independent ones.
    auto session = SwiftStockfishCore::session_create(impl->argv0.c_str(), deliver_output, impl,
                                                      /*syzygyAllowed=*/impl->exclusive);
    gSessionsLive.fetch_add(1, std::memory_order_relaxed);

    std::string cmd;
    bool        running = true;
    while (running)
    {
        if (!impl->inputQueue.pop(cmd))
            cmd = "quit";

        std::size_t start = 0;
        while (running)
        {
            const std::size_t end    = cmd.find('\n', start);
            const std::size_t length = (end == std::string::npos ? cmd.size() : end) - start;
            running = SwiftStockfishCore::session_execute(session, cmd.data() + start, length);
            if (end == std::string::npos)
                break;
            start = end + 1;
        }
    }

    SwiftStockfishCore::session_destroy(session);
    gSessionsLive.fetch_sub(1, std::memory_order_relaxed);
}

SFEngineRef create_engine(const char* nnueDir, bool exclusive) {
    if (exclusive)
        acquire_exclusive_slot();

    auto impl       = new SFEngineImpl();
    impl->exclusive = exclusive;

    // An argv[0] whose directory is the NNUE directory: Stockfish looks for
    // the net in its binary directory.
    if (nnueDir && nnueDir[0])
        impl->argv0 = std::string(nnueDir) + "/stockfish";
    else
        impl->argv0 = "stockfish";

#if defined(__APPLE__)
    // Pin the session thread to QOS_CLASS_UTILITY. Darwin does NOT pass a
    // creator's QoS on to a pthread_create'd thread (it starts at
    // QOS_CLASS_DEFAULT), so this pins only the session thread; Stockfish's
    // own search threads get utility where Stockfish creates them
    // (stockfish/thread_native.h, Tools/patches/0012). Gated by the
    // integration test "session and multi-threaded search threads run at
    // utility QoS". Above utility (historically `.userInitiated`, or the
    // default a new thread gets) the search workers compete with the SwiftUI
    // main thread. On the 2026-05-29 Instruments trace that produced 9 Microhangs
    // of 300-380 ms each: while Stockfish workers saturated the P cores at
    // userInitiated, every main-thread SwiftUI transaction commit stretched
    // from ~5 ms to ~40 ms because the scheduler had no headroom. Lowering to
    // utility keeps the analyses fast when the UI is idle (the scheduler still
    // gives them all available CPU) but reserves headroom for the main thread
    // the moment it has work to do.
    //
    // Engine thread with 4MB stack for iOS compatibility.
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 4 * 1024 * 1024);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_UTILITY, 0);

    int threadCreateResult = pthread_create(
      &impl->engineThread, &attr,
      [](void* arg) -> void* {
          runEngine(static_cast<SFEngineImpl*>(arg));
          return nullptr;
      },
      impl);

    pthread_attr_destroy(&attr);

    if (threadCreateResult != 0)
    {
        // EAGAIN (thread exhaustion / memory pressure) etc.: no engine thread
        // exists, so returning this ref would hand back a live-looking engine
        // that can never produce output. Fail the create instead (NULL is the
        // bridge's create-failure convention), releasing the exclusive slot
        // exactly as sf_destroy does so it cannot leak.
        delete impl;
        if (exclusive)
            release_exclusive_slot();
        return nullptr;
    }
#else
    // Non-Apple: a plain std::thread. Its constructor throws std::system_error
    // on resource exhaustion; uncaught it would std::terminate the host, so it
    // becomes the NULL-return failure instead.
    try
    {
        impl->engineThread = std::thread([impl]() { runEngine(impl); });
    } catch (const std::system_error&)
    {
        delete impl;
        if (exclusive)
            release_exclusive_slot();
        return nullptr;
    }
#endif

    return (SFEngineRef) impl;
}

}  // namespace

extern "C" {

SFEngineRef sf_create(const char* nnueDir) { return create_engine(nnueDir, true); }

SFEngineRef sf_create_searcher(const char* nnueDir) { return create_engine(nnueDir, false); }

void sf_destroy(SFEngineRef ref) {
    if (!ref)
        return;
    auto impl = (SFEngineImpl*) ref;

    {
        // Push the terminating "quit" and signal shutdown. The session thread
        // pops "quit" (stopping any search) and exits; once the queue drains
        // it reads EOF, which is also "quit".
        std::lock_guard<std::mutex> lock(impl->writeMutex);
        impl->inputQueue.push("quit");
        impl->inputQueue.shutdown();
    }

#if defined(__APPLE__)
    if (impl->engineThread)
        pthread_join(impl->engineThread, nullptr);
#else
    if (impl->engineThread.joinable())
        impl->engineThread.join();
#endif

    const bool exclusive = impl->exclusive;
    delete impl;

    // Search stopped, threads joined, impl freed: let a waiting sf_create in.
    if (exclusive)
        release_exclusive_slot();
}

void sf_set_output_callback(SFEngineRef ref, SFOutputCallback callback, const void* context) {
    if (!ref)
        return;
    auto                        impl = (SFEngineImpl*) ref;
    std::lock_guard<std::mutex> lock(impl->callbackMutex);
    impl->callback = callback;
    impl->context  = context;
}

void sf_send_command(SFEngineRef ref, const char* command) {
    // Guard the raw C ABI: a NULL `command` would make `std::string(command)`
    // undefined behaviour (a crash); a NULL `ref` is a no-op. The Swift
    // StockfishEngine wrapper never trips these, but a direct CStockfish consumer
    // can — see the exactly-once / no-concurrent-use contract in StockfishBridge.h.
    if (!ref || !command)
        return;
    auto                        impl = (SFEngineImpl*) ref;
    std::lock_guard<std::mutex> lock(impl->writeMutex);
    impl->inputQueue.push(std::string(command));
}

bool sf_wait_idle(int timeoutMs) {
    std::unique_lock<std::mutex> lock(gLifecycleMutex);
    return gLifecycleCV.wait_for(lock, std::chrono::milliseconds(timeoutMs),
                                 [] { return !gEngineLive; });
}

size_t sf_network_loads_total(void) { return SwiftStockfishCore::network_loads_total(); }

size_t sf_networks_live(void) { return SwiftStockfishCore::networks_live(); }

uint64_t sf_networks_content_hash(void) { return SwiftStockfishCore::networks_content_hash(); }

size_t sf_sessions_live(void) { return gSessionsLive.load(std::memory_order_relaxed); }
}

/*
  SwiftStockfish searcher core — several independent Stockfish searchers in one
  process, sharing one read-only NNUE network.

  Derived from Stockfish's src/engine.cpp and src/uci.cpp (sf_19), Copyright (C)
  2004-2026 The Stockfish developers (see AUTHORS file), and distributed under
  the same GNU General Public License, version 3 or later. Modified for
  SwiftStockfish: see the notes below for every departure from upstream.

  WHAT THIS IS
  ------------
  `Searcher` is upstream's `Engine` with one change: the NNUE network is not a
  member. It is a `SharedNetwork` held by `std::shared_ptr` and handed to the
  search threads through the same `Search::SharedState` reference upstream uses.
  `Session` is upstream's `UCIEngine`, executing one command line at a time and
  writing through a callback instead of std::cout. The bridge owns threading:
  one session thread per searcher pops commands and calls `session_execute`.

  WHY SHARING IS SAFE
  -------------------
  A search reaches the network only through
  `const LazyNumaReplicatedSystemWide<Network>&` (Search::SharedState::network)
  and its `operator[](token) const`, which returns `const Network&`. The one
  mutable path in that class is `ensure_present`, which lazily builds the
  replica for a NUMA node other than 0. `SharedNetwork` builds every replica
  up front, so after construction nothing ever writes to it: no search, no
  option change, no clear. An option that would change a network (EvalFile,
  NumaPolicy) instead acquires a different `SharedNetwork` and rebinds this
  searcher's threads to it; other searchers keep theirs. Accumulator caches,
  histories, the TT and the root position are per-searcher (per-worker).

  PROCESS-GLOBALS IN STOCKFISH, AND HOW EACH IS HANDLED
  -----------------------------------------------------
  * Attacks/Position tables (magics, Zobrist keys, cuckoo): built once under
    std::call_once, read-only afterwards.
  * std::cin/std::cout and sync_cout: never redirected. All UCI output is
    formatted here and delivered through the session callback. Three upstream
    messages still go to process stdout because their text is built inside the
    engine: the Syzygy "Found N tablebases" line (Tablebases::init), the
    Syzygy PV-extension time warning (search.cpp), and export_net's result line.
  * Debug Log File: upstream swaps the process-global cin/cout buffers
    (start_logger). Here each session logs its own traffic to its own file in
    the same ">> " / "<< " format.
  * Tune: upstream calls Tune::init(options) per UCIEngine. The vendored source
    declares no TUNE() parameters, so the call only stores a global pointer to
    one engine's options; it is not made here.
  * Syzygy tablebases (Tablebases::init and its tables) are process-wide.
    `TablebaseGate` lets a SyzygyPath change run only while no searcher in the
    process is searching, and holds new searches until it finishes. Because
    that wait can stall every other searcher, only exclusive engines
    (`sf_create`) may set SyzygyPath; an independent searcher answers
    `info string` and keeps the option unchanged. Tables an exclusive engine
    loaded are visible to independent searchers too. Upstream's search_clear()
    also re-runs Tablebases::init to "free mapped files" (upstream marks it
    "does not work with multiple instances"); here ucinewgame/Clear Hash keep
    the loaded tables.
  * NUMA config: each SharedNetwork owns its NumaReplicationContext; searchers
    read it and never change it. STARTUP_PROCESSOR_AFFINITY is computed at
    static-initialisation time and only read.
  * OptionsMap insertion order: upstream numbers options from a function-local
    static counter, so every OptionsMap after the first in a process listed no
    options on `uci` (and concurrent construction raced). Tools/patches/0009
    numbers them per map.
  * SearchManager::check_time's `static lastInfoTime` (debug-print throttle)
    became a relaxed atomic in Tools/patches/0010, so concurrent searchers do
    not race on it. It never affects search results.
  * POSIX shared memory for the network (shm_unix.h) keeps a mutex-guarded
    registry; sandboxed hosts (iOS, sandboxed macOS) fall back to local memory.
    Either way this process holds one copy per SharedNetwork. The copy is
    briefly doubled while a network loads (it is built in local memory, then
    placed), and while two entries overlap: a searcher switching EvalFile or
    NumaPolicy, or a new searcher loading the net while the last holder of the
    previous copy is still freeing it.
  * Unix socket path: where shared memory is available, each network serves
    other processes on `<tmp>/stockfish-<uid>/sfshm_<hash>/<pid>.sock`. Two
    same-content entries alive at once in this process use the same path, so
    tearing one down can unlink the other's socket. Other processes then load
    their own copy; this process is unaffected. Paths are unlinked at exit, not
    after a crash or kill (upstream behaviour).
  * Remaining process exits are upstream's, unchanged, and end the WHOLE
    process, every searcher included: a network that failed to load exits at
    the first `go`/`eval` (verify), and bad input (an illegal `position`, a
    malformed `go` argument, a failed `flip`) exits through
    terminate_on_critical_error after emitting the message. Hosts must send
    well-formed UCI.
  * Skill Level's move picker used a function-local `static PRNG`, one
    unsynchronised generator for the whole process. Tools/patches/0011 makes it
    `thread_local`; only a searcher's main search thread calls it, so each
    searcher draws from its own generator.
  * Command lines: the bridge splits each sf_send_command string on '\n' and
    executes the lines in order, as the old getline-based input did.
*/

#include "SearcherCore.h"

#include <algorithm>
#include <atomic>
#include <cassert>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <deque>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <sstream>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

#include "attacks.h"
#include "benchmark.h"
#include "engine.h"
#include "evaluate.h"
#include "memory.h"
#include "misc.h"
#include "movegen.h"
#include "nnue/network.h"
#include "nnue/nnue_misc.h"
#include "numa.h"
#include "position.h"
#include "score.h"
#include "search.h"
#include "syzygy/tbprobe.h"
#include "thread.h"
#include "tt.h"
#include "types.h"
#include "uci.h"
#include "ucioption.h"

namespace SwiftStockfishCore {

using namespace Stockfish;
namespace fs = std::filesystem;
namespace NN = Stockfish::Eval::NNUE;

namespace {

// Same as engine.cpp's file-local DefaultNumaPolicy.
constexpr NumaAutoPolicy DefaultNumaPolicy = BundledL3Policy{32};

void init_process_tables() {
    static std::once_flag once;
    std::call_once(once, [] {
        Attacks::init();
        Position::init();
        // UCIEngine::loop() did this on every start; it only sets the Windows
        // console code page, so once per process is the same.
        set_console_utf8();
    });
}

// ---------------------------------------------------------------------------
// Shared, read-only networks
// ---------------------------------------------------------------------------

struct SharedNetwork {
    SharedNetwork(const fs::path& directory, const std::string& evalFile, NumaConfig&& config) :
        context(std::move(config)),
        network(context, load(directory, evalFile)) {
        // Build every NUMA replica now, so `ensure_present` never writes later
        // (see "WHY SHARING IS SAFE").
        const NumaConfig& cfg = context.get_numa_config();
        if (cfg.requires_memory_replication())
            for (NumaIndex n = 1; n < cfg.num_numa_nodes(); ++n)
                (void) network[NumaReplicatedAccessToken(n)];
    }

    // Declaration order is load-bearing: `context` must outlive `network`
    // (its destructor exits the process if a replicated object is still
    // attached), and `networkFile` is filled while `network` is built.
    NumaReplicationContext                            context;
    NN::EvalFile                                      networkFile{std::nullopt, ""};
    LazyNumaReplicatedSystemWide<NN::Network>         network;

   private:
    std::unique_ptr<NN::Network> load(const fs::path& directory, const std::string& evalFile) {
        auto net = std::make_unique<NN::Network>();
        net->load(directory, path_from_utf8(evalFile), networkFile);
        return net;
    }
};

struct NetworkRegistry {
    std::mutex                                          mutex;
    std::map<std::string, std::weak_ptr<SharedNetwork>> entries;
    std::size_t                                         loads = 0;
};

// Never destroyed: a searcher still alive during static destruction must be
// able to release its network.
NetworkRegistry& registry() {
    static NetworkRegistry* r = new NetworkRegistry;
    return *r;
}

std::shared_ptr<SharedNetwork>
acquire_network(const fs::path& directory, const std::string& evalFile, NumaConfig&& config) {
    const auto  dir = directory.u8string();
    std::string key(dir.begin(), dir.end());
    key += '\n' + evalFile + '\n' + config.to_string();

    auto&                       reg = registry();
    std::lock_guard<std::mutex> lock(reg.mutex);

    if (auto existing = reg.entries[key].lock())
        return existing;

    // Loading under the registry lock: a second searcher asking for the same
    // net waits for this load and then shares it instead of loading again.
    ++reg.loads;
    std::shared_ptr<SharedNetwork> created(
      new SharedNetwork(directory, evalFile, std::move(config)), [key](SharedNetwork* p) {
          {
              auto&                       r = registry();
              std::lock_guard<std::mutex> l(r.mutex);
              auto                        it = r.entries.find(key);
              if (it != r.entries.end() && it->second.expired())
                  r.entries.erase(it);
          }
          delete p;
      });
    reg.entries[key] = created;
    return created;
}

NumaConfig numa_config_for_policy(const std::string& o, bool* valid) {
    *valid = true;
    if (o == "auto" || o == "system")
        return NumaConfig::from_system(DefaultNumaPolicy);
    if (o == "hardware")
        // Don't respect affinity set in the system.
        return NumaConfig::from_system(DefaultNumaPolicy, false);
    if (o == "none")
        return NumaConfig{};
    auto parsed = NumaConfig::from_string(o);
    if (!parsed.has_value())
    {
        *valid = false;
        return NumaConfig{};
    }
    return std::move(*parsed);
}

// ---------------------------------------------------------------------------
// Syzygy tables are process-wide: change them only while nobody searches.
// ---------------------------------------------------------------------------

class TablebaseGate {
   public:
    void enter_search() {
        std::unique_lock<std::mutex> lock(mutex);
        cv.wait(lock, [&] { return !changing; });
        ++searching;
    }

    void leave_search() {
        {
            std::lock_guard<std::mutex> lock(mutex);
            --searching;
        }
        cv.notify_all();
    }

    void reinit(const std::string& paths) {
        std::unique_lock<std::mutex> lock(mutex);
        cv.wait(lock, [&] { return !changing; });
        changing = true;
        cv.wait(lock, [&] { return searching == 0; });
        Tablebases::init(paths);
        changing = false;
        lock.unlock();
        cv.notify_all();
    }

   private:
    std::mutex              mutex;
    std::condition_variable cv;
    int                     searching = 0;
    bool                    changing  = false;
};

TablebaseGate& tablebase_gate() {
    static TablebaseGate* g = new TablebaseGate;
    return *g;
}

// Benchmark::perft (perft.h), with the per-move lines sent to `out` instead of
// sync_cout.
template<bool Root>
u64 perft_walk(Position& pos, Depth depth, const std::function<void(const std::string&)>& out) {

    StateInfo st;

    u64        cnt, nodes = 0;
    const bool leaf = (depth == 2);

    for (const auto& m : MoveList<LEGAL>(pos))
    {
        if (Root && depth <= 1)
            cnt = 1, nodes++;
        else
        {
            pos.do_move(m, st);
            cnt = leaf ? MoveList<LEGAL>(pos).size() : perft_walk<false>(pos, depth - 1, out);
            nodes += cnt;
            pos.undo_move(m);
        }
        if (Root)
            out(UCIEngine::move(m, pos.is_chess960()) + ": " + std::to_string(cnt));
    }
    return nodes;
}

// ---------------------------------------------------------------------------
// Searcher: upstream Engine with a shared network
// ---------------------------------------------------------------------------

class Searcher {
   public:
    using InfoShort = Search::InfoShort;
    using InfoFull  = Search::InfoFull;
    using InfoIter  = Search::InfoIteration;

    explicit Searcher(std::optional<fs::path> path);
    ~Searcher() { wait_for_search_finished(); }

    Searcher(const Searcher&)            = delete;
    Searcher& operator=(const Searcher&) = delete;

    std::variant<u64, PositionSetError> perft(const std::string& fen,
                                              Depth              depth,
                                              bool               isChess960,
                                              const std::function<void(const std::string&)>& out);

    void go(Search::LimitsType& limits) {
        assert(limits.perft == 0);
        verify_network();
        // One enter per start_thinking; the matching leave is in the bestmove
        // callback, which upstream calls exactly once per search.
        tablebase_gate().enter_search();
        threads.start_thinking(options, pos, states, limits);
    }

    void stop() { threads.stop = true; }
    void wait_for_search_finished() { threads.main_thread()->wait_for_search_finished(); }

    std::optional<PositionSetError> set_position(const std::string&              fen,
                                                 const std::vector<std::string>& moves);

    void set_ponderhit(bool b) { threads.main_manager()->ponder = b; }
    void search_clear();

    void set_on_update_no_moves(std::function<void(const InfoShort&)>&& f) {
        updateContext.onUpdateNoMoves = std::move(f);
    }
    void set_on_update_full(std::function<void(const InfoFull&)>&& f) {
        updateContext.onUpdateFull = std::move(f);
    }
    void set_on_iter(std::function<void(const InfoIter&)>&& f) {
        updateContext.onIter = std::move(f);
    }
    void set_on_bestmove(std::function<void(std::string_view, std::string_view)>&& f) {
        bestmoveHandler = std::move(f);
    }
    void set_on_start(std::function<void()>&& f) { updateContext.onStart = std::move(f); }
    void set_on_verify_network(std::function<void(std::string_view)>&& f) {
        onVerifyNetwork = std::move(f);
    }
    void set_on_debug_log_file(std::function<void(const fs::path&)>&& f) {
        onDebugLogFile = std::move(f);
    }

    void verify_network() const;
    void save_network(const std::optional<fs::path>& file) const {
        (*net->network).save(net->networkFile, file);
    }
    void trace_eval(const std::function<void(const std::string&)>& out) const;

    const OptionsMap& get_options() const { return options; }
    OptionsMap&       get_options() { return options; }

    int get_hashfull(int maxAge = 0) const { return tt.hashfull(maxAge); }

    std::string                     fen() const { return pos.fen(); }
    std::optional<PositionSetError> flip() { return pos.flip(); }
    std::string                     visualize() const {
        std::stringstream ss;
        ss << pos;
        return ss.str();
    }

    std::string get_numa_config_as_string() const { return numa_config().to_string(); }
    std::string numa_config_information_as_string() const {
        return "Available processors: " + get_numa_config_as_string();
    }
    std::string thread_allocation_information_as_string() const;
    std::string thread_binding_information_as_string() const;

   private:
    const NumaConfig& numa_config() const { return net->context.get_numa_config(); }

    std::vector<std::pair<usize, usize>> get_bound_thread_count_by_numa_node() const;
    bool                                 set_numa_config_from_option(const std::string& o);
    void                                 load_network(const std::string& evalFile);
    void                                 resize_threads();
    void                                 set_tt_size(usize mb) {
        wait_for_search_finished();
        tt.resize(mb, threads);
    }

    const fs::path binaryDirectory;

    // Declaration order is load-bearing: `threads` is declared LAST so it is
    // destroyed FIRST, while everything its workers reference (options, tt,
    // sharedHists, updateContext and the network) is still alive.
    std::shared_ptr<SharedNetwork> net;

    Position     pos;
    StateListPtr states;

    OptionsMap                           options;
    TranspositionTable                   tt;
    std::map<NumaIndex, SharedHistories> sharedHists;

    Search::SearchManager::UpdateContext                        updateContext;
    std::function<void(std::string_view, std::string_view)>     bestmoveHandler;
    std::function<void(std::string_view)>                       onVerifyNetwork;
    std::function<void(const fs::path&)>                        onDebugLogFile;

    ThreadPool threads;
};

Searcher::Searcher(std::optional<fs::path> path) :
    binaryDirectory(path ? CommandLine::get_binary_directory(*path) : fs::path{}),
    states(new std::deque<StateInfo>(1)) {

    {
        bool valid = true;
        net = acquire_network(binaryDirectory, EvalFileDefaultName,
                              numa_config_for_policy("auto", &valid));
    }

    pos.set(StartFEN, false, &states->back());

    // The same options, in the same order, with the same defaults as
    // upstream's Engine::Engine, so `uci` lists them identically.
    options.add(  //
      "Debug Log File", Option("", [this](const Option& o) {
          if (onDebugLogFile)
              onDebugLogFile(path_from_utf8(std::string(o)));
          return std::nullopt;
      }));

    options.add(  //
      "NumaPolicy", Option("auto", [this](const Option& o) {
          if (!set_numa_config_from_option(o))
              return "NumaPolicy: invalid value '" + std::string(o) + "', keeping previous config.";
          return numa_config_information_as_string() + "\n"
               + thread_allocation_information_as_string();
      }));

    options.add(  //
      "Threads", Option(1, 1, MaxThreads, [this](const Option&) {
          resize_threads();
          return thread_allocation_information_as_string();
      }));

    options.add(  //
      "Hash", Option(16, 1, MaxHashMB, [this](const Option& o) {
          set_tt_size(o);
          return std::nullopt;
      }));

    options.add(  //
      "Clear Hash", Option([this](const Option&) {
          search_clear();
          return std::nullopt;
      }));

    options.add(  //
      "Ponder", Option(false));

    options.add(  //
      "MultiPV", Option(1, 1, MAX_MOVES));

    options.add("Skill Level", Option(20, 0, 20));

    options.add("Move Overhead", Option(10, 0, 5000));

    options.add("nodestime", Option(0, 0, 10000));

    options.add("UCI_Chess960", Option(false));

    options.add("UCI_LimitStrength", Option(false));

    options.add("UCI_Elo",
                Option(Stockfish::Search::Skill::LowestElo, Stockfish::Search::Skill::LowestElo,
                       Stockfish::Search::Skill::HighestElo));

    options.add("UCI_ShowWDL", Option(false));

    options.add(  //
      "SyzygyPath", Option("", [](const Option& o) {
          tablebase_gate().reinit(o);
          return std::nullopt;
      }));

    options.add("SyzygyProbeDepth", Option(1, 1, 100));

    options.add("Syzygy50MoveRule", Option(true));

    options.add("SyzygyProbeLimit", Option(7, 0, 7));

    options.add(  //
      "EvalFile", Option(EvalFileDefaultName, [this](const Option& o) {
          load_network(std::string(o));
          return std::nullopt;
      }));

    updateContext.onBestmove = [this](std::string_view bestmove, std::string_view ponder) {
        if (bestmoveHandler)
            bestmoveHandler(bestmove, ponder);
        tablebase_gate().leave_search();
    };

    threads.clear();
    threads.ensure_network_replicated();
    resize_threads();
}

std::variant<u64, PositionSetError>
Searcher::perft(const std::string&                             fen,
                Depth                                          depth,
                bool                                           isChess960,
                const std::function<void(const std::string&)>& out) {
    verify_network();

    StateInfo st;
    Position  p;
    if (auto err = p.set(fen, isChess960, &st))
        return {*err};

    return perft_walk<true>(p, depth, out);
}

void Searcher::search_clear() {
    wait_for_search_finished();

    tt.clear(threads);
    threads.clear();

    // Upstream also re-runs Tablebases::init(SyzygyPath) here to free mapped
    // files. The tables are process-wide and other searchers may be probing
    // them, so they are left alone (see the header notes).
}

std::optional<PositionSetError> Searcher::set_position(const std::string&              fen,
                                                       const std::vector<std::string>& moves) {
    // Drop the old state and create a new one
    states   = StateListPtr(new std::deque<StateInfo>(1));
    auto err = pos.set(fen, options["UCI_Chess960"], &states->back());
    if (err.has_value())
        return err;

    for (const auto& move : moves)
    {
        auto m = UCIEngine::to_move(pos, move);

        if (m == Move::none())
            return PositionSetError("Illegal move: " + move);

        states->emplace_back();
        pos.do_move(m, states->back());
    }

    return std::nullopt;
}

bool Searcher::set_numa_config_from_option(const std::string& o) {
    bool valid  = true;
    auto config = numa_config_for_policy(o, &valid);
    if (!valid)
        return false;

    wait_for_search_finished();
    auto previous = std::move(net);
    net = acquire_network(binaryDirectory, std::string(options["EvalFile"]), std::move(config));

    // Force reallocation of threads in case affinities need to change; this
    // also rebinds the workers to the (possibly different) shared network.
    resize_threads();
    threads.ensure_network_replicated();
    previous.reset();  // Only now: the old workers referenced it until here.
    return true;
}

void Searcher::load_network(const std::string& evalFile) {
    bool valid  = true;
    auto config = numa_config_for_policy(std::string(options["NumaPolicy"]), &valid);
    if (!valid)  // Unreachable: an invalid policy is never stored. Keep the current config.
        config = NumaConfig::from_system(DefaultNumaPolicy);

    wait_for_search_finished();
    auto next = acquire_network(binaryDirectory, evalFile, std::move(config));

    if (next != net)
    {
        auto previous = std::move(net);
        net           = std::move(next);
        // Recreate the workers so they reference the new network. Unlike
        // resize_threads() this keeps the transposition table, as upstream's
        // load_network() does.
        threads.set(numa_config(), {options, threads, tt, sharedHists, net->network},
                    updateContext);
        previous.reset();
    }

    threads.clear();
    threads.ensure_network_replicated();
}

void Searcher::resize_threads() {
    threads.wait_for_search_finished();
    threads.set(numa_config(), {options, threads, tt, sharedHists, net->network}, updateContext);

    // Reallocate the hash with the new threadpool size
    set_tt_size(options["Hash"]);
    threads.ensure_network_replicated();
}

void Searcher::verify_network() const {
    const auto file = path_from_utf8(std::string(options["EvalFile"]));
    net->network->verify(onVerifyNetwork, net->networkFile, file);

    auto statuses = net->network.get_status_and_errors();
    for (usize i = 0; i < statuses.size(); ++i)
    {
        const auto [status, error] = statuses[i];
        std::string message        = "Network replica " + std::to_string(i + 1) + ": ";
        if (status == SystemWideSharedConstantAllocationStatus::NoAllocation)
            message += "No allocation.";
        else if (status == SystemWideSharedConstantAllocationStatus::LocalMemory)
            message += "Local memory.";
        else if (status == SystemWideSharedConstantAllocationStatus::SharedMemory)
            message += "Shared memory.";
        else
            message += "Unknown status.";

        if (error.has_value())
            message += " " + *error;

        onVerifyNetwork(message);
    }
}

void Searcher::trace_eval(const std::function<void(const std::string&)>& out) const {
    StateListPtr trace_states(new std::deque<StateInfo>(1));
    Position     p;
    p.set(pos.fen(), options["UCI_Chess960"], &trace_states->back());

    verify_network();

    out("\n" + Eval::trace(p, *net->network));
}

std::vector<std::pair<usize, usize>> Searcher::get_bound_thread_count_by_numa_node() const {
    auto                                 counts = threads.get_bound_thread_count_by_numa_node();
    const NumaConfig&                    cfg    = numa_config();
    std::vector<std::pair<usize, usize>> ratios;
    NumaIndex                            n = 0;
    for (; n < counts.size(); ++n)
        ratios.emplace_back(counts[n], cfg.num_cpus_in_numa_node(n));
    if (!counts.empty())
        for (; n < cfg.num_numa_nodes(); ++n)
            ratios.emplace_back(0, cfg.num_cpus_in_numa_node(n));
    return ratios;
}

std::string Searcher::thread_binding_information_as_string() const {
    auto              boundThreadsByNode = get_bound_thread_count_by_numa_node();
    std::stringstream ss;
    if (boundThreadsByNode.empty())
        return ss.str();

    bool isFirst = true;

    for (auto&& [current, total] : boundThreadsByNode)
    {
        if (!isFirst)
            ss << ":";
        ss << current << "/" << total;
        isFirst = false;
    }

    return ss.str();
}

std::string Searcher::thread_allocation_information_as_string() const {
    std::stringstream ss;

    usize threadsSize = threads.size();
    ss << "Using " << threadsSize << (threadsSize > 1 ? " threads" : " thread");

    auto boundThreadsByNodeStr = thread_binding_information_as_string();
    if (boundThreadsByNodeStr.empty())
        return ss.str();

    ss << " with NUMA node thread binding: ";
    ss << boundThreadsByNodeStr;

    return ss.str();
}

}  // namespace

// ---------------------------------------------------------------------------
// Session: upstream UCIEngine, one command at a time, output via callback
// ---------------------------------------------------------------------------

using Time = std::chrono::steady_clock;
using ms   = std::chrono::milliseconds;

constexpr auto BenchmarkCommand = "speedtest";

class Session {
   public:
    Session(const char* argv0, OutputFn outputFn, void* outputContext, bool syzygyAllowed);

    bool execute(const std::string& cmd);

   private:
    // Delivers one message (possibly several lines) to the host, serialized
    // against the search thread's output like sync_cout was.
    void emit(std::string_view text);
    void print_info_string(std::string_view str);
    void start_debug_log(const fs::path& file);

    void               go(std::istringstream& is);
    void               bench(std::istream& args);
    void               benchmark(std::istream& args);
    void               position(std::istringstream& is);
    void               setoption(std::istringstream& is);
    u64                perft(const Search::LimitsType&);
    std::optional<Search::LimitsType> parse_limits(std::istream& is);

    void on_update_no_moves(const Searcher::InfoShort& info);
    void on_update_full(const Searcher::InfoFull& info, bool showWDL);
    void on_iter(const Searcher::InfoIter& info);
    void on_bestmove(std::string_view bestmove, std::string_view ponder);

    void init_search_update_listeners();

    void report_command_error(const std::string& message);

    OutputFn      output;
    void*         context;
    std::mutex    outputMutex;
    std::ofstream debugLog;          // Guarded by outputMutex
    char          debugLogLast = '\n';
    std::string   currentCmd;
    const bool    syzygyAllowed;

    // Last, so it is destroyed first: its search thread may still emit while
    // stopping, and emit() needs everything above.
    Searcher engine;
};

Session::Session(const char* argv0,
                 OutputFn    outputFn,
                 void*       outputContext,
                 bool        syzygyAllowed) :
    output(outputFn),
    context(outputContext),
    syzygyAllowed(syzygyAllowed),
    engine(argv0 ? std::optional{path_from_utf8(argv0)} : std::nullopt) {

    engine.get_options().add_info_listener([this](const std::optional<std::string>& str) {
        if (str.has_value())
            print_info_string(*str);
    });

    engine.set_on_debug_log_file([this](const fs::path& file) { start_debug_log(file); });

    init_search_update_listeners();
}

void Session::emit(std::string_view text) {
    std::lock_guard<std::mutex> lock(outputMutex);

    if (debugLog.is_open())
    {
        for (char c : text)
        {
            if (debugLogLast == '\n')
                debugLog << "<< ";
            debugLog << c;
            debugLogLast = c;
        }
        if (debugLogLast != '\n')
        {
            debugLog << '\n';
            debugLogLast = '\n';
        }
        debugLog.flush();
    }

    if (output)
        output(text.data(), text.size(), context);
}

void Session::start_debug_log(const fs::path& file) {
    std::lock_guard<std::mutex> lock(outputMutex);

    if (debugLog.is_open())
        debugLog.close();

    if (!file.empty())
    {
        debugLog.open(file, std::ifstream::out);

        if (!debugLog.is_open())
        {
            std::cerr << "Unable to open debug log file " << file << std::endl;
            exit(EXIT_FAILURE);
        }
        debugLogLast = '\n';
    }
}

void Session::print_info_string(std::string_view str) {
    std::string text;
    for (auto& line : split(str, "\n"))
    {
        if (!is_whitespace(line))
        {
            text += "info string ";
            text += line;
            text += '\n';
        }
    }
    if (!text.empty())
        emit(text);
}

void Session::init_search_update_listeners() {
    engine.set_on_iter([this](const auto& i) { on_iter(i); });
    engine.set_on_update_no_moves([this](const auto& i) { on_update_no_moves(i); });
    engine.set_on_update_full(
      [this](const auto& i) { on_update_full(i, engine.get_options()["UCI_ShowWDL"]); });
    engine.set_on_start([]() {});
    engine.set_on_bestmove([this](const auto& bm, const auto& p) { on_bestmove(bm, p); });
    engine.set_on_verify_network([this](const auto& s) { print_info_string(s); });
}

bool Session::execute(const std::string& cmd) {
    {
        std::lock_guard<std::mutex> lock(outputMutex);
        if (debugLog.is_open())
        {
            debugLog << ">> " << cmd << '\n';
            debugLog.flush();
        }
    }

    std::string token;

    currentCmd = cmd;
    std::istringstream is(cmd);

    is >> token;

    if (token == "quit" || token == "stop")
        engine.stop();

    // The GUI sends 'ponderhit' to tell that the user has played the expected move.
    // So, 'ponderhit' is sent if pondering was done on the same move that the user
    // has played. The search should continue, but should also switch from pondering
    // to the normal search.
    else if (token == "ponderhit")
        engine.set_ponderhit(false);

    else if (token == "uci")
    {
        std::stringstream ss;
        ss << "id name " << engine_info(true) << "\n" << engine.get_options() << '\n';
        emit(ss.str());
        emit("uciok\n");
    }

    else if (token == "setoption")
        setoption(is);
    else if (token == "go")
    {
        // send info strings after the go command is sent for old GUIs and python-chess
        print_info_string(engine.numa_config_information_as_string());
        print_info_string(engine.thread_allocation_information_as_string());
        go(is);
    }
    else if (token == "position")
        position(is);
    else if (token == "ucinewgame")
        engine.search_clear();
    else if (token == "isready")
        emit("readyok\n");

    // Add custom non-UCI commands, mainly for debugging purposes.
    else if (token == "flip")
    {
        if (auto err = engine.flip())
            report_command_error(err->what());
    }
    else if (token == "bench")
        bench(is);
    else if (token == BenchmarkCommand)
        benchmark(is);
    else if (token == "d")
        emit(engine.visualize() + "\n");
    else if (token == "eval")
        engine.trace_eval([this](const std::string& s) { emit(s + "\n"); });
    else if (token == "compiler")
        emit(compiler_info() + "\n");
    else if (token == "export_net")
    {
        std::optional<fs::path> file;
        std::string             filename;

        if (is >> filename)
            file = path_from_utf8(filename);

        engine.save_network(file);
    }
    else if (token == "--help" || token == "help" || token == "--license" || token == "license")
        emit(
          "\nStockfish is a powerful chess engine for playing and analyzing."
          "\nIt is released as free software licensed under the GNU GPLv3 License."
          "\nStockfish is normally used with a graphical user interface (GUI) and implements"
          "\nthe Universal Chess Interface (UCI) protocol to communicate with a GUI, an API, etc."
          "\nFor any further information, visit https://github.com/official-stockfish/Stockfish#readme"
          "\nor read the corresponding README.md and Copying.txt files distributed along with this program.\n"
          "\n");
    else if (!token.empty() && token[0] != '#')
        emit("Unknown command: '" + cmd + "'. Type help for more information.\n");

    return token != "quit";
}

std::optional<Search::LimitsType> Session::parse_limits(std::istream& is) {
    Search::LimitsType limits;
    std::string        token;

    limits.startTime = now();  // The search starts as early as possible

    while (is >> token)
    {
        if (token == "searchmoves")  // Needs to be the last command on the line
        {
            while (is >> token)
                limits.searchmoves.push_back(UCIEngine::to_lower(token));
            break;
        }

        else if (token == "wtime")
            is >> limits.time[WHITE];
        else if (token == "btime")
            is >> limits.time[BLACK];
        else if (token == "winc")
            is >> limits.inc[WHITE];
        else if (token == "binc")
            is >> limits.inc[BLACK];
        else if (token == "movestogo")
            is >> limits.movestogo;
        else if (token == "depth")
            is >> limits.depth;
        else if (token == "nodes")
            is >> limits.nodes;
        else if (token == "movetime")
            is >> limits.movetime;
        else if (token == "mate")
            is >> limits.mate;
        else if (token == "perft")
            is >> limits.perft;
        else if (token == "infinite")
            limits.infinite = 1;
        else if (token == "ponder")
            limits.ponderMode = true;

        if (is.fail())
        {
            report_command_error("Invalid argument for '" + token + "'");
            return std::nullopt;
        }
    }

    return limits;
}

void Session::go(std::istringstream& is) {

    auto limits = parse_limits(is);
    if (!limits)
        return;

    if (limits->perft)
        perft(*limits);
    else
        engine.go(*limits);
}

void Session::bench(std::istream& args) {
    std::string token;
    u64         num, nodes = 0, cnt = 1;
    u64         nodesSearched = 0;
    const auto& options       = engine.get_options();

    engine.set_on_update_full([&](const auto& i) {
        nodesSearched = i.nodes;
        on_update_full(i, options["UCI_ShowWDL"]);
    });

    std::vector<std::string> list = Benchmark::setup_bench(engine.fen(), args);

    num = count_if(list.begin(), list.end(),
                   [](const std::string& s) { return s.find("go ") == 0 || s.find("eval") == 0; });

    TimePoint elapsed = now();

    for (const auto& cmd : list)
    {
        std::istringstream is(cmd);
        is >> token;

        if (token == "go" || token == "eval")
        {
            std::cerr << "\nPosition: " << cnt++ << '/' << num << " (" << engine.fen() << ")"
                      << std::endl;
            if (token == "go")
            {
                auto limits = parse_limits(is);
                if (!limits)
                    continue;

                if (limits->perft)
                    nodesSearched = perft(*limits);
                else
                {
                    engine.go(*limits);
                    engine.wait_for_search_finished();
                }

                nodes += nodesSearched;
                nodesSearched = 0;
            }
            else
                engine.trace_eval([this](const std::string& s) { emit(s + "\n"); });
        }
        else if (token == "setoption")
            setoption(is);
        else if (token == "position")
            position(is);
        else if (token == "ucinewgame")
        {
            engine.search_clear();  // search_clear may take a while
            elapsed = now();
        }
    }

    elapsed = now() - elapsed + 1;  // Ensure positivity to avoid a 'divide by zero'

    dbg_print();

    std::cerr << "\n==========================="    //
              << "\nTotal time (ms) : " << elapsed  //
              << "\nNodes searched  : " << nodes    //
              << "\nNodes/second    : " << 1000 * nodes / elapsed << std::endl;

    // reset callback, to not capture a dangling reference to nodesSearched
    engine.set_on_update_full(
      [this](const auto& i) { on_update_full(i, engine.get_options()["UCI_ShowWDL"]); });
}

void Session::benchmark(std::istream& args) {
    // Probably not very important for a test this long, but include for completeness and sanity.
    static constexpr int NUM_WARMUP_POSITIONS = 3;

    std::string token;
    u64         cnt = 1;

    engine.set_on_update_full([](const auto&) {});
    engine.set_on_iter([](const auto&) {});
    engine.set_on_update_no_moves([](const auto&) {});
    engine.set_on_bestmove([](const auto&, const auto&) {});
    engine.set_on_verify_network([](const auto&) {});

    Benchmark::BenchmarkSetup setup = Benchmark::setup_benchmark(args);

    const auto numGoCommands = count_if(setup.commands.begin(), setup.commands.end(),
                                        [](const std::string& s) { return s.find("go ") == 0; });

    // Set options once at the start.
    auto ss = std::istringstream("name Threads value " + std::to_string(setup.threads));
    setoption(ss);
    ss = std::istringstream("name Hash value " + std::to_string(setup.ttSize));
    setoption(ss);
    ss = std::istringstream("name UCI_Chess960 value false");
    setoption(ss);

    // Warmup
    for (const auto& cmd : setup.commands)
    {
        std::istringstream is(cmd);
        is >> token;

        if (token == "go")
        {
            // One new line is produced by the search, so omit it here
            std::cerr << "\rWarmup position " << cnt++ << '/' << NUM_WARMUP_POSITIONS;

            auto limits = parse_limits(is);
            if (!limits)
                continue;

            // Run with silenced network verification
            engine.go(*limits);
            engine.wait_for_search_finished();
        }
        else if (token == "position")
            position(is);
        else if (token == "ucinewgame")
        {
            engine.search_clear();  // search_clear may take a while
        }

        if (cnt > NUM_WARMUP_POSITIONS)
            break;
    }

    std::cerr << "\n";

    cnt = 1;

    int           numHashfullReadings = 0;
    constexpr int hashfullAges[]      = {0, 999};  // Only normal hashfull and touched hash.
    constexpr int hashfullAgeCount    = std::size(hashfullAges);
    int           totalHashfull[hashfullAgeCount] = {0};
    int           maxHashfull[hashfullAgeCount]   = {0};

    auto updateHashfullReadings = [&]() {
        numHashfullReadings += 1;

        for (int i = 0; i < hashfullAgeCount; ++i)
        {
            const int hashfull = engine.get_hashfull(hashfullAges[i]);
            maxHashfull[i]     = std::max(maxHashfull[i], hashfull);
            totalHashfull[i] += hashfull;
        }
    };

    engine.search_clear();  // search_clear may take a while

    Time::time_point elapsed;
    Time::duration   totalTime(0);

    u64 nodes = 0, nodesSearched = 0;

    engine.set_on_update_full([&](const Searcher::InfoFull& i) { nodesSearched = i.nodes; });

    engine.set_on_start([&elapsed, &nodesSearched]() {
        elapsed       = Time::now();
        nodesSearched = 0;
    });

    engine.set_on_bestmove(
      [&totalTime, &elapsed, &nodes, &nodesSearched](const auto&, const auto&) {
          totalTime += Time::now() - elapsed;
          nodes += nodesSearched;
      });

    for (const auto& cmd : setup.commands)
    {
        std::istringstream is(cmd);
        is >> token;

        if (token == "go")
        {
            // One new line is produced by the search, so omit it here
            std::cerr << "\rPosition " << cnt++ << '/' << numGoCommands;

            auto limits = parse_limits(is);
            if (!limits)
                continue;

            // Run with silenced network verification
            engine.go(*limits);
            engine.wait_for_search_finished();

            updateHashfullReadings();
        }
        else if (token == "position")
            position(is);
        else if (token == "ucinewgame")
        {
            engine.search_clear();  // search_clear may take a while
        }
    }

    // Ensure positivity to avoid a 'divide by zero'
    const auto totalTimeMs = std::max<i64>(std::chrono::duration_cast<ms>(totalTime).count(), 1LL);

    dbg_print();

    std::cerr << "\n";

    static_assert(
      std::size(hashfullAges) == 2 && hashfullAges[0] == 0 && hashfullAges[1] == 999,
      "Hardcoded for display. Would complicate the code needlessly in the current state.");

    std::string threadBinding = engine.thread_binding_information_as_string();
    if (threadBinding.empty())
        threadBinding = "none";

    // clang-format off

    std::cerr << "==========================="
              << "\nVersion                    : "
              << engine_version_info()
              // "\nCompiled by                : "
              << compiler_info()
              << "Large pages                : " << (has_large_pages() ? "yes" : "no")
              << "\nUser invocation            : " << BenchmarkCommand << " "
              << setup.originalInvocation << "\nFilled invocation          : " << BenchmarkCommand
              << " " << setup.filledInvocation
              << "\nAvailable processors       : " << engine.get_numa_config_as_string()
              << "\nThread count               : " << setup.threads
              << "\nThread binding             : " << threadBinding
              << "\nTT size [MiB]              : " << setup.ttSize
              << "\nHash max, avg [per mille]  : "
              << "\n    single search          : " << maxHashfull[0] << ", "
              << totalHashfull[0] / numHashfullReadings
              << "\n    single game            : " << maxHashfull[1] << ", "
              << totalHashfull[1] / numHashfullReadings
              << "\nTotal nodes searched       : " << nodes
              << "\nTotal search time [s]      : " << totalTimeMs / 1000.0
              << "\nNodes/second               : " << 1000 * nodes / totalTimeMs << std::endl;

    // clang-format on

    init_search_update_listeners();
}

// UCI option names compare case-insensitively, as OptionsMap does.
static bool names_equal(const std::string& a, const std::string& b) {
    return !CaseInsensitiveLess{}(a, b) && !CaseInsensitiveLess{}(b, a);
}

void Session::setoption(std::istringstream& is) {
    engine.wait_for_search_finished();

    // OptionsMap::setoption's own parse, repeated here so an unknown option is
    // reported through this session instead of process stdout.
    std::string token, name, value;

    is >> token;  // Consume the "name" token

    // Read the option name (can contain spaces)
    while (is >> token && token != "value")
        name += (name.empty() ? "" : " ") + token;

    // Read the option value (can contain spaces)
    while (is >> token)
        value += (value.empty() ? "" : " ") + token;

    // Tablebases are process-wide, and loading them waits for every searcher
    // in the process to finish. An independent searcher must never stall the
    // others, so it refuses the option and keeps its current value.
    if (!syzygyAllowed && names_equal(name, "SyzygyPath"))
        emit("info string SyzygyPath is not available on independent searchers; option unchanged\n");
    else if (engine.get_options().count(name))
    {
        // Re-serialized in the normalized form the parse above produced; the
        // engine's parse of it yields the same name and value.
        std::istringstream normalized("name " + name + " value " + value);
        engine.get_options().setoption(normalized);
    }
    else
        emit("No such option: " + name + "\n");
}

u64 Session::perft(const Search::LimitsType& limits) {
    auto result = engine.perft(engine.fen(), limits.perft, engine.get_options()["UCI_Chess960"],
                               [this](const std::string& line) { emit(line + "\n"); });
    if (auto err = std::get_if<PositionSetError>(&result))
    {
        report_command_error(err->what());
        return 0;
    }

    auto nodes = std::get<u64>(result);
    emit("\nNodes searched: " + std::to_string(nodes) + "\n\n");
    return nodes;
}

void Session::position(std::istringstream& is) {
    std::string token, fen;

    is >> token;

    if (token == "startpos")
    {
        fen = StartFEN;
        is >> token;  // Consume the "moves" token, if any
    }
    else if (token == "fen")
        while (is >> token && token != "moves")
            fen += token + " ";
    else
        return;

    std::vector<std::string> moves;

    while (is >> token)
    {
        moves.push_back(token);
    }

    auto err = engine.set_position(fen, moves);
    if (err.has_value())
    {
        report_command_error(err->what());
        return;
    }
}

void Session::on_update_no_moves(const Searcher::InfoShort& info) {
    emit("info depth " + std::to_string(info.depth) + " score "
         + UCIEngine::format_score(info.score) + "\n");
}

void Session::on_update_full(const Searcher::InfoFull& info, bool showWDL) {
    std::stringstream ss;

    ss << "info";
    ss << " depth " << info.depth                            //
       << " seldepth " << info.selDepth                      //
       << " multipv " << info.multiPV                        //
       << " score " << UCIEngine::format_score(info.score);  //

    if (!info.bound.empty())
        ss << " " << info.bound;

    if (showWDL)
        ss << " wdl " << info.wdl;

    ss << " nodes " << info.nodes        //
       << " nps " << info.nps            //
       << " hashfull " << info.hashfull  //
       << " tbhits " << info.tbHits      //
       << " time " << info.timeMs        //
       << " pv " << info.pv;             //

    ss << '\n';
    emit(ss.str());
}

void Session::on_iter(const Searcher::InfoIter& info) {
    std::stringstream ss;

    ss << "info";
    ss << " depth " << info.depth                     //
       << " currmove " << info.currmove               //
       << " currmovenumber " << info.currmovenumber;  //

    ss << '\n';
    emit(ss.str());
}

void Session::on_bestmove(std::string_view bestmove, std::string_view ponder) {
    std::string text = "bestmove ";
    text += bestmove;
    if (!ponder.empty())
    {
        text += " ponder ";
        text += ponder;
    }
    text += '\n';
    emit(text);
}

void Session::report_command_error(const std::string& message) {
    emit("info string ERROR: Command `" + currentCmd + "` failed. Reason: " + message + "\n");
}

// ---------------------------------------------------------------------------
// Seam entry points
// ---------------------------------------------------------------------------

Session* session_create(const char* argv0, OutputFn output, void* context, bool syzygyAllowed) {
    init_process_tables();
    return new Session(argv0, output, context, syzygyAllowed);
}

bool session_execute(Session* session, const char* line, std::size_t length) {
    return session->execute(std::string(line, length));
}

void session_destroy(Session* session) { delete session; }

std::size_t network_loads_total() {
    auto&                       reg = registry();
    std::lock_guard<std::mutex> lock(reg.mutex);
    return reg.loads;
}

std::size_t networks_live() {
    auto&                       reg = registry();
    std::lock_guard<std::mutex> lock(reg.mutex);
    std::size_t                 live = 0;
    for (auto& [key, entry] : reg.entries)
        live += entry.expired() ? 0 : 1;
    return live;
}

std::uint64_t networks_content_hash() {
    std::vector<std::shared_ptr<SharedNetwork>> live;
    {
        auto&                       reg = registry();
        std::lock_guard<std::mutex> lock(reg.mutex);
        for (auto& [key, entry] : reg.entries)
            if (auto sp = entry.lock())
                live.push_back(std::move(sp));
    }
    std::uint64_t h = 0;
    for (auto& sp : live)
    {
        const auto& cfg = sp->context.get_numa_config();
        const usize replicas = cfg.requires_memory_replication() ? cfg.num_numa_nodes() : 1;
        for (usize n = 0; n < replicas; ++n)
            h = h * 1099511628211ULL
              ^ std::uint64_t(sp->network[NumaReplicatedAccessToken(n)].get_content_hash());
    }
    return h;
}

}  // namespace SwiftStockfishCore

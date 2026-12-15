#ifndef SWIFTSTOCKFISH_SEARCHER_CORE_H
#define SWIFTSTOCKFISH_SEARCHER_CORE_H

// The narrow seam between the C bridge (StockfishBridge.cpp) and the
// engine-side searcher (searcher/SearcherCore.cpp).
//
// WHY A SEAM: on Apple the bridge is compiled by SwiftPM WITHOUT the engine's
// SIMD flags, while the engine ships prebuilt in Stockfish.xcframework WITH
// them (`-mavx2 -mbmi2 -DSF_ENABLE_AVX2` on x86_64, `-DSF_ENABLE_DOTPROD` on
// ARM). Those flags change engine internals (attacks.h picks a different
// slider-attack table layout under USE_AVX2), so any engine code inlined into
// the bridge would disagree with the binary. SearcherCore.cpp therefore lives
// in the ENGINE build (the xcframework on Apple, the source target elsewhere)
// and this header carries only plain C++ types across.
//
// One `Session` is one independent searcher: its own options, position,
// transposition table, search threads and histories. Every session shares ONE
// read-only NNUE network per (net directory, EvalFile, NUMA config), loaded on
// first use, reference-counted, and freed with its last session. A session
// speaks UCI: `session_execute` runs one command line exactly as Stockfish's
// own UCI loop would, and output arrives through the `OutputFn` instead of
// std::cout. Nothing here touches process stdio.

#include <cstddef>
#include <cstdint>

namespace SwiftStockfishCore {

// Receives one complete engine message. `text` may contain several
// '\n'-separated lines (and empty ones); the receiver splits. Called with the
// session's output lock held, from the thread that runs `session_execute` or
// from the session's search thread.
using OutputFn = void (*)(const char* text, std::size_t length, void* context);

class Session;

// Builds a searcher. `argv0` plays the role of Stockfish's argv[0]: the net is
// looked up in its directory. Blocks while the net loads (first user only).
// Search threads are created on the calling thread; on Apple they run at
// QOS_CLASS_UTILITY, set where Stockfish creates them (Tools/patches/0012),
// since Darwin threads do not inherit their creator's QoS.
// With `syzygyAllowed` false, `setoption name SyzygyPath` is refused with an
// `info string` and the option keeps its value: loading tablebases is
// process-wide and waits for every searcher in the process to go idle.
Session* session_create(const char* argv0, OutputFn output, void* context, bool syzygyAllowed);

// Runs one UCI command line. Returns false once the command was `quit`; the
// caller then destroys the session. Must not be called concurrently for one
// session (the bridge's single session thread serializes it).
bool session_execute(Session* session, const char* line, std::size_t length);

// Stops any search, joins the search threads, and releases the shared net.
void session_destroy(Session* session);

// Diagnostics for tests: how many networks have been loaded in this process,
// how many are alive now, and a content hash over every live network (0 when
// none). The hash is the engine's own NNUE content hash, so a search that
// wrote into shared weights would change it.
std::size_t   network_loads_total();
std::size_t   networks_live();
std::uint64_t networks_content_hash();

}  // namespace SwiftStockfishCore

#endif

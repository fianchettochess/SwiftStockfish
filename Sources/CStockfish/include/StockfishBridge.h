#ifndef STOCKFISH_BRIDGE_H
#define STOCKFISH_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef const void *SFEngineRef;
typedef void (*SFOutputCallback)(const char *line, const void *context);

// Each engine is an independent Stockfish searcher that speaks UCI: send
// command lines with `sf_send_command`, receive output lines (without '\n')
// through the output callback. Output arrives on the engine's own threads.
// No engine touches process stdin/stdout.
//
// CONTRACT for direct CStockfish consumers (the Swift `StockfishEngine` wrapper
// already upholds all of this internally, so Swift API users need not care):
//   * `sf_create` engines are EXCLUSIVE: at most one is live per process, and
//     `sf_create` blocks until any prior one is destroyed (the contract every
//     existing caller was written against).
//   * `sf_create_searcher` engines are INDEPENDENT: any number may be live at
//     once, alongside an `sf_create` engine, and creating one never waits for
//     another. Each has its own options, position, hash table and threads;
//     all share one read-only NNUE network per net directory.
//   * Only `sf_create` engines may set `SyzygyPath`. Tablebases are
//     process-wide and loading them waits until no engine in the process is
//     searching, so an independent searcher answers
//     `info string SyzygyPath is not available on independent searchers;
//     option unchanged` and keeps the option's value.
//   * One `sf_send_command` string may hold several '\n'-separated command
//     lines; they run in order. Lines after a `quit` are dropped.
//   * Malformed input (an illegal `position` FEN/move, a bad `go` argument,
//     or a failed `flip`/`perft`) emits `info string ERROR: ...` and drops the
//     offending command without terminating the host process (`Fianchetto-a4jxp`).
//   * Call `sf_destroy` EXACTLY ONCE per successful create. A second
//     `sf_destroy`, or any `sf_send_command` / `sf_set_output_callback` after
//     `sf_destroy`, is undefined behaviour (use-after-free) — the returned
//     `SFEngineRef` is dangling once destroyed.
//   * Do not call these concurrently on the same engine; serialize them.
//     Different engines may be driven from different threads freely.
//   * `sf_send_command(engine, NULL)` and calls with a NULL `engine` are no-ops
//     (defensively guarded); every other misuse above is caller responsibility.
SFEngineRef sf_create(const char *nnueDir);
SFEngineRef sf_create_searcher(const char *nnueDir);
void sf_destroy(SFEngineRef engine);
void sf_set_output_callback(SFEngineRef engine, SFOutputCallback callback, const void *context);
void sf_send_command(SFEngineRef engine, const char *command);

/// Wait until no `sf_create` engine is live (the process-wide gate that
/// `sf_create` blocks on is free). `sf_create_searcher` engines do not hold
/// the gate. Returns true if the gate freed within `timeoutMs`, false on
/// timeout. Intended for tests that run engine lifecycles back-to-back:
/// waiting here keeps the NEXT test's ready-timeout budget from silently
/// absorbing the PREVIOUS engine's teardown latency. Returns immediately when
/// nothing is live.
bool sf_wait_idle(int timeoutMs);

/// Diagnostics: networks loaded in this process so far, networks alive now,
/// and a hash of the contents of every live network (0 when none). A network
/// is loaded once and shared by every engine using it, and freed with the last.
size_t sf_network_loads_total(void);
size_t sf_networks_live(void);
uint64_t sf_networks_content_hash(void);

/// Diagnostics: engines (exclusive or independent) whose searcher exists now.
/// Drops when sf_destroy returns, after the searcher's hash table and threads
/// are freed.
size_t sf_sessions_live(void);

#ifdef __cplusplus
}
#endif

#endif

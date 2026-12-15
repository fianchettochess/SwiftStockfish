# Contributing to SwiftStockfish

Thank you for helping improve SwiftStockfish. Keep each pull request focused,
add or update tests for behavior changes, and describe any platform assumptions
that affect the binary and source build paths.

## Testing

Run the default offline suite before submitting a change:

```sh
swift test
```

The live-engine tests download the required NNUE networks and are opt-in:

```sh
SWIFTSTOCKFISH_INTEGRATION=1 swift test
```

Changes to the engine source, bridge, package manifest, or build scripts should
be checked on both an Apple host (the xcframework path) and Linux (the
from-source path) when possible. Do not add tests that contact the network to
the default suite; use the injected transport seam for hermetic loader tests.

## Engine twins

The NNUE hashing, the net check and the download provisioner are shared with
SwiftReckless as **twins**: the files listed in `Tools/check-engine-twins.py` must be
byte-identical to SwiftReckless's after name normalisation. Engine-specific facts
(net names, digests, sizes, URLs, public errors) live only in
`Sources/SwiftStockfish/StockfishNetworkLoader.swift` and
`Sources/SwiftStockfishNetworkDownload/StockfishNetworkLoader+Download.swift`. To change
a twin, edit it here, run `python3 Tools/check-engine-twins.py --update`, copy
`Tools/engine-twins/` into SwiftReckless, port the change there, and run
`python3 Tools/check-engine-twins.py --sibling <path to the other checkout>`
from either repository. CI runs the check without `--sibling`; the release
workflow (`.github/workflows/release.yml`) also checks out the sibling's default
branch and runs it with `--sibling`, failing the release on drift, so land the
port in the sibling's default branch before dispatching a release.

## Stockfish updates and generated binaries

Use `Tools/update-stockfish.sh <tag>` to refresh the vendored engine and reapply
the patches in `Tools/patches/`. Keep `.upstream-version`, the network manifest,
patch documentation, and the rebuilt xcframework in sync. Review all vendored
source changes before committing them.

Do not hand-edit or submit an unexplained prebuilt engine. The corresponding
source, local patches, and `Tools/build-xcframework.sh` must reproduce every
distributed Stockfish binary.

## Licensing and repository hygiene

SwiftStockfish and contributions to it are distributed under GPL-3.0 because
the package ships and links Stockfish. Contributions must be original or
available under terms compatible with that license. Record the source, exact
revision, license, and purpose of any newly incorporated third-party material
in `THIRD_PARTY_NOTICES.md` and the relevant source documentation.

Do not commit credentials, tokens, session URLs, private network addresses,
hostnames, user-specific filesystem paths, NNUE downloads, or unrelated logs.
Inspect the staged diff before pushing; deleting sensitive data in a later
commit does not remove it from Git history.

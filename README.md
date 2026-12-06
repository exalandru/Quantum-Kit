# QuantumKit

Shared Swift package of the Quantum suite.

## Products

- **QuantumStore** — client library of the shared model store: manifest / catalogue / installs /
  store formats, canonical JSON and (in later steps) the on-disk store, installer, resolver and GC.
  Zero external dependencies (Foundation, CryptoKit).

The normative format is specified in
`$QUANTUM_DEV_DATA/Projects/Quantum-Suite/Quantum Portal/docs/specs/model-store-format.md` (Quantum Portal repo,
`docs/specs/model-store-format.md`).

## Tests

Always run the suite through the guarded runner (memory ceiling and descendant-tree kill); never
call `swift test` directly, under `timeout`, or in the background.

```sh
make test                                   # debug, then release
TEST_MEM_LIMIT_GB=8 scripts/swift-test-guarded.sh
TEST_MEM_LIMIT_GB=8 scripts/swift-test-guarded.sh -c release
```

After a run, `pgrep -fl swiftpm-testing-helper` must print nothing.

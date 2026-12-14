# QuantumKit

Shared Swift package of the Quantum suite.

## Products

- **QuantumStore** — client library of the shared model store: manifest / catalogue / installs /
  store formats, canonical JSON, the on-disk store (`ModelStore`: lock, leases, blob relocation), the installer
  (`install`), the resolver (`resolve`), garbage collection (`collectGarbage`), `verify`, the catalogue client and
  the Hugging Face transport. Zero external dependencies (Foundation, CryptoKit, Darwin).
- **QuantumUI** — the suite design system: `Theme` (colours, spacing, radii, sizes), the `Q*` components and
  `Resources/tokens.css`, the same tokens for HTML mockups (`TokensParityTests` keeps the two equal).
- **QuantumModels** — the shared in-app Models sheet (`ModelsSheet`, `AppModels`), `LocalConverter`, model
  operations used by the Portal, the Hugging Face token store, and `SuiteApp` (ids, colours, icons of the suite apps).

- **QuantumRewriting** — Foundation-only logic both engines share: prompt format detection (`stylus.json`), Stylus's
  system prompt and `Target:` turn, the model ids a rewriter job accepts (`stylus-4b`, `custom-rewriter`), job files, custom
  folders, output sanitising.
- **QuantumSafety** — Foundation-only. `InputGuard.screen(_:)`: Stylus's minors-safety input guard (layer 1), a port of
  `QuantumStylus/guard/guard.py` with its `terms.json` as a resource. The apps call it on the user's request before it reaches
  Stylus or a custom rewriter (ADR 0008, Amendment 2). It is not the image content filter of ADR 0008. The parity golden
  (`Tests/QuantumSafetyTests/Fixtures/guard-golden.jsonl`) is generated from guard.py by `scripts/gen-guard-golden.py`; when
  `terms.json` changes, copy it from `QuantumStylus/guard/` and regenerate (a test fails otherwise).

- **QuantumContentFilter** (`ContentFilter/`, a package of its own) — the image content classifier of ADR 0008: `ContentClassifier`
  (`load(from:)`, `score(image:)`, `isFlagged(_:threshold:)`, `videoSampleIndices`/`videoScore`), a port of
  `Freepik/nsfw_image_detector` (EVA02-B/14 @448) to MLX Swift with Pillow-exact preprocessing. It is the only part of the Kit that
  links MLX (`mlx-swift` 0.33.0, exact), so it is not a target of the root package: QuantumStore & co. stay dependency-free, and
  the `QuantumSafety` product (the input guard) keeps linking no MLX (a SwiftPM product links all its targets). Apps add
  `.package(path: ".../QuantumKit/ContentFilter")`. Tests: run `../scripts/swift-test-guarded.sh` from `ContentFilter/`; golden
  parity against PyTorch (`scripts/gen-golden.py`, fixtures in `Tests/ContentFilterTests/Fixtures`), weights from the staged store
  model (`QUANTUM_CF_WEIGHTS`, or staged under `$QUANTUM_DEV_DATA`).

The normative format is specified in
`docs/specs/model-store-format.md` in the Quantum Portal repository.

## Models your app converts itself (`local-conversion`)

Some models have no download: the app produces them on the user's Mac from a published model (ADR 0006: H3-Image,
Anima). The app still lists them in `quantum-requirements.json` and the shared Models sheet drives them (license
step, progress, Cancel, retry, Remove). Two parts:

1. **Requirements** — an ordinary entry. No marker: a model id that has a registered converter is a conversion row.
   Presentation fields (`section`, `group`, `role`, …) work as for any row. A requirement whose id is neither in the
   catalogue nor registered shows "Not in the model catalogue".
2. **A `LocalConverter`** registered per model id with `AppModels(…, localConverters: [...])`. It supplies the row
   (name, license, sizes, variants), the catalogue models it needs first (`from` components), and `install`. QuantumKit
   runs: license click-through (recorded as `licenseAcceptedAt`) → `from` dependencies through the normal catalogue
   install (skipped when already installed) → your `install` → check that the model is registered. Cancel, failure,
   Retry (Get again), Remove, leases, GC and `acquire` then treat the result like any installed model.

```swift
struct H3Converter: LocalConverter {
    let modelId = "minimax-h3-image"
    let displayName = "MiniMax H3-Image"
    let license = CatalogueLicense(id: "minimax-community", name: "MiniMax Community License",
                                   acceptance: .clickThrough, label: "Not licensed in the EU, UK, KR, US")
    let licenseURL = URL(string: "https://huggingface.co/MiniMaxAI/MiniMax-H3-Image/blob/main/LICENSE")
    let variants: [Variant] = [.q8, .q6, .q4]

    func downloadBytes(for v: Variant) -> Int64 { 61_000_000_000 }          // shown, space check, progress total
    func producedBytes(for v: Variant) -> Int64 { v == .q8 ? 33_000_000_000 : 25_000_000_000 }
    func dependencies(for v: Variant) -> [LocalConversionDependency] {      // `from` sources, installed first
        [.init(modelId: "qwen3-vl-32b-text-encoder", variant: v)]
    }

    func install(variant: Variant, progress: @escaping @Sendable (ConversionProgress) -> Void,
                 context: LocalConversionContext) async throws {
        // 1. download the source (report .downloading bytes), checking `try context.checkCancellation()` as you go
        // 2. convert; write every produced file through `context.makeWriter()` (a file in the store's tmp/);
        //    report `.converting` with done/total so the row says "Converting…"
        // 3. build the `local-conversion` ModelManifest (`from` components copy file entries of the dependency)
        let manifest: ModelManifest = …
        let files: [String: VerifiedFile] = …          // logical path → writer.finish()
        try await context.register(manifest: manifest, files: files)   // = ModelStore.registerLocalConversion
    }
}

let models = AppModels(app: .qis, requirements: requirements, store: store, transport: transport,
                       localConverters: [H3Converter()])
```

Rules: `install` must end in `context.register` (otherwise the row fails with "finished without registering"); it
runs on cancellation by task cancellation (throw `CancellationError`); files from `makeWriter()` that were not
published are deleted when the run ends, so a cancelled or failed conversion leaves `tmp/` clean. A dependency with a
click-through license that was never accepted fails the row with a message asking to get it from the list first.
A converter wins over a catalogue entry with the same id.

## Tests

Always run the suite through the guarded runner (memory ceiling and descendant-tree kill); never
call `swift test` directly, under `timeout`, or in the background.

```sh
make test                                   # debug, then release
TEST_MEM_LIMIT_GB=8 scripts/swift-test-guarded.sh
TEST_MEM_LIMIT_GB=8 scripts/swift-test-guarded.sh -c release
```

After a run, `pgrep -fl swiftpm-testing-helper` must print nothing.

Parity tests and golden captures need upstream checkpoints: set `QUANTUM_DEV_DATA` to the folder that holds them; without it those tests skip.

## License

Apache License 2.0, see [LICENSE](LICENSE). Model weights downloaded through the store keep their own licences (shown and accepted in the apps).

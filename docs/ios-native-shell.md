# Coquille native Apple (SwiftUI) + Coeur Rust (`ergonote-ffi`)

Ce document decrit l'echafaudage UniFFI et le script d'orchestration unique
`scripts/build-apple-xcframework.sh` pour utiliser le coeur Rust partage depuis une
interface native SwiftUI (iPadOS / iOS / macOS) ou Kotlin/Compose (Android).

## Architecture en bref

- **Coeur Rust (`crates/ffi`, couche L5)** : expose `CoreSession`, `FfiNode`, `FfiPageSummary`
  et `FfiError` via Mozilla UniFFI, au-dessus de `ergonote-engine` et `ergonote-store`,
  sans aucune dependance a `egui`, `eframe` ou `winit`.
- **Pipeline unique (`scripts/build-apple-xcframework.sh`)** : automatise en une commande
  la compilation croisee, l'assemblage `lipo` / `xcodebuild -create-xcframework`,
  la generation `uniffi-bindgen-swift` (`ergonote_ffi.swift`, `ergonote_ffiFFI.h`,
  `module.modulemap`) et la creation du paquet Swift local `dist/apple/ErgoNoteCore`.

## Utilisation du script de build

### 1. Depuis un Mac (ou depuis Linux vers le Mac en SSH)

Directement sur macOS :

```bash
bash scripts/build-apple-xcframework.sh --with-macos --zip
```

Depuis Linux en pilotant le Mac reseau :

```bash
MAC_SSH=user@mac-host bash scripts/build-apple-xcframework.sh --with-macos --zip
```

Livrables generes dans `dist/apple/` :

- `dist/apple/ErgoNoteFFI.xcframework` (tranches `ios-arm64`, `ios-arm64-simulator`,
  plus `macos-arm64` avec `--with-macos` et simulateur Intel avec `--with-intel-sim`)
- `dist/apple/ErgoNoteCore/` (Swift Package pret a importer dans Xcode)
- `dist/apple/Headers/` (`ergonote_ffiFFI.h`, `module.modulemap`)

### 2. Verification locale sur Linux sans Mac (`--bindings-only`)

Permet de compiler `ergonote-ffi` et de verifier que les interfaces Swift (et Kotlin
avec `--kotlin`) se generent proprement apres toute modification de l'API Rust :

```bash
bash scripts/build-apple-xcframework.sh --bindings-only --kotlin
```

## Integration dans Xcode

1. Ouvrir `ios/ErgoNote.xcodeproj` (ou un nouveau projet SwiftUI cible iPadOS 16+).
2. Menu **File > Add Package Dependencies... > Add Local...** et selectionner
   `dist/apple/ErgoNoteCore`.
3. Relier le produit `ErgoNoteCore` a la cible iOS/iPadOS.
4. Envelopper `CoreSession` dans un ViewModel `@MainActor` (ne jamais exposer
   directement les types FFI bruts dans les vues SwiftUI) :

```swift
import ErgoNoteCore
import SwiftUI

@MainActor
final class NotebookStore: ObservableObject {
    @Published var nodes: [FfiNode] = []
    private let session: CoreSession

    init(notebooksDir: URL, settingsFile: URL) throws {
        self.session = try CoreSession.open(
            notebooksDir: notebooksDir.path,
            settingsFile: settingsFile.path,
            seedSampleIfEmpty: true
        )
        self.nodes = try session.tree()
    }
}
```

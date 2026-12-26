<p align="center">
  <img src="docs/images/bandwidth-hero.svg" alt="ThunderCopy — Max-bandwidth Mac-to-Mac transfers over Thunderbolt" width="100%">
</p>

# ThunderCopy

**Saturate the fastest link between two nearby Macs — up to 40 Gb/s (~3.0 GB/s real-world) over a Thunderbolt cable.**

ThunderCopy is a native macOS app and CLI for moving massive files and directories peer-to-peer with zero cloud, zero accounts, and zero NAS. Plug in a Thunderbolt 4 / USB4 cable between two Macs, pair once with a six-digit code, and push multi-gigabyte 4K movies or 140 GB LLM checkpoints at cable speed — with folder trees, timestamps, permissions, and Finder tags preserved, non-destructive "Keep Both" naming, and automatic resume if a cable is bumped.

> **Download for Mac (Apple silicon, macOS 14+):** [**Download ThunderCopy.dmg (Latest Release)**](https://github.com/dparksports/thunder-copy/releases/download/v2026.12.26.3/ThunderCopy-2026.12.26.3-macos-arm64.dmg) · [All Releases](https://github.com/dparksports/thunder-copy/releases/latest)
>
> **Status:** Working as a native macOS app and CLI, tested end-to-end over loopback (58 tests). **Observed real-world speed:** ~850 MB/s over Thunderbolt between a MacBook Pro (M6) and a MacBook Air (M4); transfer times in the table below are estimated from typical link speeds.

---

## Max-Bandwidth Examples: Movies & LLM Weights

When you're moving tens or hundreds of gigabytes between a MacBook Pro and a Mac Studio / Mac mini, Wi-Fi and Gigabit Ethernet become the bottleneck. ThunderCopy automatically ranks and selects the **Thunderbolt Bridge** first (`10–40 Gb/s`), falling back to wired Ethernet and then Wi-Fi only if no cable is present.

<p align="center">
  <img src="docs/images/bandwidth-comparison.svg" alt="Real-World Transfer Time: 50 GB 4K Movie and 140 GB Llama 3.3 70B LLM Weights across Thunderbolt, 10GbE, Wi-Fi 6E, and 1GbE" width="100%">
</p>

| Workload | Size | Thunderbolt 4 / USB4 (~3.0 GB/s) | 10Gb Ethernet (~1.1 GB/s) | Wi-Fi 6E (~150 MB/s) | Gigabit Ethernet (~115 MB/s) |
|---|---:|---:|---:|---:|---:|
| **Full 4K UHD Movie** (Blu-ray remux / ProRes reel) | 50 GB | **~17 sec** | ~45 sec | ~5.5 min | ~7.2 min |
| **Llama 3.3 70B Q4** (4-bit quantized GGUF / MLX) | 40 GB | **~13 sec** | ~36 sec | ~4.4 min | ~5.8 min |
| **Llama 3.3 70B / Qwen 72B** (FP16 safetensors) | 140 GB | **~47 sec** | ~2.1 min | ~15.5 min | ~20.3 min |

### Example CLI Commands

On the receiving Mac (Mac Studio / Mac mini):

```bash
thundercopy receive
# receiving into ~/Downloads/ThunderCopy as “Studio” — Ctrl-C to stop
```

On the sending Mac — copy a **50 GB 4K movie** or a **140 GB sharded LLM weight directory** directly over the Thunderbolt Bridge:

```bash
# Send a full 4K UHD movie
thundercopy send ~/Movies/Dune-Part-Two-4K-Remux.mkv --to "Studio"

# Send a sharded 70B LLM checkpoint directory (preserves structure, dates & permissions)
thundercopy send ~/.cache/huggingface/hub/models--meta-llama--Llama-3.3-70B-Instruct --to "Studio"
```

---

## How ThunderCopy Saturates the Link

<p align="center">
  <img src="docs/images/protocol-flow.svg" alt="How ThunderCopy saturates the link: Link Selection, Mutual Auth, Encrypted Stream, Verified and Atomic" width="100%">
</p>

A Thunderbolt or USB4 cable between two Macs brings up the **Thunderbolt Bridge** — a private `10–40 Gb/s` point-to-point network between those two machines. ThunderCopy discovers peers and prefers the bridge automatically by combining three public macOS sources (since no single API answers the question):

- **IOKit** identifies which `en` interfaces hang off Thunderbolt IP ports.
- **ifconfig** shows which interfaces macOS grouped into the Thunderbolt Bridge.
- **SystemConfiguration's dynamic store** reports whether each link is actively up.

> **Tip:** A charge-only USB-C cable carries no data. If your peer doesn't appear on the bridge, use a certified Thunderbolt 3/4/5 or USB4 cable.

---

## The Mac App

`ThunderCopy.app` is a single-window native SwiftUI app built for zero-config cable transfers:

1. **Drop files or folders on the window** (or pick them with `⌘O`).
2. **Click Send next to the other Mac.** On first contact, verify the matching six-digit pairing code on both screens and click **Accept**. After that, the two Macs are paired and trusted.
3. **Done.** Files land in `~/Downloads/ThunderCopy` with original dates, permissions, and Finder tags intact.

Built-in safeguards:

- **Plain-English status bar**: Tells you what's happening ("Cable connected. Open ThunderCopy on the other Mac.") or links straight to the right System Settings pane if Local Network permission is off.
- **Explicit incoming sheet**: Shows sender, item count, total size, and destination; **Accept** is disabled if free disk space is insufficient.
- **Human-readable progress**: `"812 MB of 50.0 GB · ~16 seconds remaining"`.
- **Non-destructive & resumable**: Existing files are never overwritten ("Keep Both"), declined transfers write nothing, and interrupted transfers resume from where they stopped.
- **Background-ready**: Closing the window keeps the receiver listening and brings the window forward when files arrive.

Settings (`⌘,`) lets you configure your visible Mac name, destination folder, and trusted Macs list.

### Download (No Developer Tools Needed)

1. Download [**ThunderCopy-2026.12.26.3-macos-arm64.dmg**](https://github.com/dparksports/thunder-copy/releases/download/v2026.12.26.3/ThunderCopy-2026.12.26.3-macos-arm64.dmg) (or visit the [Latest Release](https://github.com/dparksports/thunder-copy/releases/latest) page).
2. Open the `.dmg` and drag **ThunderCopy** into **Applications**.
3. On first launch, `Control-click ▸ Open` once if macOS asks (the app is ad-hoc signed rather than notarized), then click **Allow** when prompted for **Local Network** access.

### Build from Source

```bash
git clone https://github.com/dparksports/thunder-copy.git && cd thunder-copy
scripts/build-app.sh        # builds dist/ThunderCopy.app, .dmg, .zip, and SHA-256
open dist/ThunderCopy.app
```

Only the Xcode Command Line Tools (Swift 5.9+ on macOS 14+) are required. Allow **Local Network** access on first launch so Macs can discover each other.

---

## Command Line

```bash
swift build -c release
.build/release/thundercopy status
```

Useful commands:

```bash
thundercopy list                                       # list nearby Macs
thundercopy status                                     # fingerprint, trusted Macs, Thunderbolt state
thundercopy unpair "Bob’s Mac mini"                    # revoke trust for a paired Mac
thundercopy send model.gguf --host 169.254.100.2:53210 # direct IP when mDNS discovery is blocked
```

---

## Security Model

<p align="center">
  <img src="docs/images/security.svg" alt="Trust, built in: pairing code, pinned identities, two-way encryption, nothing overwritten" width="100%">
</p>

- **Committed Pairing:** Both Macs commit to their nonce (`SHA-256`) *before* revealing it, sign the full transcript with their `Ed25519` identity, and derive a six-digit verification code from both keys and nonces.
- **Key Pinning:** Once accepted, a peer's public key is pinned on every future connection; a mismatched key fails immediately.
- **Authenticated Encryption:** `X25519` → `HKDF-SHA256` → `AES-GCM` with strict per-direction record counters (replayed, reordered, or reflected records fail to open).
- **Verified & Scoped Writes:** Every file is `SHA-256` verified before atomic rename into place, with path-traversal validation confining all writes to your chosen destination folder.

---

## Requirements & Development

- **macOS 14 or later** on both Macs
- **Swift 5.9+** toolchain (Xcode or Command Line Tools)

```bash
./scripts/ci.sh        # debug build + full test suite + release build
swift test             # run unit + loopback end-to-end tests (58 tests)
```

| Path | Role |
| --- | --- |
| `Sources/ThunderCopyCore` | Identity, handshake, encrypted connection, discovery, Thunderbolt link monitor, sender/receiver, coordinator, and app model |
| `Sources/ThunderCopyApp` | Native SwiftUI app (window, request sheet, Settings, menus) |
| `Sources/ThunderCopyCLI` | `thundercopy` CLI |
| `Tests/ThunderCopyCoreTests` | Swift Testing suites (unit + loopback end-to-end) |
| `scripts/` | Local CI, release, `build-app.sh`, and icon generator |

---

## Releases & Roadmap

Versions use calendar tags (`v2026.12.25`, etc.):

```bash
./scripts/build-app.sh         # dist/ThunderCopy.app + .dmg + .zip + .sha256
./scripts/release.sh           # CI + release build + dist/ dmg/zip + local tag
./scripts/release.sh --push    # also push branch and tag to origin
```

**Roadmap:**
- Additional two-Mac Thunderbolt cable throughput benchmarks (observed ~850 MB/s between MacBook Pro M6 and MacBook Air M4)
- Developer ID signing and notarization
- Universal binary (Apple silicon + Intel)
- Keychain-backed identity key storage
- Built-in link speed test in the app

## License

[Apache-2.0](LICENSE)

---

Copyright © 2026 Dan Park.
Released under the [Apache License 2.0](LICENSE).
Made with ❤️ in California.

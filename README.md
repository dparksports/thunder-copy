<p align="center">
  <img src="docs/images/hero.svg" alt="ThunderCopy — files between Macs at cable speed" width="100%">
</p>

# ThunderCopy

**Move files between nearby Macs at the speed of the fastest link between them — the Thunderbolt cable, if you have one.**

ThunderCopy is peer-to-peer: no cloud, no accounts, no server. Two Macs find each other, pair once with a six-digit code, and from then on move files directly — folder trees, dates, permissions and Finder tags included. Nothing already on the receiving Mac is ever overwritten, and an interrupted transfer picks up where it stopped.

> **Status:** the engine and CLI are working and tested end-to-end over loopback (42 tests). The menu-bar app is the next milestone — see the [roadmap](#roadmap).

## Requirements

- macOS 14 or later, on both Macs
- Swift 5.9 toolchain (Xcode or Command Line Tools)

## Try it

```bash
git clone <this-repo> && cd thunder-copy
swift build -c release
.build/release/thundercopy status
```

On the receiving Mac:

```bash
thundercopy receive
# receiving into ~/Downloads/ThunderCopy as “Alice’s MacBook Pro” — Ctrl-C to stop
```

On the sending Mac:

```bash
thundercopy send ~/Movies/dailies ~/Reports/q4.pdf --to "Bob’s Mac mini"
```

First contact shows the same six digits on both screens — confirm that they match and the transfer runs. After that the two Macs are paired and sends go through without prompts.

Useful extras:

```bash
thundercopy list                  # who is nearby right now
thundercopy status                # fingerprint, trusted Macs, Thunderbolt state
thundercopy unpair "Bob’s Mac mini"
thundercopy send report.pdf --host 169.254.100.2:53210   # direct IP when discovery is blocked
```

The first run may ask for **Local Network** permission (System Settings → Privacy & Security → Local Network). Allow it or discovery finds nothing — direct `--host` sends still work.

<p align="center">
  <img src="docs/images/flow.svg" alt="How a transfer runs: choose files, spot the other Mac, confirm the code, verified and done" width="100%">
</p>

## Why the cable

A Thunderbolt/USB4 cable between two Macs brings up the **Thunderbolt Bridge** — a private 10–40 Gb/s network between exactly two machines. ThunderCopy prefers it automatically and falls back to Ethernet, then Wi-Fi, using the same protocol on any of them.

How it finds the bridge (three public sources, because no single API answers the question):

- **IOKit** identifies which `en` interfaces hang off Thunderbolt IP ports,
- **ifconfig** shows which of those the system grouped into a bridge,
- **SystemConfiguration's dynamic store** reports whether each link is up.

A charge-only USB-C cable carries no data — if the peer never appears, try a Thunderbolt or USB4 cable.

<p align="center">
  <img src="docs/images/security.svg" alt="Trust, built in: pairing code, pinned identities, two-way encryption, nothing overwritten" width="100%">
</p>

## Security model

- **Pairing:** both Macs commit to their nonce (SHA-256) *before* either is revealed, sign the whole transcript with their Ed25519 identity, and show a six-digit code derived from both keys and both nonces. A man-in-the-middle cannot try nonces until the codes match — the commitment forbids it.
- **Pinning:** after you accept a Mac, its public key is required on every later connection. A different key claiming the same Mac fails the connection.
- **Transport:** X25519 → HKDF-SHA256 → AES-GCM with strict per-direction counters; replayed, reordered or reflected records fail to open.
- **Integrity:** every file is SHA-256 verified against the sender's digest and only then renamed into place, under a "Keep Both" name if that name is taken.
- **Scope:** paths are validated against traversal; the receiver writes only inside the folder you chose.

## Development

```bash
./scripts/ci.sh        # debug build + full test suite + release build
swift test             # tests only
```

The suite runs two complete coordinators against each other over loopback: metadata-preserving folder transfers, keep-both naming, declines, mid-transfer interruption and resume, cancellation, key pinning, and the record-layer guarantees (tampered, replayed, reflected and skipped-counter records all fail to open).

Layout:

| Path | What |
| --- | --- |
| `Sources/ThunderCopyCore` | identity, handshake, encrypted connection, discovery, link monitor, sender/receiver, coordinator |
| `Sources/ThunderCopyCLI` | the `thundercopy` command |
| `Tests/ThunderCopyCoreTests` | Swift Testing suites (unit + loopback end-to-end) |
| `scripts/` | local CI and release |

## Releases

Versions are dates: `v2026.12.25` and so on.

```bash
./scripts/release.sh          # CI, release build, dist/ zip + notes, local tag
./scripts/release.sh --push   # also push and create the GitHub release (needs gh)
```

## Roadmap

- Menu-bar app (SwiftUI): send via drag-and-drop or open panel, incoming-request sheet, settings, preflight status card — HIG throughout
- Validation over a real two-Mac Thunderbolt cable and honest benchmark numbers
- App bundle polish: icon, universal binary, notarization
- Identity key stored in the Keychain instead of a 0600 file
- Speed test built into the app

## License

[Apache-2.0](LICENSE)

import AppKit
import SwiftUI
import ThunderCopyCore

/// Progressive-disclosure diagnostics popover launched from the window toolbar:
/// keeps the main canvas calm while surfacing Thunderbolt interfaces, free disk space,
/// and this Mac's fingerprint when needed.
struct LinkDiagnosticsPopover: View {
    @Environment(AppModel.self) private var model
    @Stored private var copiedFingerprint = false

    private var freeSpaceText: String {
        guard let bytes = DestinationCheck.freeBytes(of: model.settings.destination) else {
            return "Unknown"
        }
        return "\(Format.bytes(bytes)) available"
    }

    private var thunderboltSummary: String {
        let link = model.link
        guard link.hasThunderbolt else { return "Not available on this Mac" }
        let interfaces = link.thunderboltBridges.isEmpty ? link.thunderboltPorts : link.thunderboltBridges
        let ifaceList = interfaces.joined(separator: ", ")
        if link.cableConnected {
            return ifaceList.isEmpty ? "Cable connected" : "\(ifaceList) · Cable connected"
        }
        if link.physicalLinkUp {
            return ifaceList.isEmpty ? "Device attached · No IP bridge yet" : "\(ifaceList) · Negotiating"
        }
        return ifaceList.isEmpty ? "Ready · No cable connected" : "\(ifaceList) · Ready"
    }

    private var localNetworkSummary: String {
        if model.problem == .localNetworkDenied || model.link.localNetworkDenied {
            return "Blocked"
        }
        return model.isListening ? "Allowed" : "Starting…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: model.connection.symbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(model.connection.tone.color)
                    .symbolRenderingMode(.hierarchical)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.connection.title)
                        .font(.headline)
                    Text(model.connection.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                diagnosticRow("This Mac", value: model.settings.deviceName)
                diagnosticRow("Thunderbolt", value: thunderboltSummary)
                diagnosticRow("Local Network", value: localNetworkSummary)
                diagnosticRow("Save Folder", value: "\(Format.abbreviatedPath(model.settings.destination)) (\(freeSpaceText))")

                HStack(alignment: .firstTextBaseline) {
                    Text("Identity")
                        .foregroundStyle(.secondary)
                        .frame(width: 96, alignment: .leading)
                    Text(model.coordinator.identity.fingerprint)
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button(copiedFingerprint ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.coordinator.identity.fingerprint, forType: .string)
                        copiedFingerprint = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedFingerprint = false
                        }
                    }
                    .controlSize(.small)
                }
            }
            .font(.callout)

            if let action = model.connection.action {
                Button(action.title) {
                    NSWorkspace.shared.open(action.url)
                }
                .controlSize(.small)
            }

            Divider()

            Text("For up to 40 Gb/s transfers, connect both Macs with a Thunderbolt 3/4/5 or USB4 data cable. Charge-only USB-C cables carry no data.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 340)
    }

    private func diagnosticRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .lineLimit(2)
                .truncationMode(.middle)
        }
    }
}

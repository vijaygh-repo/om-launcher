import SwiftUI
import AppKit
import OMLauncherCore

// MARK: - Status & Version Pills

struct InstanceStatePill: View {
    let state: EC2InstanceState

    var color: Color {
        switch state {
        case .running: return .green
        case .pending, .stopping, .shuttingDown: return .orange
        case .stopped: return .secondary
        case .terminated, .unknown: return .red
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(state.rawValue.uppercased())
                .font(.caption2.weight(.bold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.15))
        .foregroundStyle(color)
        .clipShape(Capsule())
    }
}

struct OMVersionPill: View {
    let version: String?
    let state: EC2InstanceState
    var compact: Bool = false

    var body: some View {
        if let ver = version, !ver.isEmpty {
            Text(compact ? "OM \(ver)" : "Ops Manager \(ver)")
                .font((compact ? Font.caption2 : Font.caption).weight(.semibold))
                .padding(.horizontal, compact ? 6 : 9)
                .padding(.vertical, compact ? 2 : 3)
                .background(Color.green.opacity(0.15))
                .foregroundStyle(.green)
                .clipShape(Capsule())
        } else if state == .running {
            Text(compact ? "Setup Pending" : "Bootstrap / Setup Pending")
                .font((compact ? Font.caption2 : Font.caption).weight(.medium))
                .padding(.horizontal, compact ? 6 : 9)
                .padding(.vertical, compact ? 2 : 3)
                .background(Color.orange.opacity(0.15))
                .foregroundStyle(.orange)
                .clipShape(Capsule())
        } else {
            Text(compact ? "OM —" : "Ops Manager Unprobed")
                .font(compact ? .caption2 : .caption)
                .padding(.horizontal, compact ? 6 : 9)
                .padding(.vertical, compact ? 2 : 3)
                .background(Color.secondary.opacity(0.12))
                .foregroundStyle(.secondary)
                .clipShape(Capsule())
        }
    }
}

struct KeepUntilPill: View {
    let instance: OwnedEC2Instance

    var body: some View {
        let status = instance.keepUntilStatus()
        switch status {
        case .valid(let days):
            Label("\(instance.keepUntilTagValue ?? "") (\(days)d)", systemImage: "calendar")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .expiringSoon(let days):
            Label("Expires in \(days)d", systemImage: "clock.badge.exclamationmark")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
        case .expired(let daysPast):
            Label("Expired \(daysPast)d ago", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.red)
        case .missing:
            Label("No keep_until", systemImage: "tag.slash")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
        case .invalidFormat(let raw):
            Label("Invalid date (\(raw))", systemImage: "exclamationmark.circle")
                .font(.caption2)
                .foregroundStyle(.orange)
        }
    }
}

// MARK: - Copyable Metadata Chip

@MainActor
private final class CopyFeedbackState: ObservableObject {
    @Published var didCopy: Bool = false
}

struct CopyableValueView: View {
    let label: String
    let value: String
    let copyValue: String?

    @StateObject private var ui = CopyFeedbackState()

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 5) {
                Text(value)
                    .font(.callout.weight(.medium).monospaced())
                    .textSelection(.enabled)
                    .lineLimit(1)
                if let copyValue, !copyValue.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(copyValue, forType: .string)
                        ui.didCopy = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                            ui.didCopy = false
                        }
                    } label: {
                        Image(systemName: ui.didCopy ? "checkmark.circle.fill" : "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(ui.didCopy ? .green : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy \(copyValue)")
                }
            }
        }
    }
}

// MARK: - Unified Notice Banner

struct NoticeBannerView: View {
    enum Tone {
        case info
        case warning
        case error
        case success

        var color: Color {
            switch self {
            case .info: return .blue
            case .warning: return .orange
            case .error: return .red
            case .success: return .green
            }
        }

        var icon: String {
            switch self {
            case .info: return "info.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "xmark.octagon.fill"
            case .success: return "checkmark.seal.fill"
            }
        }
    }

    let tone: Tone
    let title: String?
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: tone.icon)
                .foregroundStyle(tone.color)
                .font(.body)

            VStack(alignment: .leading, spacing: 2) {
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.callout.weight(.semibold))
                }
                Text(message)
                    .font(.caption)
                    .foregroundStyle(title == nil ? .primary : .secondary)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 8)

            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(tone.color)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tone.color.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(tone.color.opacity(0.25), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Shared Paste PEM Key Sheet

struct PastePEMKeyModalView: View {
    let keyPairName: String
    @Binding var pemText: String
    @Binding var isSaving: Bool
    let onSave: () async -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "key.radiowaves.forward.fill")
                    .foregroundStyle(.green)
                Text("Store PEM Private Key for '\(keyPairName)'")
                    .font(.headline)
            }

            Text("Paste your OpenSSH / RSA PEM private key block below. Once verified with `ssh-add`, it is saved in macOS Keychain (`WhenUnlockedThisDeviceOnly`) and cleared from memory.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextEditor(text: $pemText)
                .font(.system(.caption, design: .monospaced))
                .frame(height: 210)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))

            HStack {
                if !pemText.isEmpty {
                    Label(
                        KeyVaultService.validatePEMFormat(pemText)
                            ? "Valid PEM private key block detected"
                            : "Expected -----BEGIN ... PRIVATE KEY----- block",
                        systemImage: KeyVaultService.validatePEMFormat(pemText) ? "checkmark.circle.fill" : "exclamationmark.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(KeyVaultService.validatePEMFormat(pemText) ? .green : .orange)
                }
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                Button {
                    Task { await onSave() }
                } label: {
                    if isSaving {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Verifying...")
                        }
                    } else {
                        Text("Verify & Save to Keychain")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!KeyVaultService.validatePEMFormat(pemText) || isSaving)
            }
        }
        .padding(20)
        .frame(width: 540)
    }
}

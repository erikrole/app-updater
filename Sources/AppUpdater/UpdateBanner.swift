import SwiftUI

/// The in-layout update surface for a popover or sidebar: nothing while idle or downloading in the background,
/// one quiet row once an update is ready, and a card with highlights once it has waited (or is critical).
/// Place it where it can grow without covering anything; it animates its own height.
public struct UpdateBanner: View {
    @Bindable var prompt: UpdatePrompt
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(prompt: UpdatePrompt) {
        self.prompt = prompt
    }

    public var body: some View {
        Group {
            switch prompt.phase {
            case .none:
                EmptyView()
            case let .downloading(version, progress):
                row(symbol: nil, title: "Downloading version \(version)", caption: nil) {
                    ProgressView(value: progress ?? 0)
                        .progressViewStyle(.linear)
                        .frame(width: 64)
                        .opacity(progress == nil ? 0.4 : 1)
                }
            case let .installing(version):
                row(symbol: nil, title: "Installing version \(version)", caption: nil) {
                    ProgressView().controlSize(.small)
                }
            case let .available(version):
                row(symbol: .dot, title: "Version \(version) is available",
                    caption: prompt.holdReason ?? "Downloads, then restarts") {
                    primaryButton("Update")
                }
            case let .ready(version):
                if prompt.isEscalated {
                    card(version: version)
                } else {
                    row(symbol: .dot, title: "Version \(version) is ready",
                        caption: prompt.holdReason ?? (prompt.installsOnQuit ? "Installs when you quit" : "Restart to install")) {
                        primaryButton("Restart")
                    }
                }
            case .failed:
                row(symbol: .warning, title: "Update failed", caption: "Check your connection and try again") {
                    primaryButton("Retry")
                }
            case .upToDate:
                row(symbol: .check, title: "\(prompt.appName) is up to date", caption: nil) { EmptyView() }
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: prompt.phase)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: prompt.isEscalated)
    }

    // MARK: - Pieces

    private enum Symbol { case dot, warning, check }

    private func row(symbol: Symbol?, title: String, caption: String?,
                     @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 8) {
            if let symbol { indicator(symbol) }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.medium))
                if let caption {
                    Text(caption).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func card(version: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                indicator(.dot)
                Text("\(prompt.appName) \(version) is ready to install")
                    .font(.callout.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !prompt.highlights.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(prompt.highlights, id: \.self) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("•").foregroundStyle(.tertiary)
                            Text(line).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 14)
            }
            HStack {
                if let hold = prompt.holdReason {
                    Text(hold).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Later") { prompt.later() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                primaryButton("Restart Now")
            }
        }
        .padding(10)
        .background {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.accentColor.opacity(0.10))
                .strokeBorder(Color.accentColor.opacity(0.30), lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
    }

    private func primaryButton(_ title: String) -> some View {
        Button(title) { prompt.performPrimaryAction() }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
    }

    @ViewBuilder
    private func indicator(_ symbol: Symbol) -> some View {
        switch symbol {
        case .dot:
            Circle().fill(Color.accentColor).frame(width: 7, height: 7).accessibilityHidden(true)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
        case .check:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
        }
    }
}

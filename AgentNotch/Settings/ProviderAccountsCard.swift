import SwiftUI

struct ProviderAccountsCard<Content: View>: View {
    let id: ProviderID
    @Binding var isEnabled: Bool
    var isApproving = false
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(.black)
                    ProviderGlyph(id: id).foregroundStyle(.white).frame(width: 14, height: 14)
                }
                .frame(width: 28, height: 28)
                Text(id.displayName).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(isApproving ? "Approving…" : "Usage access")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Toggle("Allow \(id.displayName) usage access", isOn: $isEnabled)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .disabled(isApproving)
                    .help(accessExplanation)
            }
            .padding(12)
            if isEnabled {
                Divider().padding(.horizontal, 12)
                content.padding(12)
            }
        }
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var accessExplanation: String {
        switch id {
        case .claude: "Reads the Claude Code sign-in; usage requests go only to api.anthropic.com."
        case .codex: "Reads the existing ChatGPT sign-in; usage requests go only to chatgpt.com."
        case .grokBuild: "Reads the Grok CLI sign-in; usage requests go only to cli-chat-proxy.grok.com."
        case .antigravity: "Reads detected local sessions and accounts added through the Antigravity CLI."
        }
    }
}

struct LinkedProviderAccount: View {
    let id: ProviderID
    let status: ProviderStatus
    var isRefreshing = false
    var refresh: () -> Void
    @State private var showingAccountHelp = false

    private var sourceName: String {
        id == .claude ? "Claude Code" : id == .codex ? "Codex" : id.ownerTool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: status.snapshot?.account ?? "\(sourceName) account")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                    if let snapshot = status.snapshot {
                        Text("Updated \(snapshot.fetchedAt, format: .relative(presentation: .named))")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    } else {
                        Text(verbatim: statusMessage)
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if let plan = status.snapshot?.plan {
                    Text(verbatim: plan).font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Manage account…") { showingAccountHelp = true }
                    .popover(isPresented: $showingAccountHelp, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("\(id.displayName) account").font(.headline)
                            Text("Notch follows the account signed in through \(sourceName). Switch accounts there, then refresh usage here.")
                                .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                            Text("One linked account is supported. Additional sign-ins cannot be added in Notch yet.")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Done") { showingAccountHelp = false }
                        }
                        .padding(16).frame(width: 280)
                    }
                Spacer()
                Button(isRefreshing ? "Refreshing…" : "Refresh") { refresh() }
                    .disabled(isRefreshing)
            }
            .buttonStyle(.link).font(.system(size: 11))
        }
    }

    private var statusMessage: String {
        switch status {
        case .waiting: "Waiting for usage"
        case .needsAuth(let message), .failed(let message): message
        case .ready: ""
        }
    }
}

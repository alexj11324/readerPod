import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 06C · Connect AI Agents (MCP via OAuth 2.1)

struct MCPAgentSettingsView: View {
    #if DEBUG
    var debugFallbackEndpointURL: URL? = nil
    #endif
    @State private var selectedMCPClient: MCPAgentClientKind = .claudeCode
    @State private var copiedMCPEndpoint: Bool = false
    @State private var copiedMCPConfig: Bool = false

    private var mcpEndpointURL: URL? {
        if let configured = MCPAgentConfigurationBuilder.mcpEndpointURL(from: LiveServicesManager.apiBaseURL) {
            return configured
        }
        #if DEBUG
        return debugFallbackEndpointURL
        #else
        return nil
        #endif
    }

    var body: some View {
        List {
            if let mcpEndpointURL {
                let configSnippet = MCPAgentConfigurationBuilder.configurationSnippet(
                    for: selectedMCPClient,
                    endpointURL: mcpEndpointURL
                )

                Section {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        Text("MCP Endpoint")
                            .font(DesignTokens.Typography.captionSemibold)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)

                        Text(verbatim: mcpEndpointURL.absoluteString)
                            .font(DesignTokens.Typography.caption.monospaced())
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .textSelection(.enabled)

                        Button {
                            copyText(mcpEndpointURL.absoluteString) { copiedMCPEndpoint = $0 }
                        } label: {
                            Label(
                                copiedMCPEndpoint ? String(localized: "Copied Endpoint") : String(localized: "Copy Endpoint"),
                                systemImage: copiedMCPEndpoint ? "checkmark" : "doc.on.doc"
                            )
                            .font(DesignTokens.Typography.subheadlineMedium)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("settings.mcp.copyEndpoint")
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                } header: {
                    Text("Server")
                }

                Section {
                    Picker("AI Agent Client", selection: $selectedMCPClient) {
                        ForEach(MCPAgentClientKind.allCases) { client in
                            Text(verbatim: client.displayName).tag(client)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings.mcp.clientPicker")

                    Text(verbatim: configSnippet)
                        .font(DesignTokens.Typography.caption.monospaced())
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .textSelection(.enabled)
                        .padding(.vertical, DesignTokens.Spacing.xs)

                    Button {
                        copyText(configSnippet) { copiedMCPConfig = $0 }
                    } label: {
                        Label(
                            copiedMCPConfig ? String(localized: "Copied Configuration") : String(localized: "Copy Configuration"),
                            systemImage: copiedMCPConfig ? "checkmark" : "doc.on.doc"
                        )
                        .font(DesignTokens.Typography.subheadlineMedium)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("settings.mcp.copyConfig")
                } header: {
                    Text("Client Configuration")
                } footer: {
                    Text("Connect Claude Code, Cursor, or Antigravity to your ReaderPod library, highlights, and Folio Memory. Your client signs in directly with OAuth. Free includes 5 requests/day; Plus and Pro include unlimited MCP access.")
                }
            } else {
                Section {
                    ContentUnavailableView {
                        Label("MCP Unavailable", systemImage: "exclamationmark.icloud")
                    } description: {
                        Text("MCP server configuration is unavailable for this build.")
                    }
                    .listRowBackground(Color.clear)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Connect AI Agents (MCP)")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func copyText(_ value: String, setCopied: @escaping @MainActor (Bool) -> Void) {
        #if canImport(UIKit)
        UIPasteboard.general.string = value
        #endif
        ClipboardLinkPromptModifier.markInternalCopyHandled()
        setCopied(true)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            setCopied(false)
        }
    }
}

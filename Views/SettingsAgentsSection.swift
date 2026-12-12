// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Accessibility
import SwiftUI

struct SettingsAgentsSection: View {
    let settings: SettingsManager
    let mcpServer: MCPServerController?
    @State private var showingConnectSheet = false
    @State private var actionError: String?

    var body: some View {
        Group {
            YankSettingsToggle(.mcpAgents, isOn: Binding(
                get: { settings.mcpServerEnabled },
                set: { enabled in
                    actionError = nil
                    settings.setMCPServerEnabled(enabled)
                }
            ))
            if settings.mcpServerEnabled, let mcpServer {
                statusRow(mcpServer.state)
                ForEach(mcpServer.agentStore.agents) { agent in
                    agentRow(agent, isRunning: mcpServer.isAgentRunning(agent.id), server: mcpServer)
                }
                YankSettingsRow("mcp.connect", title: "Connected agents") {
                    Button("Connect an agent…") {
                        actionError = nil
                        showingConnectSheet = true
                    }
                    .disabled(mcpServer.activePort == nil)
                    .sheet(isPresented: $showingConnectSheet) {
                        MCPConnectAgentSheet(mcpServer: mcpServer)
                    }
                }
            } else if settings.mcpServerEnabled {
                note("Yank can’t connect to agents right now.", color: Color.yankDanger)
            }
            if let actionError {
                note(actionError, color: Color.yankDanger)
            }
        }
    }

    @ViewBuilder
    private func statusRow(_ state: MCPServerState) -> some View {
        switch state {
        case .stopped:
            note("Turn access off and back on to reconnect.")
        case .starting:
            note("Starting…")
        case let .listening(port):
            note("Listening on 127.0.0.1:\(port)")
        case let .failed(message):
            note(message, color: Color.yankDanger)
        }
    }

    private func agentRow(_ agent: MCPAgentRecord, isRunning: Bool, server: MCPServerController) -> some View {
        HStack(spacing: Space.lg) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                HStack(spacing: Space.sm) {
                    Text(agent.name)
                        .font(.system(size: TypeScale.body))
                        .lineLimit(1)
                    if isRunning {
                        MCPAgentActivityPulse()
                    }
                }
                Text(agentSubtitle(agent))
                    .font(.system(size: TypeScale.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Space.md)
            Button("Remove", role: .destructive) {
                do {
                    try server.removeAgent(id: agent.id)
                    actionError = nil
                } catch {
                    actionError = error.localizedDescription
                }
            }
            .accessibilityLabel("Remove \(agent.name)")
        }
        .padding(.vertical, Space.sm)
        .id("mcp.agent.\(agent.id.uuidString)")
    }

    private func agentSubtitle(_ agent: MCPAgentRecord) -> String {
        let created = agent.createdAt.formatted(date: .abbreviated, time: .shortened)
        let lastUsed: String = if let date = agent.lastUsedAt {
            "Last used \(date.formatted(date: .abbreviated, time: .shortened))"
        } else {
            "Never used"
        }
        return "Created \(created) · \(lastUsed)"
    }

    private func note(_ text: String, color: Color = .secondary) -> some View {
        Text(text)
            .font(.system(size: TypeScale.control))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.lg)
            .padding(.bottom, Space.md)
    }
}

private struct MCPAgentActivityPulse: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle()
                    .fill(AppTheme.active.color.opacity(pulsing ? 0 : 0.45))
                    .frame(width: 8, height: 8)
                    .scaleEffect(pulsing ? 2.0 : 1.0)
            }
            Circle()
                .fill(AppTheme.active.color)
                .frame(width: 6, height: 6)
        }
        .frame(width: 14, height: 14)
        .accessibilityLabel("Running")
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 0.9).repeatForever(autoreverses: false)) {
                pulsing = true
            }
        }
    }
}

private struct MCPConnectAgentSheet: View {
    let mcpServer: MCPServerController
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var name = ""
    @State private var connection: MCPAgentConnection?
    @State private var errorMessage: String?
    @State private var copiedTarget: CopyTarget?

    private enum CopyTarget {
        case claude, json
    }

    @State private var connectionPort: UInt16?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            Text(connection == nil ? "Connect an agent" : connection?.agent.name ?? "Agent connected")
                .font(.system(size: TypeScale.input, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            if let connection, let connectionPort {
                createdBody(connection, port: connectionPort)
            } else {
                nameForm
            }
        }
        .padding(Space.xxxl)
        .frame(width: 520)
        .onAppear {
            nameFocused = true
            AccessibilityNotification.ScreenChanged().post()
        }
        .onDisappear {
            connection = nil
            name = ""
            errorMessage = nil
        }
    }

    private var nameForm: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: Space.md) {
            TextField("Agent name", text: $name, prompt: Text("Claude Code"))
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onSubmit {
                    if !trimmed.isEmpty { createAgent() }
                }
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: TypeScale.control))
                    .foregroundStyle(Color.yankDanger)
            }
            HStack(spacing: Space.md) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create Token", action: createAgent)
                    .buttonStyle(YankButtonStyle(role: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
    }

    private func createdBody(_ connection: MCPAgentConnection, port: UInt16) -> some View {
        let command = connection.claudeCodeCommand(port: port)
        let configJSON = connection.clientConfigJSON(port: port)
        return VStack(alignment: .leading, spacing: Space.lg) {
            Text("Shown once. Yank stores only a SHA-256 hash of this token in Keychain.")
                .font(.system(size: TypeScale.control))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            snippetBlock(
                title: "Claude Code",
                value: command,
                copied: copiedTarget == .claude
            ) {
                copy(command, target: .claude)
            }

            snippetBlock(
                title: "Other MCP clients (JSON)",
                value: configJSON,
                copied: copiedTarget == .json
            ) {
                copy(configJSON, target: .json)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: TypeScale.control))
                    .foregroundStyle(Color.yankDanger)
            }

            HStack {
                Spacer()
                Button("Done") {
                    self.connection = nil
                    dismiss()
                }
                .buttonStyle(YankButtonStyle(role: .primary))
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func snippetBlock(
        title: String,
        value: String,
        copied: Bool,
        onCopy: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                Text(title)
                    .font(.system(size: TypeScale.caption, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(copied ? "Copied" : "Copy", action: onCopy)
                    .controlSize(.small)
            }
            ScrollView(.horizontal) {
                Text(value)
                    .font(.system(size: TypeScale.control, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(Space.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color.yankRaised, in: RoundedRectangle(cornerRadius: Radius.sm))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.sm)
                    .strokeBorder(Color.yankHairline, lineWidth: Hairline.width)
                    .allowsHitTesting(false)
            }
        }
    }

    private func createAgent() {
        guard let port = mcpServer.activePort else {
            errorMessage = "Yank isn’t ready to connect. Try again when it’s running."
            return
        }
        do {
            connectionPort = port
            connection = try mcpServer.agentStore.createAgent(named: name)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func copy(_ text: String, target: CopyTarget) {
        if MCPTokenPasteboard.copy(text) {
            copiedTarget = target
            errorMessage = nil
        } else {
            errorMessage = "Could not copy to the clipboard."
        }
    }
}

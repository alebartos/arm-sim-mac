import SwiftUI

/// View ▸ Claude Assistant, docked on the right of the main window: chat with Claude Code about the open project and debug session.
struct ClaudePanel: View {
    @ObservedObject var assistant = ClaudeAssistant.shared
    @LocalState private var message = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("CLAUDE").font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)
                Spacer()
                Button { WindowLayout.shared.showClaude = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Close")
            }
            .padding(.horizontal, 8).frame(height: 24)
            .background(UVColors.chrome)
            .overlay(Rectangle().frame(height: 1).foregroundColor(UVColors.border), alignment: .bottom)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if assistant.transcript.isEmpty {
                            Text("Ask Claude about your code, a build error or the program state in a debug session. "
                                 + "ARM Sim runs Claude Code with your own Claude account; it asks you here before it edits a file or runs a command.")
                                .foregroundColor(.secondary)
                        }
                        ForEach(assistant.transcript) { entry in row(entry).id(entry.id) }
                        if assistant.isBusy {
                            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Claude is working…").foregroundColor(.secondary) }
                                .id("busy")
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: assistant.transcript.count) { _ in
                    withAnimation { proxy.scrollTo(assistant.transcript.last?.id, anchor: .bottom) }
                }
            }
            Divider()
            HStack(alignment: .bottom, spacing: 6) {
                TextField("Message Claude", text: $message, axis: .vertical)
                    .lineLimit(1...6)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(send)
                if assistant.isBusy {
                    Button("Stop") { assistant.interrupt() }
                } else {
                    Button("Send", action: send).keyboardShortcut(.return, modifiers: .command)
                        .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Button { assistant.newConversation() } label: { Image(systemName: "square.and.pencil") }
                    .help("New conversation")
            }
            .padding(8)
        }
        .font(.system(size: 12))
        .background(Color.white)
    }

    private func send() {
        assistant.send(message)
        message = ""
    }

    @ViewBuilder private func row(_ entry: ClaudeAssistant.Entry) -> some View {
        switch entry.kind {
        case .user:
            Text(entry.text).textSelection(.enabled)
                .padding(8).background(Color.accentColor.opacity(0.12)).cornerRadius(6)
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            Text((try? AttributedString(markdown: entry.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                 ?? AttributedString(entry.text))
                .textSelection(.enabled)
        case .tool:
            Label(entry.text, systemImage: "wrench.and.screwdriver").font(.system(size: 11)).foregroundColor(.secondary).lineLimit(2)
        case .info:
            Text(entry.text).font(.system(size: 11)).foregroundColor(.secondary)
        case .error:
            Text(entry.text).foregroundColor(.red).textSelection(.enabled)
        }
    }
}

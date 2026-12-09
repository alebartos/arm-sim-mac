import AppKit
import Foundation
import Network

/// Claude assistant, as the Claude Code extension of VS Code: ARM Sim runs the user's own `claude` CLI
/// (their subscription, no API key) and gives it the IDE state through a local MCP server.
/// Claude Code asks ARM Sim before each tool that needs permission (`--permission-prompt-tool`).
final class ClaudeAssistant: ObservableObject {
    static let shared = ClaudeAssistant()

    struct Entry: Identifiable {
        enum Kind { case user, assistant, tool, info, error }
        let id = UUID()
        let kind: Kind
        var text: String
    }

    @Published private(set) var transcript: [Entry] = []
    @Published private(set) var isBusy = false

    private var process: Process?
    private var input: FileHandle?
    private var sessionID: String?
    private var lineBuffer = Data()
    private let server = MCPServer()

    // MARK: Conversation

    func send(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isBusy else { return }
        transcript.append(Entry(kind: .user, text: text))
        do {
            if process == nil { try start() }
            let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
            var line = try JSONSerialization.data(withJSONObject: message)
            line.append(0x0A)
            try input?.write(contentsOf: line)
            isBusy = true
        } catch {
            transcript.append(Entry(kind: .error, text: "Cannot start Claude Code: \(error.localizedDescription)"))
            stopProcess()
        }
    }

    /// Stop the answer under way; the next message continues the same conversation.
    func interrupt() {
        stopProcess()
        transcript.append(Entry(kind: .info, text: "Stopped."))
    }

    func newConversation() {
        stopProcess()
        sessionID = nil
        transcript = []
    }

    private func stopProcess() {
        process?.terminationHandler = nil
        process?.terminate()
        process = nil
        input = nil
        isBusy = false
        lineBuffer = Data()
    }

    // MARK: Claude Code process

    /// `claude` from the login shell's PATH (apps started from Finder don't get ~/.local/bin).
    static func claudeExecutable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return URL(fileURLWithPath: found) }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-lc", "command -v claude"]
        let pipe = Pipe()
        shell.standardOutput = pipe
        shell.standardError = FileHandle.nullDevice
        guard (try? shell.run()) != nil else { return nil }
        shell.waitUntilExit()
        let path = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    private func start() throws {
        guard let claude = Self.claudeExecutable() else {
            throw NSError(domain: "ARMSim", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "the claude command was not found. Install Claude Code (https://claude.com/claude-code) and log in once with `claude` in Terminal."])
        }
        let port = try server.start()
        let config: [String: Any] = ["mcpServers": ["armsim": [
            "type": "http", "url": "http://127.0.0.1:\(port)/mcp",
            "headers": ["Authorization": "Bearer \(server.token)"],
        ]]]
        let configJSON = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
        var arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                         "--mcp-config", configJSON,
                         "--permission-prompt-tool", "mcp__armsim__approve",
                         "--append-system-prompt", Self.systemPrompt]
        if let sessionID { arguments += ["--resume", sessionID] }

        let p = Process()
        p.executableURL = claude
        p.arguments = arguments
        p.currentDirectoryURL = Workspace.shared.projectDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { self?.receive(data) }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in _ = handle.availableData }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self, self.process === proc else { return }
                self.process = nil
                self.input = nil
                if self.isBusy {
                    self.isBusy = false
                    self.transcript.append(Entry(kind: .error, text: "Claude Code ended (status \(proc.terminationStatus))."))
                }
            }
        }
        try p.run()
        process = p
        input = stdin.fileHandleForWriting
    }

    static let systemPrompt = """
        You are running inside ARM Sim, a macOS IDE and simulator for ARM Cortex-M (Keil µVision-like, LPC1768 / LandTiger \
        board, used in a university course on computer architecture). The working directory is the open project. \
        Use the armsim MCP tools to see the IDE: the open project and editor file, the build output, and in a debug \
        session the registers, memory, peripheral registers and the µVision command window. Prefer reading the real \
        state over guessing. Explain in the language the user writes in; the user is often a student, so teach, \
        don't just hand over solutions.
        """

    // MARK: stream-json output

    private func receive(_ data: Data) {
        lineBuffer.append(data)
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer[lineBuffer.startIndex..<newline]
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(object)
        }
    }

    private func handle(_ event: [String: Any]) {
        if let id = event["session_id"] as? String { sessionID = id }
        switch event["type"] as? String {
        case "assistant":
            let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for block in content {
                switch block["type"] as? String {
                case "text":
                    if let text = block["text"] as? String, !text.isEmpty { transcript.append(Entry(kind: .assistant, text: text)) }
                case "tool_use":
                    let name = (block["name"] as? String ?? "tool").replacingOccurrences(of: "mcp__armsim__", with: "")
                    transcript.append(Entry(kind: .tool, text: name + Self.summary(block["input"])))
                default:
                    break
                }
            }
        case "result":
            isBusy = false
            if event["is_error"] as? Bool == true {
                transcript.append(Entry(kind: .error, text: event["result"] as? String ?? "Claude Code reported an error."))
            }
        default:
            break
        }
    }

    /// Short form of a tool's input for the transcript (file path or command).
    private static func summary(_ input: Any?) -> String {
        guard let input = input as? [String: Any] else { return "" }
        for key in ["file_path", "command", "pattern", "address", "expression", "url"] {
            if let value = input[key] { return " · \(String(describing: value).prefix(120))" }
        }
        return ""
    }
}

// MARK: - Local MCP server (Streamable HTTP, JSON responses only)

/// Minimal MCP server on 127.0.0.1 with a random bearer token: tools that read ARM Sim's state, plus the
/// permission prompt Claude Code calls before editing files or running commands.
final class MCPServer {
    let token = UUID().uuidString
    private var listener: NWListener?
    private var port: UInt16?
    private let queue = DispatchQueue(label: "armsim.mcp")

    func start() throws -> UInt16 {
        if let port { return port }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        guard let value = listener.port?.rawValue else { throw NSError(domain: "ARMSim", code: 2, userInfo: [NSLocalizedDescriptionKey: "MCP server did not start"]) }
        self.listener = listener
        port = value
        return value
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                let response = self.respond(request)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            } else if complete || error != nil || buffer.count > 8 << 20 {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    struct Request { let method: String; let headers: [String: String]; let body: Data }

    /// A complete HTTP request in `data` (headers + Content-Length body), or nil if more bytes are needed.
    static func parse(_ data: Data) -> Request? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        guard let first = head.first else { return nil }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = end.upperBound
        guard data.count - bodyStart >= length else { return nil }
        return Request(method: String(first.split(separator: " ").first ?? ""), headers: headers,
                       body: data[bodyStart..<bodyStart + length])
    }

    private static func http(_ status: String, json: Any? = nil) -> Data {
        let body = json.flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data()
        var head = "HTTP/1.1 \(status)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        if json != nil { head += "Content-Type: application/json\r\n" }
        return Data((head + "\r\n").utf8) + body
    }

    private func respond(_ request: Request) -> Data {
        guard request.headers["authorization"] == "Bearer \(token)" else { return Self.http("401 Unauthorized") }
        guard request.method == "POST" else { return Self.http("405 Method Not Allowed") }
        guard let message = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let method = message["method"] as? String else { return Self.http("400 Bad Request") }
        guard let id = message["id"] else { return Self.http("202 Accepted") } // notification
        let params = message["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            result = ["protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                      "capabilities": ["tools": [:]],
                      "serverInfo": ["name": "armsim", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"]]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": ClaudeTools.definitions]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let (text, isError) = ClaudeTools.call(name, arguments)
            result = ["content": [["type": "text", "text": text]], "isError": isError]
        default:
            return Self.http("200 OK", json: ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
        return Self.http("200 OK", json: ["jsonrpc": "2.0", "id": id, "result": result])
    }
}

// MARK: - Tools

enum ClaudeTools {
    private static func object(_ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required]
    }

    static let definitions: [[String: Any]] = [
        ["name": "ide_state",
         "description": "ARM Sim state: project, device, target, edit/debug mode, open editor files, active file and cursor line, breakpoints, and in a debug session the stop location.",
         "inputSchema": object()],
        ["name": "build_output",
         "description": "The Build Output window of the last build (compiler and assembler errors and warnings, program size).",
         "inputSchema": object()],
        ["name": "registers",
         "description": "Core registers in the debug session: R0-R15, xPSR, MSP, PSP, PRIMASK, BASEPRI, FAULTMASK, CONTROL, cycles, fault status, SysTick, and the FPU registers on a Cortex-M4F.",
         "inputSchema": object()],
        ["name": "read_memory",
         "description": "Read memory in the debug session (RAM, flash, or peripheral registers read without side effects). Returns hex words.",
         "inputSchema": object(["address": ["type": "string", "description": "Start address, e.g. 0x10000000 or 0x2009C054"],
                                "length": ["type": "integer", "description": "Bytes to read (max 1024), default 64"]],
                               required: ["address"])],
        ["name": "debug_command",
         "description": "Run a µVision command-window command or expression in the debug session (e.g. `PORT2`, `AIN5 = 1.6`, `msTicks`, `R0`) and return the command window output. Does not run or step the program.",
         "inputSchema": object(["expression": ["type": "string"]], required: ["expression"])],
        ["name": "approve",
         "description": "Permission prompt used by Claude Code inside ARM Sim. Do not call it yourself.",
         "inputSchema": object(["tool_name": ["type": "string"], "input": ["type": "object"], "tool_use_id": ["type": "string"]],
                               required: ["tool_name", "input"])],
    ]

    /// Runs on the MCP queue; IDE state is read on the main thread.
    static func call(_ name: String, _ arguments: [String: Any]) -> (String, Bool) {
        if name == "approve" { return (approve(arguments), false) }
        return DispatchQueue.main.sync {
            let ws = Workspace.shared
            let d = ws.debugger
            switch name {
            case "ide_state": return (ideState(ws), false)
            case "build_output":
                return (ws.buildLog.isEmpty ? "No build yet." : ws.buildLog.map(\.text).joined(separator: "\n"), false)
            case "registers":
                guard ws.mode == .debug else { return ("No debug session. Start one with Debug > Start/Stop Debug Session.", true) }
                if d.isRunning { return ("The program is running; stop it to read the registers.", true) }
                return (registers(d.snapshot), false)
            case "read_memory":
                guard ws.mode == .debug, !d.isRunning else { return ("Needs a debug session with the program stopped.", true) }
                let text = String(describing: arguments["address"] ?? "")
                let t = text.lowercased().trimmingCharacters(in: .whitespaces)
                guard let address = t.hasPrefix("0x") ? UInt32(t.dropFirst(2), radix: 16) : UInt32(t) else {
                    return ("Bad address: \(text)", true)
                }
                let length = min(max((arguments["length"] as? Int) ?? 64, 4), 1024)
                return (memory(d, address & ~3, length), false)
            case "debug_command":
                guard ws.mode == .debug, !d.isRunning else { return ("Needs a debug session with the program stopped.", true) }
                let expression = arguments["expression"] as? String ?? ""
                let before = d.commandLog.count
                d.execute(command: expression, workspace: ws)
                let output = d.commandLog.dropFirst(before).joined(separator: "\n")
                return (output.isEmpty ? "(no output)" : output, false)
            default:
                return ("Unknown tool \(name)", true)
            }
        }
    }

    private static func ideState(_ ws: Workspace) -> String {
        var lines: [String] = []
        if let project = ws.project, let url = ws.projectURL {
            let o = project.options
            lines.append("Project: \(url.path)")
            lines.append("Device: \(o.device)\(o.packID.map { " (pack \($0))" } ?? ""), target: \(ws.uvTargets[safe: ws.uvTargetIndex] ?? project.targetName)")
            lines.append("Files: " + project.groups.map { "\($0.name)[\($0.files.joined(separator: ", "))]" }.joined(separator: " "))
        } else {
            lines.append("No project open.")
        }
        lines.append("Mode: \(ws.mode == .debug ? "debug session" : "edit")\(ws.debugger.isRunning ? " (program running)" : "")")
        lines.append("Open files: " + ws.documents.map(\.path).joined(separator: ", "))
        if let doc = ws.activeDocument {
            lines.append("Active file: \(doc.path), cursor line \(ws.cursorLine)\(doc.isDirty ? " (unsaved changes)" : "")")
        }
        if !ws.breakpoints.isEmpty {
            lines.append("Breakpoints: " + ws.breakpoints.map { "\(($0.path as NSString).lastPathComponent):\($0.line)" }.sorted().joined(separator: ", "))
        }
        if ws.mode == .debug, let location = ws.debugger.currentLocation {
            lines.append("Stopped at: \(location.path):\(location.line), PC 0x\(String(ws.debugger.snapshot.r[15], radix: 16, uppercase: true))")
        }
        if let last = ws.debugger.commandLog.last(where: { $0.hasPrefix("***") }) { lines.append("Last debugger message: \(last)") }
        return lines.joined(separator: "\n")
    }

    private static func hex(_ v: UInt32) -> String { String(format: "0x%08X", v) }

    private static func registers(_ s: CPUSnapshot) -> String {
        var lines = (0..<16).map { n in "\(["R13 (SP)", "R14 (LR)", "R15 (PC)"][safe: n - 13] ?? "R\(n)") = \(hex(s.r[n]))" }
        lines += ["xPSR = \(hex(s.xpsr)) (IPSR \(s.ipsr))", "MSP = \(hex(s.msp))", "PSP = \(hex(s.psp))",
                  "PRIMASK = \(s.primask ? 1 : 0), FAULTMASK = \(s.faultmask ? 1 : 0), BASEPRI = \(hex(s.basepri)), CONTROL = \(hex(s.control))",
                  "Cycles = \(s.cycles), instructions = \(s.instructions)\(s.sleeping ? ", sleeping (WFI/WFE)" : "")",
                  "CFSR = \(hex(s.cfsr)), HFSR = \(hex(s.hfsr)), BFAR = \(hex(s.bfar))",
                  "SysTick CTRL = \(hex(s.sysTickCSR)), LOAD = \(hex(s.sysTickReload)), VAL = \(hex(s.sysTickCurrent))"]
        if s.hasFPU {
            lines += (0..<32).map { "S\($0) = \(hex(s.fp[$0])) (\(Float(bitPattern: s.fp[$0])))" }
            lines.append("FPSCR = \(hex(s.fpscr))")
        }
        let pending = s.nvic.filter { $0.enabled || $0.pending || $0.active }
        if !pending.isEmpty {
            lines.append("NVIC: " + pending.map { "exc \($0.number)\($0.enabled ? " enabled" : "")\($0.pending ? " pending" : "")\($0.active ? " active" : "") prio \($0.priority)" }.joined(separator: "; "))
        }
        return lines.joined(separator: "\n")
    }

    private static func memory(_ d: DebugController, _ address: UInt32, _ length: Int) -> String {
        stride(from: 0, to: length, by: 16).map { offset in
            let start = address &+ UInt32(offset)
            let words = stride(from: 0, to: min(16, length - offset), by: 4).map { i -> String in
                let a = start &+ UInt32(i)
                let bytes = d.readMemory(a, count: 4)
                if bytes.allSatisfy({ $0 != nil }) {
                    return hex(bytes.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element!) << (8 * $1.offset) })
                }
                return hex(d.readRegister(a)) // peripheral register, read without side effects
            }
            return "\(hex(start)): " + words.joined(separator: " ")
        }.joined(separator: "\n")
    }

    /// `--permission-prompt-tool`: ask the user in ARM Sim, as Claude Code asks in a terminal.
    private static func approve(_ arguments: [String: Any]) -> String {
        let tool = arguments["tool_name"] as? String ?? "a tool"
        let input = arguments["input"] as? [String: Any] ?? [:]
        let details = (try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        let allowed = DispatchQueue.main.sync { () -> Bool in
            let alert = NSAlert()
            alert.messageText = "Claude wants to use \(tool)"
            alert.informativeText = String(details.prefix(1500))
            alert.addButton(withTitle: "Allow")
            alert.addButton(withTitle: "Deny")
            return alert.runModal() == .alertFirstButtonReturn
        }
        let decision: [String: Any] = allowed ? ["behavior": "allow", "updatedInput": input]
                                              : ["behavior": "deny", "message": "The user denied this in ARM Sim."]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: decision)) ?? Data(), as: UTF8.self)
    }
}

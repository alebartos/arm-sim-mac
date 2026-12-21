import AppKit
import ARMCore
import SceneKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct ARMSimApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // No Dictation / Emoji items in the Edit menu (µVision's Edit menu ends with Configuration…).
        UserDefaults.standard.register(defaults: ["NSDisabledDictationMenuItem": true, "NSDisabledCharacterPaletteMenuItem": true])
    }

    var body: some Scene {
        Window("ARM Sim", id: "main") {
            MainWindow()
                .frame(minWidth: 900, minHeight: 600)
        }
        .defaultSize(width: 1360, height: 860)
        .commands { AppCommands() }

        Window("Nested Vectored Interrupt Controller (NVIC)", id: "nvic") { NVICWindow() }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
        Window("System Tick Timer (SysTick)", id: "systick") { SysTickWindow() }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
        Window("Fault Reports", id: "faults") { FaultReportsWindow() }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
            .windowResizability(.contentSize)
        Window("Pin Connect Block", id: "pinconnect") { PinConnectWindow() }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
            .windowResizability(.contentSize)
        WindowGroup("GPIO Fast Interface", id: "gpio", for: Int.self) { $port in GPIOWindow(port: port ?? 2) }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
            .windowResizability(.contentSize)
        WindowGroup("Timer", id: "timer", for: Int.self) { $index in TimerWindow(index: index ?? 0) }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
            .windowResizability(.contentSize)
        WindowGroup("UART", id: "uart", for: Int.self) { $index in
            UARTWindow(index: index ?? 0).navigationTitle(UARTWindow.title(index ?? 0))
        }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
            .windowResizability(.contentSize)
        Window("Repetitive Interrupt Timer", id: "rit") { RITWindow() }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
            .windowResizability(.contentSize)
        Window("A/D Converter", id: "adc") { ADCWindow() }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
            .windowResizability(.contentSize)
        Window("LandTiger Board", id: "landtiger") { LandTigerWindow() }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
        Window("Code Coverage", id: "coverage") { CodeCoverageWindow() }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
        Window("System Viewer", id: "systemviewer") { SystemViewerView() }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
        Window("Pack Installer", id: "packs") { PackInstallerView() }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
        Window("Toolbox", id: "toolbox") { ToolboxWindow() }
            .commandsRemoved()   // µVision lists only the editor documents in the Window menu
            .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched with `swift run` (no .app bundle).
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        ShortcutKeys.install()
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--shot"), i + 2 < args.count {
            SmokeTest.screenshot(project: URL(fileURLWithPath: args[i + 1]), output: URL(fileURLWithPath: args[i + 2]),
                                 debug: args.contains("--debug"))
        } else if ProcessInfo.processInfo.environment["ARMSIM_UPDATE_SELFTEST"] != nil {
            Task { await Updater.shared.selfTest() }
        } else if let i = args.firstIndex(of: "--smoke-import"), i + 1 < args.count {
            SmokeTest.importAndDebug(URL(fileURLWithPath: args[i + 1]))
        } else if let i = args.firstIndex(of: "--smoke"), i + 1 < args.count {
            SmokeTest.run(folder: URL(fileURLWithPath: args[i + 1]))
        } else {
            if EditorSettings.shared.config.openMostRecentProject { Workspace.shared.reopenLastProject() }
            StarPrompt.showAtFirstLaunchIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { Updater.shared.checkAtLaunch() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        Workspace.shared.saveAll()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first { Actions.open(url) }
    }
}

/// Function keys F1...F12 as SwiftUI key equivalents.
func functionKey(_ n: Int) -> KeyEquivalent {
    KeyEquivalent(Character(UnicodeScalar(0xF703 + n)!))
}

// MARK: - Open / save panels

enum Actions {
    private static var ws: Workspace { Workspace.shared }
    private static let projectType = UTType(filenameExtension: ProjectFile.fileExtension) ?? .json
    private static let uvisionType = UTType(filenameExtension: "uvprojx") ?? .xml

    static func open(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext == ProjectFile.fileExtension || ext == "uvprojx" {
            ws.open(projectURL: url)
        } else {
            ws.openDocument(url)
        }
    }

    /// File ▸ Save As…: writes the active file under a new name and continues editing that file.
    static func saveAs() {
        guard let document = ws.activeDocument else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = document.url.lastPathComponent
        panel.directoryURL = document.url.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try document.text.write(to: url, atomically: true, encoding: .utf8)
            ws.closeDocument(document.id)
            ws.openDocument(url)
        } catch {
            NSAlert.show("Cannot save \(url.lastPathComponent)", error.localizedDescription)
        }
    }

    static func newProject() {
        let panel = NSSavePanel()
        panel.title = "Create New Project"
        panel.nameFieldStringValue = "Project1"
        panel.message = "A folder with this name will be created for the project."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        ws.pendingNewProject = url
    }

    static func openProject(uvision: Bool = false) {
        let panel = NSOpenPanel()
        panel.title = uvision ? "Import µVision Project" : "Open Project"
        panel.allowedContentTypes = uvision ? [uvisionType] : [projectType, uvisionType]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        ws.open(projectURL: url)
    }

    static func openFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.directoryURL = ws.projectDirectory
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach(open)
    }

    static func newFile() {
        if let group = ws.project?.groups.last {
            addNewItem(to: group.id)
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Text1.c"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        FileManager.default.createFile(atPath: url.path, contents: Data())
        ws.openDocument(url)
    }

    static func addNewItem(to group: UUID) {
        let panel = NSSavePanel()
        panel.title = "Add New Item to Group"
        panel.directoryURL = ws.projectDirectory
        panel.nameFieldStringValue = "file.c"
        panel.message = "C File (.c), Header File (.h) or Asm File (.s)"
        guard panel.runModal() == .OK, let url = panel.url, let dir = ws.projectDirectory else { return }
        let relative = url.path.hasPrefix(dir.path + "/") ? String(url.path.dropFirst(dir.path.count + 1)) : url.path
        ws.newFile(named: relative, inGroup: group)
    }

    static func addExistingFiles(to group: UUID) {
        let panel = NSOpenPanel()
        panel.title = "Add Files to Group"
        panel.allowsMultipleSelection = true
        panel.directoryURL = ws.projectDirectory
        guard panel.runModal() == .OK else { return }
        ws.addFiles(panel.urls, toGroup: group)
    }
}


/// `ARMSimIDE --smoke <folder>`: end-to-end check of new project -> build -> debug -> run -> step.
enum SmokeTest {
    static func run(folder: URL) {
        let ws = Workspace.shared
        let d = ws.debugger
        func say(_ text: String) { FileHandle.standardError.write(Data(("[smoke] " + text + "\n").utf8)) }
        func after(_ seconds: Double, _ body: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: body)
        }
        try? FileManager.default.removeItem(at: folder)
        NSApp.windows.first { $0.isVisible }?.setContentSize(NSSize(width: 1360, height: 860))
        let env = ProcessInfo.processInfo.environment
        ws.newProject(at: folder.appendingPathComponent("Demo"), device: .builtIn(DeviceInfo.named(env["ARMSIM_SMOKE_DEVICE"] ?? "ARMCM3")))
        say("project: \(ws.projectURL?.path ?? "nil")")
        if env["ARMSIM_SMOKE_FPU"] != nil { ws.project?.options.useFPU = true }
        if let main = env["ARMSIM_SMOKE_MAIN"], let dir = ws.projectDirectory {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("main.c"))
            try? FileManager.default.copyItem(at: URL(fileURLWithPath: main), to: dir.appendingPathComponent("main.c"))
        }
        // ARMSIM_SMOKE_GDB=<host:port>: debug through that GDB server (e.g. QEMU -S -gdb tcp::1234), image written
        // with memory packets.
        if let server = env["ARMSIM_SMOKE_GDB"], let colon = server.lastIndex(of: ":"), let port = Int(server[server.index(after: colon)...]) {
            GDBServerSettings(enabled: true, host: String(server[..<colon]), port: port,
                              load: env["ARMSIM_SMOKE_GDB_LOAD"].flatMap(GDBServerSettings.Load.init(rawValue:)) ?? .memory).save(projectPath: ws.projectURL?.path)
        }
        ws.toggleDebugSession()
        after(4) {
            say("build log:\n" + ws.buildLog.map(\.text).joined(separator: "\n"))
            say("mode: \(ws.mode), pc line: \(d.currentLocation.map { "\(($0.path as NSString).lastPathComponent):\($0.line)" } ?? "none")")
            d.stepOver()
            after(0.5) {
                say("after step over: \(d.currentLocation.map { "line \($0.line)" } ?? "none")")
                d.run()
                after(1.5) {
                    d.stop()
                    after(0.5) {
                        say("printf output:\n" + d.printfOutput)
                        say(String(format: "cycles=%llu pc=0x%08X", d.snapshot.cycles, d.snapshot.r[15]))
                        let sn = d.snapshot
                        say(String(format: "peripherals: SysTick CSR 0x%X LOAD 0x%X VAL 0x%X, CFSR 0x%X HFSR 0x%X BFAR 0x%X", sn.sysTickCSR,
                                   sn.sysTickReload, sn.sysTickCurrent, sn.cfsr, sn.hfsr, sn.bfar)
                            + ", NVIC \(sn.nvic.count) entries, enabled \(sn.nvic.filter(\.enabled).map(\.number)), pending \(sn.nvic.filter(\.pending).map(\.number))"
                            + ", priorities \(sn.nvic.filter { $0.priority != 0 }.map { "\($0.number):\($0.priority)" })"
                            + ", GPIO dir \(sn.gpioDirection.map { String($0, radix: 16) }) pins \(sn.gpioPins.map { String($0, radix: 16) })"
                            + ", LPC17xx windows \(d.hasLPC17xxRegisters)")
                        say("watch msTicks = \(d.evaluate("msTicks")?.text ?? "nil")")
                        if let dwarf = ws.lastProduct?.dwarf {
                            let pc = d.snapshot.r[15]
                            let locals = dwarf.locals(at: pc).map { v in
                                "\(v.name)=\(dwarf.value(of: v, registers: d.snapshot.r, read: { d.readMemory($0, count: $1) }).valueText)"
                            }
                            say("dwarf function: \(dwarf.function(containing: pc)?.name ?? "-"), locals: \(locals)")
                        }
                        say("command log:\n" + d.commandLog.joined(separator: "\n"))
                        if let window = NSApp.windows.first(where: { $0.isVisible }), let view = window.contentView,
                           let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: rep)
                            let png = rep.representation(using: .png, properties: [:])
                            try? png?.write(to: folder.appendingPathComponent("screenshot.png"))
                            say("screenshot: \(folder.appendingPathComponent("screenshot.png").path)")
                        }
                        NSApp.terminate(nil)
                    }
                }
            }
        }
    }
}

extension SmokeTest {
    /// `ARMSimIDE --smoke-import <project.uvprojx>`: import -> build -> debug -> single steps.
    static func importAndDebug(_ url: URL) {
        let ws = Workspace.shared
        let d = ws.debugger
        func say(_ text: String) { FileHandle.standardError.write(Data(("[smoke] " + text + "\n").utf8)) }
        NSApp.windows.first { $0.isVisible }?.setContentSize(NSSize(width: 1360, height: 860))
        ws.open(projectURL: url)
        say("targets: \(ws.uvTargets), active \(ws.uvTargetIndex)")
        say("imported: \(ws.project.map { "\($0.name), device \($0.options.device), groups \($0.groups.map(\.name)), files \($0.groups.flatMap(\.files))" } ?? "nil")")
        let useKeil = ProcessInfo.processInfo.environment["ARMSIM_SMOKE_KEIL"] != nil
        if let pot = ProcessInfo.processInfo.environment["ARMSIM_SMOKE_POT"].flatMap(Double.init) { d.potentiometer = pot }
        if let list = ProcessInfo.processInfo.environment["ARMSIM_SMOKE_JUMPERS"] { d.jumpers = LandTiger3D.jumperStates(list) }
        say("keil image: \(ws.keilImageURL?.path ?? "none")")
        say("uvoptx: \(ws.breakpoints.count) breakpoints \(ws.breakpoints.map { "\(($0.path as NSString).lastPathComponent):\($0.line)" }.sorted()), watch \(d.watchExpressions), memory \(UserDefaults.standard.string(forKey: "memoryAddress") ?? "-"), run to main \(ws.project?.options.runToMain ?? false), ini \(ws.project?.options.debugIniFile ?? "-")")
        say("uvoptx disabled: \(ws.disabledBreakpoints.map { "\(($0.path as NSString).lastPathComponent):\($0.line)" }.sorted())")
        // ARMSIM_SMOKE_DISABLEBP=1: disable every breakpoint and write the .uvoptx (EnabledFlag round trip).
        if ProcessInfo.processInfo.environment["ARMSIM_SMOKE_DISABLEBP"] != nil {
            ws.disableAllBreakpoints()
            ws.saveUVOptions()
            say("uvoptx saved with \(ws.disabledBreakpoints.count) disabled breakpoints")
            exit(0)
        }
        // ARMSIM_SMOKE_GROUPS=1: edit groups and files (two "New Group", rename the first project group, add and
        // remove files), save, reopen the .uvprojx and print what it holds.
        if ProcessInfo.processInfo.environment["ARMSIM_SMOKE_GROUPS"] != nil, let project = ws.project, let first = project.groups.first,
           let dir = ws.projectDirectory {
            ws.addGroup()
            ws.addGroup()
            ws.addGroup()   // three: the second save already sees two nodes named "New Group"
            ws.renameGroup(first.id, to: first.name + "_renamed")
            if let added = ws.project?.groups.last {
                ws.addFiles([dir.appendingPathComponent("extra.c")], toGroup: added.id)
                ws.renameGroup(added.id, to: "Extra")
            }
            if let second = ws.project?.groups.dropFirst().first, let file = second.files.first {
                ws.removeFile(file, fromGroup: second.id)
            }
            let expected = ws.project.map { $0.groups.map { "\($0.name)\($0.files.map { ($0 as NSString).lastPathComponent })" } } ?? []
            ws.open(projectURL: url)
            let reloaded = ws.project.map { $0.groups.map { "\($0.name)\($0.files.map { ($0 as NSString).lastPathComponent })" } } ?? []
            say("groups expected: \(expected)")
            say("groups reloaded: \(reloaded)")
            say(expected == reloaded ? "groups round trip OK" : "groups round trip MISMATCH")
            exit(0)
        }
        if ProcessInfo.processInfo.environment["ARMSIM_SMOKE_NOBP"] != nil { ws.removeAllBreakpoints() }
        if let ini = ProcessInfo.processInfo.environment["ARMSIM_SMOKE_INI"] { ws.project?.options.debugIniFile = ini }
        if useKeil { ws.startDebugWithKeilImage() } else { ws.toggleDebugSession() }
        var steps = 0
        var waits = 0
        var claudeAsked = false
        func stepLoop() {
            if d.isRunning {
                // A step that never ends (e.g. "B ." stepping onto itself): stop it like the user would.
                waits += 1
                if waits > 20 { d.stop(); waits = 0 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: stepLoop)
                return
            }
            waits = 0
            let loc = d.currentLocation.map { "\(($0.path as NSString).lastPathComponent):\($0.line)" } ?? "-"
            say(String(format: "PC=0x%08X R0=0x%08X SP=0x%08X IPSR=%d  %@", d.snapshot.r[15], d.snapshot.r[0], d.snapshot.r[13], d.snapshot.ipsr, loc))
            steps += 1
            if steps == 17, let seconds = ProcessInfo.processInfo.environment["ARMSIM_SMOKE_RUN"].flatMap(Double.init) {
                // Free run, then stop and report where the program is (e.g. the main loop).
                steps += 1
                if let joy = ProcessInfo.processInfo.environment["ARMSIM_SMOKE_JOY"],
                   let direction = LPC17xx.Joystick.allCases.first(where: { "\($0)" == joy }) {
                    d.setJoystick(direction, pressed: true)
                }
                for command in (ProcessInfo.processInfo.environment["ARMSIM_SMOKE_CMD"] ?? "").components(separatedBy: ";;") {
                    d.execute(command: String(command), workspace: ws)
                }
                d.run()
                // ARMSIM_SMOKE_RESET=<s>: press RST while running; the program must restart and keep running.
                if let at = ProcessInfo.processInfo.environment["ARMSIM_SMOKE_RESET"].flatMap(Double.init) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + at) {
                        say("reset while running (running: \(d.isRunning), cycles \(d.snapshot.cycles))")
                        d.reset()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { say("after reset: running \(d.isRunning), cycles \(d.snapshot.cycles)") }
                    }
                }
                // Touch script "x,y;x,y;...": each point held 0.4 s, then released 0.4 s.
                let touches = (ProcessInfo.processInfo.environment["ARMSIM_SMOKE_TOUCH"] ?? "").split(separator: ";")
                    .compactMap { pair -> (x: Int, y: Int)? in
                        let v = pair.split(separator: ",").compactMap { Int($0) }
                        return v.count == 2 ? (v[0], v[1]) : nil
                    }
                let env = ProcessInfo.processInfo.environment
                let start = env["ARMSIM_SMOKE_TOUCH_START"].flatMap(Double.init) ?? 0.5
                let hold = env["ARMSIM_SMOKE_TOUCH_HOLD"].flatMap(Double.init) ?? 0.4
                let gap = env["ARMSIM_SMOKE_TOUCH_GAP"].flatMap(Double.init) ?? hold
                // ARMSIM_SMOKE_KEY="index,start,hold;...": press board keys INT0/KEY1/KEY2 for `hold` wall-clock seconds.
                for press in (env["ARMSIM_SMOKE_KEY"] ?? "").split(separator: ";") {
                    let key = press.split(separator: ",").compactMap { Double($0) }
                    guard key.count == 3 else { continue }
                    DispatchQueue.main.asyncAfter(deadline: .now() + key[1]) {
                        d.setButton(Int(key[0]), pressed: true)
                        // Scheduled from here: the timer leeway grows with the delay and would swallow a short press.
                        DispatchQueue.main.asyncAfter(deadline: .now() + key[2]) { d.setButton(Int(key[0]), pressed: false) }
                    }
                }
                for (i, p) in touches.enumerated() {
                    let at = start + Double(i) * (hold + gap)
                    DispatchQueue.main.asyncAfter(deadline: .now() + at) { d.setTouch(p) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + at + hold) { d.setTouch(nil) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                    d.stop()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: stepLoop)
                }
                return
            }
            // ARMSIM_SMOKE_CLAUDE=<question>: ask the Claude assistant in the stopped debug session, print the transcript.
            if steps > 16, let question = ProcessInfo.processInfo.environment["ARMSIM_SMOKE_CLAUDE"], !claudeAsked {
                claudeAsked = true
                let assistant = ClaudeAssistant.shared
                assistant.send(question)
                func wait() {
                    if assistant.isBusy { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: wait); return }
                    for entry in assistant.transcript { say("claude \(entry.kind): \(entry.text)") }
                    stepLoop()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: wait)
                return
            }
            if steps > 16 {
                say("build log:\n" + ws.buildLog.map(\.text).joined(separator: "\n"))
                say("pack: \(ws.project?.options.packID ?? "none"), svd: \(ws.project?.options.svdPath ?? "none")")
                say("system viewer: \(SystemViewerState.shared.svd.map { "\($0.name), \($0.peripherals.count) peripherals" } ?? "no SVD")")
                say("debugger log: \(d.commandLog.suffix(3))")
                if ProcessInfo.processInfo.environment["ARMSIM_SMOKE_INI"] != nil || ProcessInfo.processInfo.environment["ARMSIM_SMOKE_CMD"] != nil {
                    say("command window:\n" + d.commandLog.suffix(60).joined(separator: "\n"))
                    say("toolbox: \(d.toolboxButtons.map(\.label))")
                }
                if let lpc = d.lpc {
                    for name in (ProcessInfo.processInfo.environment["ARMSIM_SMOKE_DUMP"] ?? "").split(separator: ",") {
                        if let sym = ws.lastProduct?.image.symbol(named: String(name)) {
                            let bytes = d.readMemory(sym.address, count: Int(min(max(sym.size, 4), 64)))
                            say("\(name) @0x\(String(sym.address, radix: 16)): " + bytes.map { $0.map { String(format: "%02X", $0) } ?? "??" }.joined(separator: " "))
                        }
                    }
                    // ARMSIM_SMOKE_EVAL="a;b": values of these expressions after the run.
                    for e in (ProcessInfo.processInfo.environment["ARMSIM_SMOKE_EVAL"] ?? "").split(separator: ";") {
                        say("\(e) = \(d.evaluate(String(e))?.text ?? "nil")")
                    }
                    say("CAN frames: \(lpc.canBus.log.count), last: \(lpc.canBus.log.last.map { "CAN\($0.controller) id \($0.frame.id) A=\(String($0.frame.dataA, radix: 16))" } ?? "-")")
                    say(String(format: "RIT ctrl 0x%X cmp 0x%X cnt 0x%X mask 0x%X; T0 tc 0x%X", lpc.rit.controlRegister, lpc.rit.compare,
                               lpc.rit.counter, lpc.rit.compareMask, lpc.timers[0].counter))
                }
                say("lpc models: \(d.lpc != nil), executed addresses: \(d.executedAddresses.count)")
                if let lpc = d.lpc {
                    say(String(format: "P2 out 0x%02X dir 0x%02X, DAC %d, ADC AD0.5 input 0x%03X, P1 in 0x%08X, P2 in 0x%08X, %llu cycles", lpc.gpio.output[2] & 0xFF,
                               lpc.gpio.direction[2] & 0xFF, lpc.dac.value, lpc.adc.inputs[5], lpc.gpio.input[1], lpc.gpio.input[2], d.snapshot.cycles))
                }
                if let frame = d.lcdFrame, let image = LCDImage.make(frame) {
                    let rep = NSBitmapImageRep(cgImage: image)
                    try? rep.representation(using: .png, properties: [:])?.write(to: url.deletingLastPathComponent().appendingPathComponent("lcd.png"))
                    say("lcd: \(Set(frame).count) colors")
                }
                if let window = NSApp.windows.first(where: { $0.isVisible }), let view = window.contentView,
                   let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: url.deletingLastPathComponent().appendingPathComponent("screenshot.png"))
                }
                if let spec = ProcessInfo.processInfo.environment["ARMSIM_SMOKE_TOGGLE"],
                   let colon = spec.lastIndex(of: ":"), let line = Int(spec[spec.index(after: colon)...]),
                   let dir = ws.projectDirectory {
                    // Toggle a breakpoint and add a watch, then close: exercises the .uvoptx write-back.
                    ws.toggleBreakpoint(path: canonicalPath(dir.appendingPathComponent(String(spec[..<colon])).path), line: line)
                    d.watchExpressions.append("SystemCoreClock")
                    ws.closeProject()
                }
                NSApp.terminate(nil)
                return
            }
            d.stepInto()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: stepLoop)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: stepLoop)
    }
}

struct CodeCoverageMenuItem: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View { Button("Code Coverage…") { openWindow(id: "coverage") } }
}

struct PackInstallerMenuItem: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View { Button("Manage ▸ Pack Installer…") { openWindow(id: "packs") } }
}

extension SmokeTest {
    /// `ARMSimIDE --shot <project.uvprojx> <out.png> [--debug]`: opens the project (and a debug session),
    /// then saves an image of the whole main window, title bar and toolbar included, for UI comparison.
    /// `ARMSIM_SHOT_SIZE=WxH` sets the window size (default 1920x1040, like µVision maximized on 1080p).
    static func screenshot(project: URL, output: URL, debug: Bool) {
        let ws = Workspace.shared
        let size = (ProcessInfo.processInfo.environment["ARMSIM_SHOT_SIZE"] ?? "1920x1040").split(separator: "x").compactMap { Double($0) }
        if let window = NSApp.windows.first(where: { $0.isVisible }), size.count == 2 {
            window.setFrame(NSRect(x: 0, y: 0, width: size[0], height: size[1]), display: true)
        }
        ws.open(projectURL: project)
        // ARMSIM_IMPORT_LANDTIGER=<emulator .rar / .zip / folder>: import the 3D board models first.
        if let source = ProcessInfo.processInfo.environment["ARMSIM_IMPORT_LANDTIGER"] {
            do {
                try LandTiger3D.importModels(from: URL(fileURLWithPath: source))
                FileHandle.standardError.write(Data("[shot] LandTiger 3D models imported: \(LandTiger3D.isInstalled)\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("[shot] LandTiger 3D import failed: \(error)\n".utf8))
            }
        }
        // ARMSIM_SHOT_OPEN=relative/file.c[,other.s]: editor tabs to open (µVision reopens them from .uvguix).
        for file in (ProcessInfo.processInfo.environment["ARMSIM_SHOT_OPEN"] ?? "").split(separator: ",") {
            if let dir = ws.projectDirectory { ws.openDocument(dir.appendingPathComponent(String(file))) }
        }
        if debug { ws.toggleDebugSession() }
        // ARMSIM_SHOT_OUTLINE=collapse: Edit ▸ Outlining ▸ Collapse All Definitions in the active editor.
        if ProcessInfo.processInfo.environment["ARMSIM_SHOT_OUTLINE"] == "collapse" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { (EditorCommands.textView as? EditorTextView)?.setAllFolds(true) }
        }
        // ARMSIM_SHOT_CARET=<line>:<column>: put the caret there in the active editor.
        if let caret = ProcessInfo.processInfo.environment["ARMSIM_SHOT_CARET"]?.split(separator: ":").compactMap({ Int($0) }), caret.count == 2 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let view = EditorCommands.textView else { return }
                let text = view.string as NSString
                var start = 0
                for _ in 1..<max(caret[0], 1) { start = NSMaxRange(text.lineRange(for: NSRange(location: start, length: 0))) }
                view.setSelectedRange(NSRange(location: min(start + caret[1] - 1, text.length), length: 0))
                view.scrollRangeToVisible(view.selectedRange())
            }
        }
        // ARMSIM_SHOT_OPTIONS=<tab>: capture the Options for Target dialog on that tab instead.
        let optionsTab = ProcessInfo.processInfo.environment["ARMSIM_SHOT_OPTIONS"].flatMap(Int.init)
        if let optionsTab {
            OptionsDialog.requestedTab = optionsTab
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { ws.showOptions = true }
        }
        // ARMSIM_SHOT_CONFIG=<tab>: capture Edit ▸ Configuration on that tab.
        let configTab = ProcessInfo.processInfo.environment["ARMSIM_SHOT_CONFIG"].flatMap(Int.init)
        if let configTab {
            ConfigurationDialog.requestedTab = configTab
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { ws.showConfiguration = true }
        }
        // ARMSIM_SHOT_FIND=<tab 0-2>: capture the Replace / Find / Find in Files dialog.
        let findTab = ProcessInfo.processInfo.environment["ARMSIM_SHOT_FIND"].flatMap(Int.init)
        if let findTab {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { FindInFiles.shared.openDialog(tab: findTab) }
        }
        // ARMSIM_SHOT_WIZARD=1: show the Configuration Wizard tab of the open file (ARMSIM_SHOT_OPEN).
        if ProcessInfo.processInfo.environment["ARMSIM_SHOT_WIZARD"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { EditorArea.wizardRequested = true; ws.objectWillChange.send() }
        }
        // ARMSIM_SHOT_MANAGE=1: capture Project ▸ Manage ▸ Project Items.
        let manageSheet = ProcessInfo.processInfo.environment["ARMSIM_SHOT_MANAGE"] != nil
        if manageSheet {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { ws.showManageItems = true }
        }
        // ARMSIM_SHOT_BREAKPOINTS=1: capture Debug ▸ Breakpoints (with --debug).
        let breakpointsSheet = ProcessInfo.processInfo.environment["ARMSIM_SHOT_BREAKPOINTS"] != nil
        if breakpointsSheet {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                if ws.breakpoints.isEmpty, let d = ws.activeDocument { ws.toggleBreakpoint(path: d.path, line: 40) }
                ws.showBreakpoints = true
            }
        }
        // ARMSIM_SHOT_LA=<signal>: open the Logic Analyzer tab with that signal (with --debug).
        if let signal = ProcessInfo.processInfo.environment["ARMSIM_SHOT_LA"] {
            // Before ARMSIM_SHOT_STEPS (4.5 s), so the steps are recorded.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) {
                LogicAnalyzer.shared.addSignal(signal)
                WindowLayout.shared.openLogicAnalyzer()
            }
        }
        if ProcessInfo.processInfo.environment["ARMSIM_SHOT_CLAUDE"] != nil { WindowLayout.shared.showClaude = true }
        // ARMSIM_SHOT_MEMORY=<address>: Memory 1 address.
        if let address = ProcessInfo.processInfo.environment["ARMSIM_SHOT_MEMORY"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { UserDefaults.standard.set(address, forKey: "memoryAddress") }
        }
        // ARMSIM_SHOT_STEPS=<n> (with --debug): n x Step Over (F10) before the capture.
        if let steps = ProcessInfo.processInfo.environment["ARMSIM_SHOT_STEPS"].flatMap(Int.init) {
            for i in 0..<steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.5 + Double(i) * 0.4) { ws.debugger.stepOver() }
            }
        }
        // ARMSIM_SHOT_SHORTCUTS=1 (with --debug; =control: no change, F10 steps): Debug:Step Over moved to ⌃⌥J; synthetic ⌃⌥J must step, F10 must not.
        if ProcessInfo.processInfo.environment["ARMSIM_SHOT_SHORTCUTS"] != nil {
            func say(_ s: String) { FileHandle.standardError.write(Data("[shot] \(s)\n".utf8)) }
            var savedShortcuts: [String: String] = [:]
            func press(_ chars: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) {
                guard let window = NSApp.windows.first(where: { $0.isVisible }),
                      let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                               windowNumber: window.windowNumber, context: nil, characters: chars,
                                               charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { return }
                NSApp.postEvent(e, atStart: false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
                _ = ShortcutKeys.commands()   // records the built-in keys
                savedShortcuts = EditorSettings.shared.config.shortcuts
                if ProcessInfo.processInfo.environment["ARMSIM_SHOT_SHORTCUTS"] != "control" {
                    EditorSettings.shared.config.shortcuts["Debug:Step Over"] = "⌃⌥J"
                }
                ShortcutKeys.relabel()
                say("start line \(ws.debugger.currentLocation?.line ?? 0)")
                press("\u{F70D}", 109, [.function])   // F10: built-in key, now unassigned
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.2) {
                say("after F10 line \(ws.debugger.currentLocation?.line ?? 0)")
                press("j", 38, [.control, .option])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                say("after ⌃⌥J line \(ws.debugger.currentLocation?.line ?? 0)")
                let item = ShortcutKeys.commands().first { $0.name == "Debug:Step Over" }
                say("Step Over shown as \(item?.key ?? "?"), F10 owner \(ShortcutKeys.command(withKey: "F10") ?? "none")")
                EditorSettings.shared.config.shortcuts = savedShortcuts
            }
        }
        // ARMSIM_SHOT_TABS=<left>,<bottom right>: select those dock tabs (e.g. 2,1 = Symbols + Watch 1).
        if let tabs = ProcessInfo.processInfo.environment["ARMSIM_SHOT_TABS"]?.split(separator: ",").compactMap({ Int($0) }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + (debug ? 5.5 : 2)) {
                if let left = tabs.first { WindowLayout.shared.leftTab = left }
                if tabs.count > 1 { WindowLayout.shared.bottomRightTab = tabs[1] }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (debug ? 6.5 : 2.5)) {
            // ARMSIM_SHOT_VIEW=gpio<n>|timer<n>: render that peripheral window instead of the main window.
            // ARMSIM_SHOT_VIEW=landtiger3d (with --debug): the LandTiger window on its 3D tab while the program runs,
            // captured from the SCNView after 4 s.
            if ProcessInfo.processInfo.environment["ARMSIM_SHOT_VIEW"] == "landtiger3d" {
                UserDefaults.standard.set(true, forKey: "landTiger3D")
                let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1000, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
                window.contentView = NSHostingView(rootView: LandTigerWindow())
                window.orderFront(nil)
                ws.removeAllBreakpoints()
                ws.debugger.run()
                // Turn the potentiometer meanwhile (the loudspeaker template plays when it changes).
                for (i, value) in [0.2, 0.5, 0.8, 0.35, 0.9].enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5 + Double(i) * 0.7) { ws.debugger.setPotentiometer(value) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    func find(_ v: NSView) -> LandTigerSCNView? { (v as? LandTigerSCNView) ?? v.subviews.lazy.compactMap(find).first }
                    if let view = window.contentView.flatMap(find) {
                        let image = view.snapshot()
                        if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                            try? rep.representation(using: .png, properties: [:])?.write(to: output)
                        }
                        FileHandle.standardError.write(Data("[shot] landtiger3d \(output.path) running \(ws.debugger.isRunning)\n".utf8))
                    } else {
                        FileHandle.standardError.write(Data("[shot] no 3D view (models imported: \(LandTiger3D.isInstalled))\n".utf8))
                    }
                    exit(0)
                }
                return
            }
            // ARMSIM_SHOT_VIEW=board3d: the 3D LandTiger with test LEDs (0xA5) and a test TFT image, plus the
            // controls found under the projected buttons / joystick / TFT.
            if ProcessInfo.processInfo.environment["ARMSIM_SHOT_VIEW"] == "board3d" {
                func say(_ s: String) { FileHandle.standardError.write(Data("[shot] \(s)\n".utf8)) }
                guard let board = LandTigerScene() else { say("no 3D models"); exit(1) }
                let (w, h) = (LandTigerLCD.width, LandTigerLCD.height)
                var frame = [UInt16](repeating: 0x001F, count: w * h)                 // blue
                for y in 0..<40 { for x in 0..<60 { frame[y * w + x] = 0xF800 } }     // red: top-left corner
                for y in (h - 20)..<h { for x in 0..<w { frame[y * w + x] = 0x07E0 } } // green: bottom rows
                board.update(pins: 0xA5, direction: 0xFF, frame: frame, buttons: [1], joystick: [LPC17xx.Joystick.up.rawValue],
                             potentiometer: 0.9, dac: 100)
                let jumpers = LandTiger3D.jumperStates(ProcessInfo.processInfo.environment["ARMSIM_SHOT_JUMPERS"])
                board.update(pins: 0xA5, direction: 0xFF, frame: frame, buttons: [1], joystick: [LPC17xx.Joystick.up.rawValue],
                             potentiometer: 0.9, dac: 600, jumpers: jumpers)   // the DAC changed: speaker rings on
                say("jumpers \(jumpers.sorted { $0.key.count == $1.key.count ? $0.key < $1.key : $0.key.count < $1.key.count }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
                let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
                renderer.scene = board.scene
                renderer.pointOfView = board.camera
                let size = CGSize(width: 1400, height: 1000)
                let image = renderer.snapshot(atTime: 0.45, with: size, antialiasingMode: .multisampling4X)
                if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                    try? rep.representation(using: .png, properties: [:])?.write(to: output)
                }
                say("layout leds \(board.layout.leds.count) buttons \(board.layout.buttons.count) joystick \(board.layout.joystick) pot \(board.layout.potentiometer)")
                // Picking: project points to the view and hit test them as a click would.
                var probes: [(String, SIMD3<Float>)] = board.layout.buttons.enumerated().map { ("button \($0.offset)", $0.element) }
                let j = board.layout.joystick
                probes += [("joystick center", j), ("joystick up", j + SIMD3(0, 0, -0.012)), ("joystick right", j + SIMD3(0.012, 0, 0)),
                           ("potentiometer", board.layout.potentiometer), ("tft near top-left", SIMD3(-0.12, 0.06, -0.17)),
                           ("tft center", SIMD3(-0.009, 0.06, 0.006))]
                probes += LandTiger3D.jumpers.map { j in ("jumper \(j.name)", SIMD3(j.pins[0].x, LandTiger3D.jumperPinTop, j.pins[0].y)) }
                renderer.pointOfView = board.camera
                for (name, p) in probes {
                    let projected = renderer.projectPoint(SCNVector3(p.x, p.y, p.z))
                    let hits = renderer.hitTest(CGPoint(x: projected.x, y: projected.y), options: [.searchMode: SCNHitTestSearchMode.closest.rawValue])
                    say("\(name): \(hits.first.flatMap { board.control(at: $0) }.map { "\($0)" } ?? "-")")
                }
                exit(0)
            }
            if let name = ProcessInfo.processInfo.environment["ARMSIM_SHOT_VIEW"] {
                let index = Int(name.filter(\.isNumber)) ?? 0
                let view: AnyView
                switch name {
                case "nvic": view = AnyView(NVICWindow())
                case "systick": view = AnyView(SysTickWindow())
                case "faults": view = AnyView(FaultReportsWindow())
                case "pinconnect": view = AnyView(PinConnectWindow())
                case "toolbox": view = AnyView(ToolboxWindow())
                case "lasetup": view = AnyView(LogicAnalyzerSetup(analyzer: LogicAnalyzer.shared))
                case "packs": view = AnyView(PackInstallerView().frame(width: 1280, height: 720))
                case "rit": view = AnyView(RITWindow())
                case "adc": view = AnyView(ADCWindow())
                case "uart0", "uart1", "uart2", "uart3": view = AnyView(UARTWindow(index: index))
                default: view = name.hasPrefix("timer") ? AnyView(TimerWindow(index: index)) : AnyView(GPIOWindow(port: index))
                }
                let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: output)
                    FileHandle.standardError.write(Data("[shot] \(output.path)\n".utf8))
                }
                exit(0)
            }
            if optionsTab != nil || breakpointsSheet || manageSheet || configTab != nil || findTab != nil, let sheet = NSApp.windows.first(where: { $0.sheetParent != nil && $0.isVisible }),
               let view = sheet.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: output)
                FileHandle.standardError.write(Data("[shot] \(output.path)\n".utf8))
                exit(0)   // NSApp.terminate is refused while a sheet is open
            }
            if ProcessInfo.processInfo.environment["ARMSIM_SHOT_MENUS"] != nil, let menu = NSApp.mainMenu {
                func dump(_ menu: NSMenu, _ depth: Int) {
                    for item in menu.items {
                        let title = item.isSeparatorItem ? "----" : item.title + (item.isEnabled ? "" : "  (disabled)")
                        FileHandle.standardError.write(Data(("[menu] " + String(repeating: "  ", count: depth) + title + "\n").utf8))
                        if let sub = item.submenu, depth < 2 {
                            sub.delegate?.menuNeedsUpdate?(sub)   // SwiftUI refreshes items when a menu opens
                            dump(sub, depth + 1)
                        }
                    }
                }
                dump(menu, 0)
            }
            if ProcessInfo.processInfo.environment["ARMSIM_SHOT_DWARF"] != nil, let dwarf = ws.lastProduct?.dwarf {
                let pc = ws.debugger.snapshot.r[15]
                for f in dwarf.functions where f.contains(pc) || f.name == "main" || f.name == "init_timer" {
                    FileHandle.standardError.write(Data(String(format: "[shot] fn %@ 0x%X-0x%X vars %@\n", f.name, f.low, f.high,
                                                               f.variables.map(\.name).joined(separator: ",")).utf8))
                }
            }
            // ARMSIM_SHOT_TYPE=<text>: type it at the caret, then log the completion list and the parameter tip
            // (the tip is also saved next to the output as <name>-tip.png).
            if let typed = ProcessInfo.processInfo.environment["ARMSIM_SHOT_TYPE"],
               let view = (EditorCommands.textView ?? EditorCommands.lastEditor) as? EditorTextView {
                NSApp.activate(ignoringOtherApps: true)
                view.window?.makeKeyAndOrderFront(nil)
                view.window?.makeFirstResponder(view)
                // The debugger moves the caret to the PC: place it again (ARMSIM_SHOT_CARET).
                if let at = ProcessInfo.processInfo.environment["ARMSIM_SHOT_CARET"]?.split(separator: ":").compactMap({ Int($0) }), at.count == 2 {
                    let text = view.string as NSString
                    var start = 0
                    for _ in 1..<max(at[0], 1) { start = NSMaxRange(text.lineRange(for: NSRange(location: start, length: 0))) }
                    view.setSelectedRange(NSRange(location: min(start + at[1] - 1, text.length), length: 0))
                }
                let original = view.string
                let caret = view.selectedRange()
                // ARMSIM_SHOT_FILLUP=1: ENTER/TAB as fill-up character for this run (not saved).
                let fillUp = EditorSettings.shared.config.completionFillUp
                if ProcessInfo.processInfo.environment["ARMSIM_SHOT_FILLUP"] != nil { EditorSettings.shared.config.completionFillUp = true }
                defer { EditorSettings.shared.config.completionFillUp = fillUp }
                for ch in typed { view.insertText(String(ch), replacementRange: view.selectedRange()) }
                // The typed text is never saved: the document is restored after logging.
                defer {
                    view.hideParameterTip()
                    view.string = original
                    view.setSelectedRange(caret)
                    view.undoManager?.removeAllActions()
                    if let doc = ws.activeDocument { doc.text = original; doc.isDirty = false }
                }
                var selected = 0
                let words = view.completions(forPartialWordRange: view.rangeForUserCompletion, indexOfSelectedItem: &selected) ?? []
                FileHandle.standardError.write(Data("[shot] completions (\(words.count)): \(words.prefix(40).joined(separator: " "))\n".utf8))
                FileHandle.standardError.write(Data("[shot] tip: \(view.parameterTipText ?? "-")\n".utf8))
                // ARMSIM_SHOT_TYPE_AFTER=<text>: once the completion list is open, press these keys (real key events;
                // "\n" = Return) and log the caret line.
                if let after = ProcessInfo.processInfo.environment["ARMSIM_SHOT_TYPE_AFTER"], let window = view.window {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.8))
                    for ch in after.replacingOccurrences(of: "\\n", with: "\r") {
                        let chars = String(ch)
                        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window.windowNumber, context: nil, characters: chars,
                                                    charactersIgnoringModifiers: chars, isARepeat: false, keyCode: ch == "\r" ? 36 : ch == " " ? 49 : 0) {
                            NSApp.sendEvent(e)   // RunLoop.run does not dequeue posted events
                        }
                        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                    }
                    let text = view.string as NSString
                    let line = text.lineRange(for: NSRange(location: max(view.selectedRange().location - 1, 0), length: 0))
                    FileHandle.standardError.write(Data("[shot] line after keys: \(text.substring(with: line).debugDescription)\n".utf8))
                }
                if view.parameterTipText != nil, let tip = view.window?.childWindows?.first(where: { $0 is ParameterTipWindow }),
                   let content = tip.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                    content.cacheDisplay(in: content.bounds, to: rep)
                    let url = output.deletingPathExtension().appendingPathExtension("tip.png")
                    try? rep.representation(using: .png, properties: [:])?.write(to: url)
                }
            }
            // ARMSIM_SHOT_TIPS=1: log the AppKit tool tips of the main window (toolbar buttons).
            if ProcessInfo.processInfo.environment["ARMSIM_SHOT_TIPS"] != nil, let root = NSApp.windows.first(where: { $0.isVisible })?.contentView {
                var tips: [String] = []
                func walk(_ v: NSView) { if let t = v.toolTip { tips.append(t) }; v.subviews.forEach(walk) }
                walk(root)
                FileHandle.standardError.write(Data("[shot] tooltips (\(tips.count)): \(tips.joined(separator: " | "))\n".utf8))
            }
            // With ARMSIM_SHOT_LA: the recorded changes with the writing instruction and its source line.
            if ProcessInfo.processInfo.environment["ARMSIM_SHOT_LA"] != nil {
                for t in LogicAnalyzer.shared.traces {
                    let changes = zip(t.cycles, t.pcs).map { c, pc -> String in
                        let line = ws.lastProduct?.debugInfo.lineByAddress[pc].map { "\(($0.path as NSString).lastPathComponent):\($0.line)" } ?? "?"
                        return String(format: "cycle %llu pc 0x%08X (%@)", c, pc, line)
                    }
                    FileHandle.standardError.write(Data("[shot] LA \(t.config.expression): \(changes)\n".utf8))
                }
            }
            if ProcessInfo.processInfo.environment["ARMSIM_SHOT_STEPS"] != nil, let doc = ws.activeDocument {
                let executed = Set(ws.debugger.executedAddresses.compactMap { a -> Int? in
                    guard let l = ws.lastProduct?.debugInfo.lineByAddress[a], l.path == doc.path else { return nil }
                    return l.line
                }).sorted()
                FileHandle.standardError.write(Data("[shot] pc line \(ws.debugger.currentLocation?.line ?? 0), doc \(doc.path), executed addrs \(ws.debugger.executedAddresses.count), executed lines \(executed)\n".utf8))
            }
            if let tv = EditorCommands.lastEditor, let sv = tv.enclosingScrollView {
                FileHandle.standardError.write(Data("[shot] clip \(sv.contentView.frame) bounds \(sv.contentView.bounds) tv \(tv.frame) inset \(tv.textContainerInset) origin \(tv.textContainerOrigin) ruler \(sv.verticalRulerView?.frame ?? .zero)\n".utf8))
            }
            if let window = NSApp.windows.first(where: { $0.isVisible }),
               let frameView = window.contentView?.superview,
               let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
                frameView.cacheDisplay(in: frameView.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: output)
                FileHandle.standardError.write(Data("[shot] \(output.path)\n".utf8))
            }
            NSApp.terminate(nil)
        }
    }
}

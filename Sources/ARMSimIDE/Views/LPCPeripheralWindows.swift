import ARMCore
import SwiftUI

/// Register fields and bit check boxes of one LPC17xx peripheral, for the Peripherals windows
/// (laid out as µVision's dialogs, see KeilScreens/peripherals).
struct PeripheralRegisters {
    let base: UInt32
    let debugger: DebugController

    func reg(_ offset: UInt32) -> UInt32 { debugger.readRegister(base + offset) }
    func write(_ offset: UInt32, _ value: UInt32) { debugger.writeMemory(base + offset, size: 4, value: value) }

    func field(_ title: String, _ offset: UInt32, digits: Int = 8, width: CGFloat = 80) -> some View {
        HStack(spacing: 4) {
            Text(title + ":").fixedSize()
            HexField(value: reg(offset), digits: digits) { write(offset, $0) }.frame(width: width)
        }
    }

    /// A value the dialog shows but does not let you edit.
    func readOnly(_ title: String, _ text: String, width: CGFloat = 80) -> some View {
        HStack(spacing: 4) {
            Text(title + ":").fixedSize()
            Text(text).padding(.horizontal, 3).frame(width: width, height: 19, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                .overlay(Rectangle().stroke(Color.gray.opacity(0.5), lineWidth: 1))
                .foregroundColor(.secondary)
        }
    }

    /// Check box bound to bit `n` (`clearOnWrite`: written with 1 to clear; `readOnly`: status only).
    func bit(_ title: String, _ offset: UInt32, _ n: Int, clearOnWrite: Bool = false, readOnly: Bool = false) -> some View {
        let value = reg(offset)
        let mask = UInt32(1) << UInt32(n)
        return Toggle(title, isOn: Binding(get: { value & mask != 0 },
                                           set: { _ in write(offset, clearOnWrite ? mask : value ^ mask) }))
            .disabled(readOnly)
            .fixedSize()
    }

    /// Picker over a bit field: `options[i]` is shown for field value `i`.
    func picker(_ title: String, _ offset: UInt32, shift: UInt32, bits: UInt32, _ options: [String], width: CGFloat = 80) -> some View {
        let value = reg(offset)
        let mask: UInt32 = ((1 << bits) - 1) << shift
        let selection = Binding<Int>(get: { Int((value & mask) >> shift) },
                                     set: { (new: Int) in
                                         let field: UInt32 = (UInt32(new) << shift) & mask
                                         write(offset, (value & ~mask) | field)
                                     })
        return HStack(spacing: 4) {
            if !title.isEmpty { Text(title + ":").fixedSize() }
            Picker("", selection: selection) {
                ForEach(Array(options.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
            }
            .labelsHidden().frame(width: width)
        }
    }

    /// Peripheral clock in Hz (CCLK / PCLKSEL divider).
    func pclk(_ clock: LPCPeripheralClock) -> Double {
        debugger.clockHz / Double(debugger.lpc?.systemControl.divider(clock) ?? 4)
    }
}

/// Wraps a peripheral window body like the Timer window: unavailable without LPC17xx registers, frozen while running.
private struct PeripheralWindowFrame<Content: View>: View {
    @ObservedObject var debugger = Workspace.shared.debugger
    let name: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        let _ = debugger.revision
        VStack(alignment: .leading, spacing: 6) {
            if !debugger.hasLPC17xxRegisters {
                Text("\(name) simulation is available for LPC17xx devices in a debug session.").foregroundColor(.secondary)
            } else {
                content()
            }
        }
        .font(.system(size: 11))
        .disabled(debugger.isRunning)
        .padding(10)
        .fixedSize()
    }
}

// MARK: - Repetitive Interrupt Timer

struct RITWindow: View {
    @ObservedObject var debugger = Workspace.shared.debugger

    var body: some View {
        let r = PeripheralRegisters(base: 0x400B_0000, debugger: debugger)
        PeripheralWindowFrame(name: "RIT") {
            GroupBox("Control Register") {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        r.field("RICTRL", 0x08, digits: 2, width: 40)
                        r.bit("RITENCLR", 0x08, 1)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        r.bit("RITEN", 0x08, 3)
                        r.bit("RITENBR", 0x08, 2)
                        r.bit("RITINT", 0x08, 0, clearOnWrite: true)
                    }
                }
                .padding(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox("Compare and Mask Registers") {
                VStack(alignment: .trailing, spacing: 3) { r.field("RICOMPVAL", 0x00); r.field("RIMASK", 0x04) }
                    .padding(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox("Counter Register") {
                r.field("RICOUNTER", 0x0C).padding(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox("Clock") {
                HStack(spacing: 4) { r.readOnly("RITCLK", String(format: "%.6f", r.pclk(.rit) / 1e6)); Text("MHz") }
                    .padding(2).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - A/D Converter

struct ADCWindow: View {
    @ObservedObject var debugger = Workspace.shared.debugger

    private func result(_ value: UInt32) -> String { String(format: "0x%04X", (value >> 4) & 0xFFF) }

    var body: some View {
        let r = PeripheralRegisters(base: 0x4003_4000, debugger: debugger)
        let adcr = r.reg(0x00)
        let gdr = r.reg(0x04)
        PeripheralWindowFrame(name: "A/D Converter") {
            GroupBox("A/D Control") {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .trailing, spacing: 4) {
                        r.field("ADCR", 0x00)
                        r.picker("START", 0x00, shift: 24, bits: 3,
                                 ["None", "Now", "EINT0", "CAP0.1", "MAT0.1", "MAT0.3", "MAT1.0", "MAT1.1"])
                    }
                    VStack(alignment: .trailing, spacing: 4) {
                        HexField(value: adcr & 0xFF, digits: 2) { r.write(0x00, (adcr & ~0xFF) | ($0 & 0xFF)) }
                            .frame(width: 40).labeled("SEL")
                        HexField(value: (adcr >> 8) & 0xFF, digits: 2) { r.write(0x00, (adcr & ~0xFF00) | (($0 & 0xFF) << 8)) }
                            .frame(width: 40).labeled("CLKDIV")
                        r.readOnly("A/D Clock", String(Int(r.pclk(.adc) / Double(((adcr >> 8) & 0xFF) + 1))))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        r.bit("PDN", 0x00, 21)
                        HStack { r.bit("BURST", 0x00, 16); r.bit("EDGE", 0x00, 27) }
                    }
                }
                .padding(2)
            }
            GroupBox("A/D Global Data & Status") {
                Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 3) {
                    GridRow {
                        r.field("ADGDR", 0x04)
                        r.readOnly("RESULT", result(gdr), width: 56)
                        HStack { r.bit("DONE", 0x04, 31, readOnly: true); r.bit("OVERUN", 0x04, 30, readOnly: true) }
                            .gridColumnAlignment(.leading)
                    }
                    GridRow {
                        r.readOnly("ADSTAT", String(format: "0x%08X", r.reg(0x30)))
                        r.readOnly("CHN", String(format: "0x%02X", (gdr >> 24) & 7), width: 40)
                        r.bit("ADINT", 0x30, 16, readOnly: true)
                    }
                }
                .padding(2)
            }
            GroupBox("A/D Channel Data") {
                Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 3) {
                    ForEach(0..<8, id: \.self) { n in
                        let offset = 0x10 + UInt32(4 * n)
                        GridRow {
                            r.readOnly("ADDR\(n)", String(format: "0x%08X", r.reg(offset)))
                            r.readOnly("RESULT\(n)", result(r.reg(offset)), width: 56)
                            r.bit("DONE\(n)", offset, 31, readOnly: true).gridColumnAlignment(.leading)
                            r.bit("OVERUN\(n)", offset, 30, readOnly: true).gridColumnAlignment(.leading)
                        }
                    }
                }
                .padding(2)
            }
            GroupBox("A/D Interrupt Enable") {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .trailing, spacing: 8) { r.field("ADINTEN", 0x0C); r.bit("ADGINTEN", 0x0C, 8) }
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 1) {
                        ForEach(0..<4, id: \.self) { n in
                            GridRow { r.bit("ADINTEN\(n)", 0x0C, n); r.bit("ADINTEN\(n + 4)", 0x0C, n + 4) }
                        }
                    }
                }
                .padding(2)
            }
            HStack(alignment: .top, spacing: 6) {
                GroupBox("Analog Inputs") {
                    Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 3) {
                        ForEach(0..<2, id: \.self) { row in
                            GridRow {
                                ForEach(0..<4, id: \.self) { col in
                                    let n = row * 4 + col
                                    VoltsField(volts: Double(debugger.lpc?.adc.inputs[n] ?? 0) * 3.3 / 4095) {
                                        debugger.setAnalogInput(n, volts: $0)
                                    }
                                    .frame(width: 52).labeled("AIN\(n)")
                                }
                            }
                        }
                    }
                    .padding(2)
                }
                GroupBox("Reference") {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("VREF:")
                        Text("3.3000").padding(.horizontal, 3).frame(width: 52, height: 19, alignment: .leading)
                            .overlay(Rectangle().stroke(Color.gray.opacity(0.5), lineWidth: 1)).foregroundColor(.secondary)
                    }
                    .padding(2)
                }
            }
        }
    }
}

/// Volts with four decimals, committed on Return.
private struct VoltsField: View {
    let volts: Double
    let onCommit: (Double) -> Void
    @LocalState private var text = ""
    @LocalState private var editing = false

    var body: some View {
        TextField("", text: Binding(get: { editing ? text : String(format: "%.4f", volts) }, set: { text = $0; editing = true }))
            .font(.system(size: 11))
            .textFieldStyle(.squareBorder)
            .onSubmit {
                editing = false
                if let v = Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")) {
                    onCommit(min(max(v, 0), 3.3))
                }
            }
    }
}

private extension View {
    func labeled(_ title: String) -> some View {
        HStack(spacing: 4) { Text(title + ":").fixedSize(); self }
    }
}

// MARK: - UART

struct UARTWindow: View {
    let index: Int
    @ObservedObject var debugger = Workspace.shared.debugger

    static let bases: [UInt32] = [0x4000_C000, 0x4001_0000, 0x4009_8000, 0x4009_C000]
    static func title(_ n: Int) -> String { "Universal Asynchronous Receive Transmit \(n) (UART\(n))" }

    private var n: Int { min(max(index, 0), 3) }
    private var clock: LPCPeripheralClock { [.uart0, .uart1, .uart2, .uart3][n] }

    private func interruptName(_ iir: UInt32) -> String {
        if iir & 1 != 0 { return "None" }
        switch (iir >> 1) & 7 {
        case 3: return "RLS"
        case 2: return "RDA"
        case 6: return "CTI"
        case 1: return "THRE"
        default: return "Modem"
        }
    }

    var body: some View {
        let r = PeripheralRegisters(base: Self.bases[n], debugger: debugger)
        let u = "U\(n)"
        let lcr = r.reg(0x0C)
        let dlab = lcr & 0x80 != 0
        let latch = debugger.lpc?.uarts[n].divisorLatch ?? (low: 1, high: 0)
        let fdr = r.reg(0x28)
        let divisor = Double(latch.high * 256 + latch.low)
        let fraction = 1 + Double(fdr & 0xF) / Double(max((fdr >> 4) & 0xF, 1))
        let baud = divisor == 0 ? 0 : Int(r.pclk(clock) / (16 * divisor * fraction))
        let iir = r.reg(0x08)
        PeripheralWindowFrame(name: "UART") {
            HStack(alignment: .top, spacing: 6) {
                GroupBox("Line Control") {
                    VStack(alignment: .trailing, spacing: 4) {
                        r.field(u + "LCR", 0x0C, digits: 2, width: 40)
                        r.picker("Word Length", 0x0C, shift: 0, bits: 2, ["5 bits", "6 bits", "7 bits", "8 bits"], width: 64)
                        r.picker("Stop Bits", 0x0C, shift: 2, bits: 1, ["1", "2"], width: 64)
                        r.picker("Parity", 0x0C, shift: 4, bits: 2, ["Odd Parity", "Even Parity", "Forced 1", "Forced 0"], width: 96)
                        VStack(alignment: .leading, spacing: 1) {
                            r.bit("DLAB", 0x0C, 7); r.bit("Break Control", 0x0C, 6); r.bit("Parity Enable", 0x0C, 3)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(2)
                }
                GroupBox("Line Status") {
                    VStack(alignment: .leading, spacing: 1) {
                        r.readOnly(u + "LSR", String(format: "0x%02X", r.reg(0x14)), width: 40).padding(.bottom, 4)
                        ForEach(Array(["Receiver Data Ready (RDR)", "Overrun Error (OE)", "Parity Error (PE)", "Framing Error (FE)",
                                       "Break Interrupt (BI)", "Tx Holding Register Empty (THRE)", "Transmitter Empty (TEMT)",
                                       "Error in Rx FIFO (RXFE)"].enumerated()), id: \.offset) { r.bit($0.element, 0x14, $0.offset, readOnly: true) }
                    }
                    .padding(2).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack(alignment: .top, spacing: 6) {
                GroupBox("Interrupt Enable") {
                    VStack(alignment: .leading, spacing: 1) {
                        r.field(u + "IER", 0x04).disabled(dlab).padding(.bottom, 4)
                        HStack { r.bit("RBR IE", 0x04, 0); r.bit("THRE IE", 0x04, 1) }
                        r.bit("Rx Line Status IE", 0x04, 2)
                        if n == 1 { r.bit("Modem Status IE", 0x04, 3); r.bit("CTS IE", 0x04, 7) }
                        Spacer(minLength: n == 1 ? 0 : 30)
                        r.bit("ABEOIntEn", 0x04, 8); r.bit("ABTOIntEn", 0x04, 9)
                    }
                    .disabled(dlab).padding(2).frame(maxWidth: .infinity, alignment: .leading)
                }
                GroupBox("Interrupt ID & FIFO Control") {
                    VStack(alignment: .leading, spacing: 4) {
                        r.field(u + "IIR/FCR", 0x08)
                        HStack(alignment: .top) {
                            r.readOnly("Interrupt", interruptName(iir), width: 60)
                            VStack(alignment: .leading, spacing: 1) {
                                r.bit("ABEOInt", 0x08, 8, readOnly: true); r.bit("ABTOInt", 0x08, 9, readOnly: true)
                            }
                        }
                        Toggle("FIFO Enable", isOn: Binding(get: { iir & 0xC0 != 0 },
                                                            set: { r.write(0x08, $0 ? 1 : 0) })).padding(.leading, 70)
                        HStack(spacing: 4) {
                            Text("Rx Trigger:")
                            Picker("", selection: .constant(0)) {
                                ForEach(Array(["Level 0 (1)", "Level 1 (4)", "Level 2 (8)", "Level 3 (14)"].enumerated()), id: \.offset) {
                                    Text($0.element).tag($0.offset)
                                }
                            }
                            .labelsHidden().frame(width: 104)
                        }
                        .disabled(true).padding(.leading, 20)
                        HStack { Toggle("Rx FIFO Reset", isOn: .constant(false)); Toggle("Tx FIFO Reset", isOn: .constant(false)) }
                            .disabled(true)
                    }
                    .padding(2)
                }
            }
            GroupBox("Receiver & Transmitter Registers & Scratch Pad Register") {
                HStack(spacing: 10) {
                    r.field(u + "TER", 0x30, digits: 2, width: 40)
                    r.bit("TXEN", 0x30, 7)
                    if dlab { r.readOnly(u + "RBR/THR", "-", width: 40) } else { r.field(u + "RBR/THR", 0x00, digits: 2, width: 40) }
                    r.field(u + "SCR", 0x1C, digits: 2, width: 40)
                }
                .padding(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox("Divisor Latch & Fractional Divider") {
                Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 3) {
                    GridRow {
                        if dlab { r.field(u + "DLL", 0x00, digits: 2, width: 40) } else { r.readOnly(u + "DLL", String(format: "0x%02X", latch.low), width: 40) }
                        r.field(u + "FDR", 0x28)
                        r.picker("DIVADDVAL", 0x28, shift: 0, bits: 4, (0..<16).map(String.init), width: 48)
                    }
                    GridRow {
                        if dlab { r.field(u + "DLM", 0x04, digits: 2, width: 40) } else { r.readOnly(u + "DLM", String(format: "0x%02X", latch.high), width: 40) }
                        r.readOnly("Baudrate", String(baud))
                        r.picker("MULVAL", 0x28, shift: 4, bits: 4, (0..<16).map(String.init), width: 48)
                    }
                }
                .padding(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox("Auto-baud Control") {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        r.field(u + "ACR", 0x20)
                        HStack { r.bit("Start", 0x20, 0); r.bit("AutoRestart", 0x20, 2) }
                    }
                    VStack(alignment: .leading, spacing: 1) { r.bit("ABEOIntClr", 0x20, 8); r.bit("ABTOIntClr", 0x20, 9) }
                    r.picker("Mode", 0x20, shift: 1, bits: 1, ["0", "1"], width: 44)
                }
                .padding(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            if n == 1 { modem(r, u) }
            if n == 3 {
                GroupBox("IrDA Control") {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 12) {
                            r.field(u + "ICR", 0x24)
                            r.bit("FixPulseEn", 0x24, 2)
                            r.picker("PulseDiv", 0x24, shift: 3, bits: 3, (1...8).map { "\(1 << $0)*Tpclk" }, width: 84)
                        }
                        HStack { r.bit("IrDAEn", 0x24, 0); r.bit("IrDAInv", 0x24, 1) }
                    }
                    .padding(2).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// UART1 only: modem control and status, modem lines, RS-485.
    @ViewBuilder private func modem(_ r: PeripheralRegisters, _ u: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            GroupBox("Modem Control") {
                VStack(alignment: .leading, spacing: 1) {
                    r.field(u + "MCR", 0x10, digits: 2, width: 40).padding(.bottom, 4)
                    r.bit("DTR Control", 0x10, 0); r.bit("RTS Control", 0x10, 1); r.bit("Loopback Mode", 0x10, 4)
                    HStack { r.bit("RTSen", 0x10, 6); r.bit("CTSen", 0x10, 7) }
                }
                .padding(2).frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox("Modem Status") {
                VStack(alignment: .leading, spacing: 1) {
                    r.readOnly(u + "MSR", String(format: "0x%02X", r.reg(0x18)), width: 40).padding(.bottom, 4)
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 1) {
                        GridRow { r.bit("Delta CTS", 0x18, 0, readOnly: true); r.bit("CTS", 0x18, 4, readOnly: true) }
                        GridRow { r.bit("Delta DSR", 0x18, 1, readOnly: true); r.bit("DSR", 0x18, 5, readOnly: true) }
                        GridRow { r.bit("Trailing Edge RI", 0x18, 2, readOnly: true); r.bit("RI", 0x18, 6, readOnly: true) }
                        GridRow { r.bit("Delta DCD", 0x18, 3, readOnly: true); r.bit("DCD", 0x18, 7, readOnly: true) }
                    }
                }
                .padding(2).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        GroupBox("Modem Lines") {
            HStack(spacing: 10) {
                ForEach(["RTS1", "CTS1", "DTR1", "DSR1", "DCD1", "RI1"], id: \.self) { Toggle($0, isOn: .constant(false)) }
            }
            .disabled(true).padding(2).frame(maxWidth: .infinity, alignment: .leading)
        }
        GroupBox("RS485 Control") {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .top, spacing: 8) {
                    r.field(u + "RS485CTRL", 0x4C, digits: 2, width: 40)
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 1) {
                        GridRow { r.bit("NMMEN", 0x4C, 0); r.bit("AADEN", 0x4C, 2); r.bit("DCTRL", 0x4C, 4) }
                        GridRow { r.bit("RXDIS", 0x4C, 1); r.bit("SEL", 0x4C, 3); r.bit("OINV", 0x4C, 5) }
                    }
                }
                HStack(spacing: 16) {
                    r.field(u + "ADRMATCH", 0x50, digits: 2, width: 40)
                    r.field(u + "RS485DLY", 0x54, digits: 2, width: 40)
                }
            }
            .padding(2).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

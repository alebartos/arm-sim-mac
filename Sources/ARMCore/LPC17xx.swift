import Foundation

// Behavioural models of the NXP LPC17xx peripherals used on the LandTiger board
// (register layout from the LPC176x/5x User Manual, UM10360).

/// Helper base class: word registers with byte/halfword access support.
public class WordDevice: MMIODevice {
    func readWord(_ offset: UInt32) -> UInt32 { 0 }
    func peekWord(_ offset: UInt32) -> UInt32 { readWord(offset) }
    /// `mask` marks the bytes actually written (sub-word stores).
    func writeWord(_ offset: UInt32, _ value: UInt32, mask: UInt32) {}

    public func read(offset: UInt32, size: Int) -> UInt32 {
        extract(readWord(offset & ~3), offset, size)
    }

    public func peek(offset: UInt32, size: Int) -> UInt32 {
        extract(peekWord(offset & ~3), offset, size)
    }

    public func write(offset: UInt32, size: Int, value: UInt32) {
        let shift = (offset & 3) * 8
        let mask: UInt32 = size == 4 ? 0xFFFF_FFFF : ((size == 2 ? 0xFFFF : 0xFF) << shift)
        writeWord(offset & ~3, (value << shift) & mask, mask: mask)
    }

    private func extract(_ word: UInt32, _ offset: UInt32, _ size: Int) -> UInt32 {
        size == 4 ? word : (word >> ((offset & 3) * 8)) & (size == 2 ? 0xFFFF : 0xFF)
    }

    @inline(__always)
    func merge(_ old: UInt32, _ value: UInt32, _ mask: UInt32) -> UInt32 { (old & ~mask) | (value & mask) }
}

public enum LPCPeripheralClock: Int, CaseIterable {
    case timer0, timer1, timer2, timer3, rit, adc, dac, pwm1, uart0, uart1, uart2, uart3
}

// MARK: - System control (0x400FC000)

public final class LPCSystemControl: WordDevice {
    var system: SystemControl?
    private var registers: [UInt32: UInt32] = [0x000: 0x303A, 0x0C4: 0x0428_87DE]
    public private(set) var pll0Control: UInt32 = 0
    public private(set) var pll0Config: UInt32 = 0
    private var pll1Control: UInt32 = 0
    private var pll1Config: UInt32 = 0
    /// EXTINT flags (EINT0-3).
    public internal(set) var externalInterrupts: UInt32 = 0
    /// Buttons currently held (for level-sensitive EINT).
    var heldEINT: UInt32 = 0
    /// Main oscillator (the target's Xtal setting).
    public var crystalHz: Double = 12_000_000 { didSet { updateCoreClock() } }
    /// CCLK from CLKSRCSEL, PLL0 and CCLKCFG (4 MHz IRC after reset). Cached for the UI thread.
    public private(set) var coreClockHz: Double = 4_000_000

    private func updateCoreClock() {
        let input: Double = [4_000_000, crystalHz, 32_768, 4_000_000][Int((registers[0x10C] ?? 0) & 3)]
        let divider = Double(((registers[0x104] ?? 0) & 0xFF) + 1)
        var clock = input
        if pll0Control & 3 == 3 { // enabled and connected: Fcco = 2 * M * Fin / N
            clock = 2 * Double((pll0Config & 0x7FFF) + 1) * input / Double(((pll0Config >> 16) & 0xFF) + 1)
        }
        coreClockHz = clock / divider
    }

    override func readWord(_ offset: UInt32) -> UInt32 {
        switch offset {
        case 0x080: return pll0Control
        case 0x084: return pll0Config
        case 0x088: // PLL0STAT: MSEL/NSEL, PLLE0_STAT, PLLC0_STAT, PLOCK0 (locks immediately)
            return (pll0Config & 0x00FF_7FFF) | ((pll0Control & 1) << 24) | (((pll0Control >> 1) & 1) << 25)
                | ((pll0Control & 1) << 26)
        case 0x0A0: return pll1Control
        case 0x0A4: return pll1Config
        case 0x0A8: // PLL1STAT
            return (pll1Config & 0x7F) | ((pll1Control & 1) << 8) | (((pll1Control >> 1) & 1) << 9) | ((pll1Control & 1) << 10)
        case 0x140: return externalInterrupts
        case 0x1A0: // SCS: OSCSTAT follows OSCEN (oscillator ready at once)
            let scs = registers[0x1A0] ?? 0
            return scs | (scs & 0x20 != 0 ? 0x40 : 0)
        default: return registers[offset] ?? 0
        }
    }

    override func writeWord(_ offset: UInt32, _ value: UInt32, mask: UInt32) {
        switch offset {
        case 0x080: pll0Control = merge(pll0Control, value, mask) & 3; updateCoreClock()
        case 0x084: pll0Config = merge(pll0Config, value, mask); updateCoreClock()
        case 0x0A0: pll1Control = merge(pll1Control, value, mask) & 3
        case 0x0A4: pll1Config = merge(pll1Config, value, mask)
        case 0x08C, 0x0AC: break // feed sequence: changes apply immediately in the model
        case 0x140: // EXTINT: write 1 to clear
            externalInterrupts &= ~(value & mask & 0xF)
            externalInterrupts |= heldEINT & ~(registers[0x148] ?? 0) & 0xF // level mode: still asserted
        default:
            registers[offset] = merge(registers[offset] ?? 0, value, mask)
            if offset == 0x1A8 || offset == 0x1AC { dividers = LPCPeripheralClock.allCases.map(computeDivider) }
            if offset == 0x104 || offset == 0x10C { updateCoreClock() }
        }
    }

    /// Peripheral clock divider from PCLKSEL0/1 (00 = CCLK/4, 01 = /1, 10 = /2, 11 = /8).
    /// Cached: peripherals ask for it on every tick.
    public func divider(_ clock: LPCPeripheralClock) -> UInt64 { dividers[clock.rawValue] }

    private lazy var dividers: [UInt64] = LPCPeripheralClock.allCases.map(computeDivider)

    private func computeDivider(_ clock: LPCPeripheralClock) -> UInt64 {
        let field: UInt32
        switch clock {
        case .timer0: field = ((registers[0x1A8] ?? 0) >> 2) & 3
        case .timer1: field = ((registers[0x1A8] ?? 0) >> 4) & 3
        case .timer2: field = ((registers[0x1AC] ?? 0) >> 12) & 3
        case .timer3: field = ((registers[0x1AC] ?? 0) >> 14) & 3
        case .rit: field = ((registers[0x1AC] ?? 0) >> 26) & 3
        case .adc: field = ((registers[0x1A8] ?? 0) >> 24) & 3
        case .dac: field = ((registers[0x1A8] ?? 0) >> 22) & 3
        case .pwm1: field = ((registers[0x1A8] ?? 0) >> 12) & 3
        case .uart0: field = ((registers[0x1A8] ?? 0) >> 6) & 3
        case .uart1: field = ((registers[0x1A8] ?? 0) >> 8) & 3
        case .uart2: field = ((registers[0x1AC] ?? 0) >> 16) & 3
        case .uart3: field = ((registers[0x1AC] ?? 0) >> 18) & 3
        }
        return [4, 1, 2, 8][Int(field)]
    }

    /// Request EINTn (n = 0...3), e.g. from a push button.
    public func raiseExternalInterrupt(_ n: Int) {
        externalInterrupts |= 1 << UInt32(n)
        system?.setPending(irq: 18 + n)
    }
}

// MARK: - GPIO fast interface (0x2009C000)

public final class LPCGPIO: WordDevice {
    public private(set) var direction = [UInt32](repeating: 0, count: 5)
    public private(set) var mask = [UInt32](repeating: 0, count: 5)
    public private(set) var output = [UInt32](repeating: 0, count: 5)
    /// Level applied to input pins from outside (pull-ups: high by default).
    public var input = [UInt32](repeating: 0xFFFF_FFFF, count: 5)
    /// Pins driven by a peripheral function (e.g. PWM1 outputs) and their levels; they override GPIO.
    public var alternate = [UInt32](repeating: 0, count: 5)
    public var alternateLevel = [UInt32](repeating: 0, count: 5)
    /// Called after every register write (board devices wired to the pins, e.g. the LCD).
    var onWrite: (() -> Void)?

    /// Pins present on the LPC176x 100-pin package (UM10360 chapter 8): P0.0-11/15-30, P1.0/1/4/8-10/14-31,
    /// P2.0-13, P3.25-26, P4.28-29. Absent pins read 0, as in µVision (FIO2PIN = 0x00003FFF).
    public static let pinMask: [UInt32] = [0x7FFF_8FFF, 0xFFFF_C713, 0x0000_3FFF, 0x0600_0000, 0x3000_0000]

    public func pins(_ port: Int) -> UInt32 {
        let gpio = (output[port] & direction[port]) | (input[port] & ~direction[port])
        return ((gpio & ~alternate[port]) | (alternateLevel[port] & alternate[port])) & Self.pinMask[port]
    }

    override func readWord(_ offset: UInt32) -> UInt32 {
        let port = Int(offset / 0x20)
        guard port < 5 else { return 0 }
        switch offset % 0x20 {
        case 0x00: return direction[port]
        case 0x10: return mask[port]
        case 0x14: return pins(port) & ~mask[port]
        case 0x18: return output[port]
        default: return 0
        }
    }

    override func writeWord(_ offset: UInt32, _ value: UInt32, mask byteMask: UInt32) {
        let port = Int(offset / 0x20)
        guard port < 5 else { return }
        let writable = byteMask & ~mask[port]
        switch offset % 0x20 {
        case 0x00: direction[port] = merge(direction[port], value, byteMask)
        case 0x10: mask[port] = merge(mask[port], value, byteMask)
        case 0x14: output[port] = merge(output[port], value, writable)
        case 0x18: output[port] |= value & writable
        case 0x1C: output[port] &= ~(value & writable)
        default: break
        }
        onWrite?()
    }
}

// MARK: - Timer/Counter 0-3

public final class LPCTimer: WordDevice, ClockedDevice {
    public let index: Int
    let irq: Int
    let clock: LPCPeripheralClock
    var control: LPCSystemControl?  // strong: no cycle, read on every tick
    var system: SystemControl?

    public private(set) var interruptFlags: UInt32 = 0  // IR
    public private(set) var timerControl: UInt32 = 0    // TCR
    public private(set) var counter: UInt32 = 0         // TC
    public private(set) var prescale: UInt32 = 0        // PR
    public private(set) var prescaleCounter: UInt32 = 0 // PC
    public private(set) var matchControl: UInt32 = 0    // MCR
    public private(set) var match = [UInt32](repeating: 0, count: 4)
    private var other: [UInt32: UInt32] = [:]
    /// Processor clocks into the current PCLK period, counted from the end of the store that enabled the timer
    /// (µVision: TC advances 4, 8, ... clocks after it with PCLK = CCLK/4).
    private var accumulator: UInt64 = 0
    private var resetOnNextCount = false
    /// Match interrupts found at TC == MRn, raised on the next count (as µVision does).
    private var deferredInterrupts: UInt32 = 0
    private var enabling = false

    init(index: Int, irq: Int, clock: LPCPeripheralClock) {
        self.index = index
        self.irq = irq
        self.clock = clock
    }

    private var running: Bool { timerControl & 1 != 0 && timerControl & 2 == 0 && (other[0x70] ?? 0) & 3 == 0 }

    override func readWord(_ offset: UInt32) -> UInt32 {
        switch offset {
        case 0x00: return interruptFlags
        case 0x04: return timerControl
        case 0x08: return counter
        case 0x0C: return prescale
        case 0x10: return prescaleCounter
        case 0x14: return matchControl
        case 0x18, 0x1C, 0x20, 0x24: return match[Int(offset - 0x18) / 4]
        default: return other[offset] ?? 0
        }
    }

    override func writeWord(_ offset: UInt32, _ value: UInt32, mask: UInt32) {
        switch offset {
        case 0x00: interruptFlags &= ~(value & mask)
        case 0x04:
            let wasRunning = running
            timerControl = merge(timerControl, value, mask) & 3
            // The cycles of the enabling store itself do not count (µVision).
            if running && !wasRunning { enabling = true; accumulator = 0 }
            if timerControl & 2 != 0 { counter = 0; prescaleCounter = 0 }
        case 0x08: counter = merge(counter, value, mask)
        case 0x0C: prescale = merge(prescale, value, mask)
        case 0x10: prescaleCounter = merge(prescaleCounter, value, mask)
        case 0x14: matchControl = merge(matchControl, value, mask) & 0xFFF
        case 0x18, 0x1C, 0x20, 0x24: match[Int(offset - 0x18) / 4] = merge(match[Int(offset - 0x18) / 4], value, mask)
        default: other[offset] = merge(other[offset] ?? 0, value, mask)
        }
    }

    private var divider: UInt64 { control?.divider(clock) ?? 4 }

    /// TC increments until the next match that has an action (nil if none).
    private func incrementsToNextMatch() -> UInt64? {
        var best: UInt64?
        for i in 0..<4 where (matchControl >> UInt32(3 * i)) & 7 != 0 {
            let distance = UInt64(match[i] &- counter)
            let d = distance == 0 ? (UInt64(1) << 32) : distance
            best = min(best ?? d, d)
        }
        return best
    }

    public func tick(_ cycles: UInt64) {
        guard running && !enabling else {
            enabling = false
            return
        }
        accumulator += cycles
        var ticks = accumulator / divider
        accumulator %= divider
        let period = UInt64(prescale) + 1
        while ticks > 0 && running {
            let toIncrement = UInt64(prescale &- prescaleCounter) + 1
            if ticks < toIncrement {
                prescaleCounter &+= UInt32(ticks)
                return
            }
            ticks -= toIncrement
            prescaleCounter = 0
            // Skip increments that cannot hit a match.
            if !resetOnNextCount && deferredInterrupts == 0, let distance = incrementsToNextMatch(), distance > 1 {
                let skip = min(ticks / period, distance - 1)
                counter &+= UInt32(truncatingIfNeeded: skip)
                ticks -= skip * period
            }
            incrementCounter()
        }
    }

    private func incrementCounter() {
        if deferredInterrupts != 0 {
            interruptFlags |= deferredInterrupts
            deferredInterrupts = 0
            system?.setPending(irq: irq)
        }
        if resetOnNextCount {
            counter = 0
            resetOnNextCount = false
        } else {
            counter &+= 1
        }
        for i in 0..<4 where counter == match[i] {
            let actions = (matchControl >> UInt32(3 * i)) & 7
            if actions & 1 != 0 { deferredInterrupts |= 1 << UInt32(i) }
            if actions & 2 != 0 { resetOnNextCount = true }
            if actions & 4 != 0 { timerControl &= ~1 }
        }
        // Stop on match: there is no next count, so the interrupt and the reset happen now.
        if timerControl & 1 == 0 {
            if deferredInterrupts != 0 {
                interruptFlags |= deferredInterrupts
                deferredInterrupts = 0
                system?.setPending(irq: irq)
            }
            if resetOnNextCount { counter = 0; resetOnNextCount = false }
        }
    }

    public func cyclesUntilEvent() -> UInt64? {
        guard running else { return nil }
        var best: UInt64?
        if deferredInterrupts != 0 {
            let pclks = UInt64(prescale &- prescaleCounter) + 1
            let c = max(pclks * divider - min(accumulator, pclks * divider - 1), 1)
            best = min(best ?? c, c)
        }
        for i in 0..<4 where (matchControl >> UInt32(3 * i)) & 1 != 0 {
            let distance = resetOnNextCount ? UInt64(match[i]) + 1 : UInt64(match[i] &- counter)
            let increments = (distance == 0 ? (UInt64(1) << 32) : distance) + 1   // raised one count after the match
            let pclks = UInt64(prescale &- prescaleCounter) + 1 + (increments - 1) * (UInt64(prescale) + 1)
            let cycles = pclks * divider
            let c = cycles > accumulator ? cycles - accumulator : 1
            best = min(best ?? c, c)
        }
        return best
    }
}

// MARK: - PWM1 (0x40018000)

/// PWM1 (UM10360 chapter 24): timer with prescaler, match registers MR0-MR6 (shadowed in PWM mode, latched by
/// LER at the end of the period), match actions (interrupt / reset / stop, IRQ 9) and six outputs, single edge
/// (set at the period start, cleared at MRn) or double edge (PWMSELn: set at MR(n-1), cleared at MRn).
public final class LPCPWM: WordDevice, ClockedDevice {
    var control: LPCSystemControl?
    var system: SystemControl?
    let irq = 9

    public private(set) var interruptFlags: UInt32 = 0  // IR
    public private(set) var timerControl: UInt32 = 0    // TCR: 0 enable, 1 reset, 3 PWM enable
    public private(set) var counter: UInt32 = 0         // TC
    public private(set) var prescale: UInt32 = 0        // PR
    public private(set) var prescaleCounter: UInt32 = 0 // PC
    public private(set) var matchControl: UInt32 = 0    // MCR (3 bits per MR0-MR6)
    /// Active match registers MR0-MR6 and the values written while PWM mode is on (latched through LER).
    public private(set) var match = [UInt32](repeating: 0, count: 7)
    private var shadow = [UInt32](repeating: 0, count: 7)
    public private(set) var pwmControl: UInt32 = 0      // PCR: bits 2-6 PWMSELn, 9-14 PWMENA1-6
    private var latchEnable: UInt32 = 0                 // LER
    private var other: [UInt32: UInt32] = [:]
    private var accumulator: UInt64 = 0
    private var resetOnNextCount = false
    /// Output levels PWM1.1-1.6 (bit n-1).
    public private(set) var outputs: UInt32 = 0
    /// Called when an enabled output changes level.
    var onOutputs: ((UInt32) -> Void)?

    private var running: Bool { timerControl & 1 != 0 && timerControl & 2 == 0 && (other[0x70] ?? 0) & 3 == 0 }
    private var pwmMode: Bool { timerControl & 8 != 0 }

    private static func matchOffset(_ i: Int) -> UInt32 { i < 4 ? 0x18 + UInt32(i) * 4 : 0x40 + UInt32(i - 4) * 4 }
    private static func matchIndex(_ offset: UInt32) -> Int? {
        switch offset {
        case 0x18, 0x1C, 0x20, 0x24: return Int(offset - 0x18) / 4
        case 0x40, 0x44, 0x48: return 4 + Int(offset - 0x40) / 4
        default: return nil
        }
    }

    override func readWord(_ offset: UInt32) -> UInt32 {
        if let i = Self.matchIndex(offset) { return match[i] }
        switch offset {
        case 0x00: return interruptFlags
        case 0x04: return timerControl
        case 0x08: return counter
        case 0x0C: return prescale
        case 0x10: return prescaleCounter
        case 0x14: return matchControl
        case 0x4C: return pwmControl
        case 0x50: return latchEnable
        default: return other[offset] ?? 0
        }
    }

    override func writeWord(_ offset: UInt32, _ value: UInt32, mask: UInt32) {
        if let i = Self.matchIndex(offset) {
            shadow[i] = merge(shadow[i], value, mask)
            if !pwmMode { match[i] = shadow[i] }
            return
        }
        switch offset {
        case 0x00: interruptFlags &= ~(value & mask & 0x73F)
        case 0x04:
            timerControl = merge(timerControl, value, mask) & 0xB
            if timerControl & 2 != 0 { counter = 0; prescaleCounter = 0; accumulator = 0; resetOnNextCount = false }
        case 0x08: counter = merge(counter, value, mask)
        case 0x0C: prescale = merge(prescale, value, mask)
        case 0x10: prescaleCounter = merge(prescaleCounter, value, mask)
        case 0x14: matchControl = merge(matchControl, value, mask) & 0x1F_FFFF
        case 0x4C:
            pwmControl = merge(pwmControl, value, mask) & 0x7E7C
            updateOutputs()
        case 0x50: latchEnable = merge(latchEnable, value, mask) & 0x7F
        default: other[offset] = merge(other[offset] ?? 0, value, mask)
        }
    }

    private var divider: UInt64 { control?.divider(.pwm1) ?? 4 }

    /// Counts at which something happens: matches with an action, and in PWM mode every match (output edges).
    private func isEventMatch(_ i: Int) -> Bool { pwmMode || (matchControl >> UInt32(3 * i)) & 7 != 0 }

    private func incrementsToNextEvent() -> UInt64? {
        var best: UInt64?
        for i in 0..<7 where isEventMatch(i) {
            let distance = UInt64(match[i] &- counter)
            let d = distance == 0 ? (UInt64(1) << 32) : distance
            best = min(best ?? d, d)
        }
        return best
    }

    public func tick(_ cycles: UInt64) {
        guard running else { return }
        accumulator += cycles
        var ticks = accumulator / divider
        accumulator %= divider
        let period = UInt64(prescale) + 1
        while ticks > 0 && running {
            let toIncrement = UInt64(prescale &- prescaleCounter) + 1
            if ticks < toIncrement {
                prescaleCounter &+= UInt32(ticks)
                return
            }
            ticks -= toIncrement
            prescaleCounter = 0
            if !resetOnNextCount, let distance = incrementsToNextEvent(), distance > 1 {
                let skip = min(ticks / period, distance - 1)
                counter &+= UInt32(truncatingIfNeeded: skip)
                ticks -= skip * period
            }
            incrementCounter()
        }
    }

    private func incrementCounter() {
        if resetOnNextCount {
            counter = 0
            resetOnNextCount = false
            // End of the PWM period: latch the match registers enabled in LER.
            if pwmMode && latchEnable != 0 {
                for i in 0..<7 where latchEnable & (1 << UInt32(i)) != 0 { match[i] = shadow[i] }
                latchEnable = 0
            }
        } else {
            counter &+= 1
        }
        for i in 0..<7 where counter == match[i] {
            let actions = (matchControl >> UInt32(3 * i)) & 7
            if actions & 1 != 0 {
                interruptFlags |= i < 4 ? 1 << UInt32(i) : 1 << UInt32(i + 4)
                system?.setPending(irq: irq)
            }
            if actions & 2 != 0 { resetOnNextCount = true }
            if actions & 4 != 0 { timerControl &= ~1 }
        }
        updateOutputs()
    }

    /// Output levels for the current TC (the period restarts when MR0 resets TC).
    private func updateOutputs() {
        var levels: UInt32 = 0
        if pwmMode {
            for n in 1...6 where pwmControl & (1 << UInt32(8 + n)) != 0 {
                let high: Bool
                if n >= 2, pwmControl & (1 << UInt32(n)) != 0 {
                    let (set, clear) = (match[n - 1], match[n])
                    high = set <= clear ? counter >= set && counter < clear : counter >= set || counter < clear
                } else {
                    high = counter < match[n]
                }
                if high { levels |= 1 << UInt32(n - 1) }
            }
        }
        if levels != outputs {
            outputs = levels
            onOutputs?(levels)
        }
    }

    public func cyclesUntilEvent() -> UInt64? {
        guard running else { return nil }
        var best: UInt64?
        for i in 0..<7 where isEventMatch(i) {
            let distance = resetOnNextCount ? UInt64(match[i]) + 1 : UInt64(match[i] &- counter)
            let increments = distance == 0 ? (UInt64(1) << 32) : distance
            let pclks = UInt64(prescale &- prescaleCounter) + 1 + (increments - 1) * (UInt64(prescale) + 1)
            let cycles = pclks * divider
            let c = cycles > accumulator ? cycles - accumulator : 1
            best = min(best ?? c, c)
        }
        return best
    }
}

// MARK: - Repetitive Interrupt Timer (0x400B0000)

public final class LPCRIT: WordDevice, ClockedDevice {
    var control: LPCSystemControl?  // strong: no cycle, read on every tick
    var system: SystemControl?
    public private(set) var compare: UInt32 = 0xFFFF_FFFF // RICOMPVAL
    public private(set) var compareMask: UInt32 = 0       // RIMASK
    public private(set) var controlRegister: UInt32 = 0xC // RICTRL
    public private(set) var counter: UInt32 = 0           // RICOUNTER
    private var accumulator: UInt64 = 0

    override func readWord(_ offset: UInt32) -> UInt32 {
        switch offset {
        case 0x0: return compare
        case 0x4: return compareMask
        case 0x8: return controlRegister
        case 0xC: return counter
        default: return 0
        }
    }

    override func writeWord(_ offset: UInt32, _ value: UInt32, mask: UInt32) {
        switch offset {
        case 0x0: compare = merge(compare, value, mask)
        case 0x4: compareMask = merge(compareMask, value, mask)
        case 0x8:
            if value & mask & 1 != 0 { controlRegister &= ~1 } // RITINT: write 1 to clear
            controlRegister = (controlRegister & 1) | (merge(controlRegister, value, mask) & 0xE)
        case 0xC: counter = merge(counter, value, mask)
        default: break
        }
    }

    private var enabled: Bool { controlRegister & 8 != 0 }
    private var clearOnMatch: Bool { controlRegister & 2 != 0 }
    private var divider: UInt64 { control?.divider(.rit) ?? 4 }
    private var justMatched = false

    /// Per PCLK (UM10360 ch. 22): the counter increments, or is cleared on the clock after a
    /// match when RITENCLR is set; a (masked) match sets RITINT and requests IRQ 29.
    public func tick(_ cycles: UInt64) {
        guard enabled else { return }
        accumulator += cycles
        var ticks = accumulator / divider
        accumulator %= divider
        while ticks > 0 {
            if justMatched && clearOnMatch {
                counter = 0
                ticks -= 1
                check()
                continue
            }
            if compareMask == 0 {
                var distance = UInt64(compare &- counter)
                if distance == 0 { distance = 1 << 32 }
                if ticks < distance {
                    counter &+= UInt32(truncatingIfNeeded: ticks)
                    justMatched = false
                    return
                }
                counter = compare
                ticks -= distance
                justMatched = true
                matchReached()
            } else {
                counter &+= 1
                ticks -= 1
                check()
            }
        }
    }

    private func check() {
        justMatched = counter & ~compareMask == compare & ~compareMask
        if justMatched { matchReached() }
    }

    private func matchReached() {
        controlRegister |= 1
        system?.setPending(irq: 29)
    }

    public func cyclesUntilEvent() -> UInt64? {
        guard enabled else { return nil }
        guard compareMask == 0 else { return divider }
        var pclks: UInt64
        if justMatched && clearOnMatch {
            pclks = 1 + UInt64(compare)
        } else {
            pclks = UInt64(compare &- counter)
            if pclks == 0 { pclks = 1 << 32 }
        }
        let cycles = pclks * divider
        return cycles > accumulator ? cycles - accumulator : 1
    }
}

// MARK: - UART0-3 (16550-style)

public final class LPCUART: WordDevice {
    public let index: Int
    let irq: Int
    var system: SystemControl?
    /// Called with every transmitted byte.
    public var onTransmit: ((UInt8) -> Void)?
    private var receiveQueue: [UInt8] = []
    private var interruptEnable: UInt32 = 0
    private var lineControl: UInt32 = 0x00
    private var divisorLow: UInt32 = 1
    private var divisorHigh: UInt32 = 0
    private var other: [UInt32: UInt32] = [0x28: 0x10, 0x30: 0x80] // reset values: FDR, TER

    /// DLL / DLM whatever DLAB is (UART window).
    public var divisorLatch: (low: UInt32, high: UInt32) { (divisorLow, divisorHigh) }

    init(index: Int, irq: Int) {
        self.index = index
        self.irq = irq
    }

    private var dlab: Bool { lineControl & 0x80 != 0 }

    /// Characters typed in the UART window.
    public func receive(_ bytes: [UInt8]) {
        receiveQueue += bytes
        if interruptEnable & 1 != 0 { system?.setPending(irq: irq) }
    }

    override func readWord(_ offset: UInt32) -> UInt32 {
        switch offset {
        case 0x00:
            if dlab { return divisorLow }
            return receiveQueue.isEmpty ? 0 : UInt32(receiveQueue.removeFirst())
        case 0x04: return dlab ? divisorHigh : interruptEnable
        case 0x08: // IIR: RDA pending (0x4) or THRE (0x2), else no interrupt (1); bits 6-7 = FIFOs enabled (FCR bit 0)
            let fifo: UInt32 = (other[0x08] ?? 0) & 1 != 0 ? 0xC0 : 0
            if !receiveQueue.isEmpty && interruptEnable & 1 != 0 { return fifo | 0x4 }
            if interruptEnable & 2 != 0 { return fifo | 0x2 }
            return fifo | 0x1
        case 0x0C: return lineControl
        case 0x14: return 0x60 | (receiveQueue.isEmpty ? 0 : 1) // LSR: THRE | TEMT | RDR
        default: return other[offset] ?? 0
        }
    }

    override func peekWord(_ offset: UInt32) -> UInt32 {
        offset == 0x00 && !dlab ? UInt32(receiveQueue.first ?? 0) : readWord(offset)
    }

    override func writeWord(_ offset: UInt32, _ value: UInt32, mask: UInt32) {
        switch offset {
        case 0x00:
            if dlab { divisorLow = value & 0xFF } else {
                onTransmit?(UInt8(value & 0xFF))
                if interruptEnable & 2 != 0 { system?.setPending(irq: irq) }
            }
        case 0x04:
            if dlab { divisorHigh = value & 0xFF } else { interruptEnable = value & 0x307 }
        case 0x0C: lineControl = merge(lineControl, value, mask) & 0xFF
        default: other[offset] = merge(other[offset] ?? 0, value, mask)
        }
    }
}

// MARK: - Device setup

/// The LPC17xx peripherals wired to a simulator (LandTiger board).

// MARK: - ADC (0x40034000)

/// 12-bit A/D converter, 8 channels (UM10360 chapter 29). A conversion takes 65 ADC clocks
/// (PCLK_ADC / (CLKDIV + 1)); software start (START = 001) or BURST mode.
/// LandTiger: the potentiometer is on AD0.5 (P1.31).
public final class LPCADC: WordDevice, ClockedDevice {
    var control: LPCSystemControl?  // strong: no cycle, read on every tick
    var system: SystemControl?
    static let irq = 22
    /// Analog input of each channel as a 12-bit value (0 = 0 V, 0xFFF = VREFP).
    public var inputs = [UInt16](repeating: 0x800, count: 8)
    public private(set) var controlRegister: UInt32 = 0x1 // ADCR
    public private(set) var interruptEnable: UInt32 = 0x100 // ADINTEN
    private var data = [UInt32](repeating: 0, count: 8)   // ADDR0-7
    private var global: UInt32 = 0                         // ADGDR
    private var trim: UInt32 = 0x0000_0F00                 // ADTRM
    /// Processor cycles left in the conversion under way (nil = idle) and its channel.
    private var remaining: UInt64?
    private var channel = 0

    private var powered: Bool { controlRegister & (1 << 21) != 0 }
    private var burst: Bool { controlRegister & (1 << 16) != 0 }
    private var selected: UInt32 { controlRegister & 0xFF }

    private var conversionCycles: UInt64 {
        let clkdiv = UInt64((controlRegister >> 8) & 0xFF) + 1
        return 65 * clkdiv * (control?.divider(.adc) ?? 4)
    }

    override func readWord(_ offset: UInt32) -> UInt32 {
        switch offset {
        case 0x00: return controlRegister
        case 0x04:
            let value = global
            global &= ~(3 << 30) // reading clears DONE / OVERRUN
            return value
        case 0x0C: return interruptEnable
        case 0x10...0x2C:
            let n = Int(offset - 0x10) / 4
            let value = data[n]
            data[n] &= ~(3 << 30)
            return value
        case 0x30: return status
        case 0x34: return trim
        default: return 0
        }
    }

    override func peekWord(_ offset: UInt32) -> UInt32 {
        switch offset {
        case 0x04: return global
        case 0x10...0x2C: return data[Int(offset - 0x10) / 4]
        default: return readWord(offset)
        }
    }

    /// ADSTAT: DONE0-7, OVERRUN0-7, ADINT.
    private var status: UInt32 {
        var done: UInt32 = 0, overrun: UInt32 = 0
        for n in 0..<8 {
            if data[n] & (1 << 31) != 0 { done |= 1 << UInt32(n) }
            if data[n] & (1 << 30) != 0 { overrun |= 1 << UInt32(n) }
        }
        let interrupt = (interruptEnable & 0x100 != 0 && global & (1 << 31) != 0) || done & interruptEnable & 0xFF != 0
        return done | (overrun << 8) | (interrupt ? 1 << 16 : 0)
    }

    override func writeWord(_ offset: UInt32, _ value: UInt32, mask: UInt32) {
        switch offset {
        case 0x00:
            controlRegister = merge(controlRegister, value, mask) & 0x0F2F_FFFF
            if !powered || selected == 0 { remaining = nil; return }
            if burst {
                if remaining == nil { startNext(after: -1) }
            } else if (controlRegister >> 24) & 7 == 1 {
                // START = 001: convert the lowest selected channel now.
                startNext(after: -1)
            }
        case 0x0C: interruptEnable = merge(interruptEnable, value, mask) & 0x1FF
        case 0x34: trim = merge(trim, value, mask)
        default: break
        }
    }

    private func startNext(after previous: Int) {
        let sel = selected
        guard sel != 0 else { remaining = nil; return }
        var n = (previous + 1) % 8
        while sel & (1 << UInt32(n)) == 0 { n = (n + 1) % 8 }
        channel = n
        remaining = conversionCycles
    }

    private func complete() {
        let value = UInt32(inputs[channel] & 0xFFF) << 4
        let overrun: UInt32 = data[channel] & (1 << 31) != 0 ? 1 << 30 : 0
        data[channel] = value | (1 << 31) | overrun
        global = value | (UInt32(channel) << 24) | (1 << 31) | (global & (1 << 31) != 0 ? 1 << 30 : 0)
        if !burst { controlRegister &= ~(7 << 24) } // START returns to 000
        if (interruptEnable & 0x100 != 0) || interruptEnable & (1 << UInt32(channel)) != 0 {
            system?.setPending(irq: Self.irq)
        }
    }

    public func tick(_ cycles: UInt64) {
        var left = cycles
        while let r = remaining, powered {
            if left < r { remaining = r - left; return }
            left -= r
            remaining = nil
            complete()
            if burst { startNext(after: channel) } else { return }
        }
    }

    public func cyclesUntilEvent() -> UInt64? { powered ? remaining : nil }
}

// MARK: - DAC (0x4008C000)

/// 10-bit D/A converter on AOUT (P0.26), the LandTiger loudspeaker. The output follows DACR at once.
public final class LPCDAC: WordDevice {
    public private(set) var dacr: UInt32 = 0
    private var other: [UInt32: UInt32] = [:]
    /// Output samples (CPU cycle, 10-bit value), oldest first, for the board view / analyzer.
    public private(set) var samples: [(cycle: UInt64, value: UInt16)] = []
    weak var cpu: CPU?

    /// Current output, 0...1023 (VALUE field, DACR[15:6]).
    public var value: UInt16 { UInt16((dacr >> 6) & 0x3FF) }

    override func readWord(_ offset: UInt32) -> UInt32 {
        offset == 0 ? dacr : other[offset] ?? 0
    }

    override func writeWord(_ offset: UInt32, _ value: UInt32, mask: UInt32) {
        guard offset == 0 else { other[offset] = merge(other[offset] ?? 0, value, mask); return }
        dacr = merge(dacr, value, mask) & 0x0001_FFC0
        samples.append((cpu?.cycles ?? 0, self.value))
        if samples.count > 4096 { samples.removeFirst(samples.count - 4096) }
    }
}

public final class LPC17xx {
    public let systemControl = LPCSystemControl()
    public let gpio = LPCGPIO()
    public let timers = [
        LPCTimer(index: 0, irq: 1, clock: .timer0), LPCTimer(index: 1, irq: 2, clock: .timer1),
        LPCTimer(index: 2, irq: 3, clock: .timer2), LPCTimer(index: 3, irq: 4, clock: .timer3),
    ]
    public let rit = LPCRIT()
    public let pwm = LPCPWM()
    public let adc = LPCADC()
    public let dac = LPCDAC()
    public let lcd = LandTigerLCD()
    public let ssp1 = LPCSSP()
    public let canFilter = LPCCANAcceptanceFilter()
    public lazy var canBus = LPCCANBus(filter: canFilter)
    public let can = [LPCCANController(number: 1), LPCCANController(number: 2)]
    public let touch = LandTigerTouch()
    private var touchSelected = false
    public let pinConnect = GenericPeripheralDevice()
    public let uarts = [LPCUART(index: 0, irq: 5), LPCUART(index: 1, irq: 6), LPCUART(index: 2, irq: 7), LPCUART(index: 3, irq: 8)]

    /// Map the peripherals into `sim` (call before other generic peripheral regions are added).
    @discardableResult
    public static func install(on sim: Simulator) -> LPC17xx {
        let lpc = LPC17xx()
        let memory = sim.memory
        let system = sim.cpu.system
        lpc.systemControl.system = system
        lpc.rit.system = system
        lpc.rit.control = lpc.systemControl
        for timer in lpc.timers {
            timer.system = system
            timer.control = lpc.systemControl
        }
        memory.addMMIO(name: "SC", base: 0x400F_C000, size: 0x4000, device: lpc.systemControl, clockSensitive: true)
        memory.addMMIO(name: "GPIO", base: 0x2009_C000, size: 0x4000, device: lpc.gpio)
        memory.addMMIO(name: "TIMER0", base: 0x4000_4000, size: 0x4000, device: lpc.timers[0])
        memory.addMMIO(name: "TIMER1", base: 0x4000_8000, size: 0x4000, device: lpc.timers[1])
        memory.addMMIO(name: "TIMER2", base: 0x4009_0000, size: 0x4000, device: lpc.timers[2])
        memory.addMMIO(name: "TIMER3", base: 0x4009_4000, size: 0x4000, device: lpc.timers[3])
        memory.addMMIO(name: "RIT", base: 0x400B_0000, size: 0x4000, device: lpc.rit)
        lpc.pwm.system = system
        lpc.pwm.control = lpc.systemControl
        lpc.pwm.onOutputs = { [unowned lpc] _ in lpc.applyPWMPins() }
        memory.addMMIO(name: "PWM1", base: 0x4001_8000, size: 0x4000, device: lpc.pwm)
        memory.addMMIO(name: "PINCON", base: 0x4002_C000, size: 0x4000, device: lpc.pinConnect)
        lpc.gpio.onWrite = { [unowned lpc] in
            lpc.lcd.gpioChanged(lpc.gpio)
            let selected = lpc.gpio.pins(0) & (1 << 6) == 0
            if selected != lpc.touchSelected { lpc.touchSelected = selected; lpc.touch.chipSelectChanged(active: selected) }
        }
        lpc.ssp1.exchange = { [unowned lpc] byte in lpc.touchSelected ? lpc.touch.exchange(byte) : 0xFF }
        lpc.touch.applyPenIRQ = { [unowned lpc] in
            if lpc.touch.point != nil { lpc.gpio.input[2] &= ~(1 << 13) } else { lpc.gpio.input[2] |= 1 << 13 }
        }
        memory.addMMIO(name: "SSP1", base: 0x4003_0000, size: 0x4000, device: lpc.ssp1)
        memory.addMMIO(name: "CANAF_RAM", base: 0x4003_8000, size: 0x4000, device: LPCCANAcceptanceFilter.RAM(lpc.canFilter))
        memory.addMMIO(name: "CANAF", base: 0x4003_C000, size: 0x4000, device: lpc.canFilter)
        for (controller, base) in zip(lpc.can, [UInt32(0x4004_4000), 0x4004_8000]) {
            controller.system = system
            lpc.canBus.attach(controller)
            memory.addMMIO(name: "CAN\(controller.number)", base: base, size: 0x4000, device: controller)
        }
        lpc.adc.system = system
        lpc.adc.control = lpc.systemControl
        lpc.dac.cpu = sim.cpu
        memory.addMMIO(name: "ADC", base: 0x4003_4000, size: 0x4000, device: lpc.adc)
        memory.addMMIO(name: "DAC", base: 0x4008_C000, size: 0x4000, device: lpc.dac)
        for (uart, base) in zip(lpc.uarts, [UInt32(0x4000_C000), 0x4001_0000, 0x4009_8000, 0x4009_C000]) {
            uart.system = system
            memory.addMMIO(name: "UART\(uart.index)", base: base, size: 0x4000, device: uart)
        }
        sim.cpu.clockedDevices += lpc.timers as [ClockedDevice] + [lpc.rit, lpc.pwm, lpc.adc]
        return lpc
    }

    /// PWM1.1-1.6 outputs onto the pins whose PINSEL selects them: P2.0-2.5 (PINSEL4 function 01) and
    /// P1.18/20/21/23/24/26 (PINSEL3 function 10).
    func applyPWMPins() {
        let levels = pwm.outputs
        let pinsel3 = pinConnect.read(offset: 0x0C, size: 4)
        let pinsel4 = pinConnect.read(offset: 0x10, size: 4)
        var alt1: UInt32 = 0, level1: UInt32 = 0, alt2: UInt32 = 0, level2: UInt32 = 0
        for n in 0..<6 {
            let high = levels & (1 << UInt32(n)) != 0
            if (pinsel4 >> UInt32(2 * n)) & 3 == 1 {
                alt2 |= 1 << UInt32(n)
                if high { level2 |= 1 << UInt32(n) }
            }
            let p1 = [18, 20, 21, 23, 24, 26][n]
            if (pinsel3 >> UInt32(2 * (p1 - 16))) & 3 == 2 {
                alt1 |= 1 << UInt32(p1)
                if high { level1 |= 1 << UInt32(p1) }
            }
        }
        let p1Pins: UInt32 = [18, 20, 21, 23, 24, 26].reduce(0) { $0 | (1 << UInt32($1)) }
        gpio.alternate[1] = (gpio.alternate[1] & ~p1Pins) | alt1
        gpio.alternateLevel[1] = (gpio.alternateLevel[1] & ~p1Pins) | level1
        gpio.alternate[2] = (gpio.alternate[2] & ~0x3F) | alt2
        gpio.alternateLevel[2] = (gpio.alternateLevel[2] & ~0x3F) | level2
    }

    /// LandTiger joystick, active low on P1.25 (select), P1.26 (down), P1.27 (left), P1.28 (right), P1.29 (up).
    public enum Joystick: Int, CaseIterable { case select = 25, down, left, right, up }

    public func setJoystick(_ direction: Joystick, pressed: Bool) {
        let bit = UInt32(direction.rawValue)
        if pressed { gpio.input[1] &= ~(1 << bit) } else { gpio.input[1] |= 1 << bit }
    }

    /// LandTiger push buttons: INT0 (P2.10 / EINT0), KEY1 (P2.11 / EINT1), KEY2 (P2.12 / EINT2).
    public func setButton(_ eint: Int, pressed: Bool) {
        let bit = UInt32(10 + eint)
        if pressed { gpio.input[2] &= ~(1 << bit) } else { gpio.input[2] |= 1 << bit }
        // PINSEL4 bits [2n+21:2n+20] == 01 selects EINTn on P2.(10+n).
        let pinsel4 = pinConnect.read(offset: 0x10, size: 4)
        let function = (pinsel4 >> (20 + 2 * UInt32(eint))) & 3
        if pressed {
            systemControl.heldEINT |= 1 << UInt32(eint)
            if function == 1 { systemControl.raiseExternalInterrupt(eint) }
        } else {
            systemControl.heldEINT &= ~(1 << UInt32(eint))
        }
    }
}

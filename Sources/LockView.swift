import SwiftUI
import UIKit

enum TimePasscode {
    /// 设置里的开关，默认开启
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "ev.lockEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ev.lockEnabled") }
    }

    /// 某一时刻对应的密码：24 小时制「时分」，例如 17:20 → 1720，09:05 → 0905
    static func code(at date: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d%02d", c.hour ?? 0, c.minute ?? 0)
    }

    /// 输入的 4 位数字是否正好是密码（当前这一分钟或上一分钟），输完第 4 位就判断
    static func checkExact(_ typed: String, now: Date = Date()) -> Bool {
        guard typed.count == 4 else { return false }
        return typed == code(at: now) || typed == code(at: now.addingTimeInterval(-60))
    }

    /// 计算器里输入的数字是否是密码。当前这一分钟和上一分钟都算对；
    /// 09:05 输入 0905 或 905 都可以（计算器会吃掉开头的 0）
    static func check(_ typed: String, now: Date = Date()) -> Bool {
        guard !typed.isEmpty, typed.allSatisfy({ $0.isASCII && $0.isNumber }), let v = Int(typed) else { return false }
        for d in [now, now.addingTimeInterval(-60)] {
            if let c = Int(code(at: d)), c == v { return true }
        }
        return false
    }
}

// MARK: - 计算器逻辑

enum CalcOp {
    case add, sub, mul, div

    var symbol: String {
        switch self {
        case .add: return "plus"
        case .sub: return "minus"
        case .mul: return "multiply"
        case .div: return "divide"
        }
    }

    func apply(_ a: Double, _ b: Double) -> Double? {
        switch self {
        case .add: return a + b
        case .sub: return a - b
        case .mul: return a * b
        case .div: return b == 0 ? nil : a / b
        }
    }
}

final class CalculatorEngine: ObservableObject {
    @Published private(set) var display = "0"
    /// 高亮的运算键（按下运算符、还没输入下一个数时）
    @Published private(set) var activeOp: CalcOp?
    /// 正在输入且有内容时，左上角显示 ⌫，否则显示 AC
    @Published private(set) var showsBackspace = false

    private struct Pending { var acc: Double; var op: CalcOp }

    private var entry = "0"          // 正在输入的数字（原样）
    private var typing = false
    private var typedKeys = ""       // 这次输入按过的数字键（用于判断密码）
    private var value: Double = 0    // 不在输入时显示的值（结果）
    /// 先乘除后加减：low 存 + −，high 存 × ÷
    private var low: Pending?
    private var high: Pending?
    /// 刚按完运算符时的状态，用于连续按不同运算符时替换
    private var beforePush: (low: Pending?, high: Pending?, operand: Double)?
    private var lastOp: CalcOp?      // 连续按 = 重复上一次运算
    private var lastOperand: Double?
    private var error = false

    private var current: Double { typing ? (Double(entry) ?? 0) : value }

    /// 正在输入的数字键（不含负号），用于判断密码
    var typedDigits: String {
        guard typing, !error, !entry.hasPrefix("-") else { return "" }
        return typedKeys
    }
    private var hasPending: Bool { low != nil || high != nil }

    // MARK: 按键

    func digit(_ d: Int) {
        if error { clearAll() }
        startTypingIfNeeded()
        guard entry.filter({ $0.isNumber }).count < 9 else { return }
        // 第一个键替换掉占位的 0；之后照原样追加，所以 0321 会显示成 0321（开头的 0 不会被吃掉）
        if typedKeys.isEmpty && entry == "0" { entry = "\(d)" }
        else if typedKeys.isEmpty && entry == "-0" { entry = "-\(d)" }
        else { entry += "\(d)" }
        typedKeys += "\(d)"
        refresh()
    }

    func dot() {
        if error { clearAll() }
        startTypingIfNeeded()
        if !entry.contains(".") { entry += "." }
        typedKeys += "."
        refresh()
    }

    func clearKey() {
        if showsBackspace { backspace() } else { clearAll() }
    }

    func backspace() {
        guard typing, !error else { return }
        entry.removeLast()
        if entry.isEmpty || entry == "-" { entry = "0" }
        if !typedKeys.isEmpty { typedKeys.removeLast() }
        refresh()
    }

    func clearAll() {
        entry = "0"; typing = false; typedKeys = ""
        value = 0; low = nil; high = nil; beforePush = nil
        lastOp = nil; lastOperand = nil
        error = false; activeOp = nil
        refresh()
    }

    func toggleSign() {
        guard !error else { return }
        if typing {
            entry = entry.hasPrefix("-") ? String(entry.dropFirst()) : "-" + entry
        } else if activeOp != nil {
            // 按了运算符后直接按 ±：开始输入 -0
            startTypingIfNeeded()
            entry = "-0"
        } else {
            value = -value
        }
        refresh()
    }

    func percent() {
        guard !error else { return }
        let c = current
        if high == nil, let l = low {
            value = l.acc * c / 100      // 50 + 10% = 55，和系统计算器一样
        } else {
            value = c / 100
        }
        typing = false
        activeOp = nil
        refresh()
    }

    func setOp(_ op: CalcOp) {
        guard !error else { return }
        var x = current
        if !typing, activeOp != nil, let b = beforePush {
            // 连续按运算符：撤销上一次，换成新的
            low = b.low
            high = b.high
            x = b.operand
        }
        beforePush = (low, high, x)

        let isHigh = (op == .mul || op == .div)
        if let h = high {
            guard let r = run(h.op, h.acc, x) else { return }
            x = r
            high = nil
        }
        if isHigh {
            high = Pending(acc: x, op: op)
        } else {
            if let l = low {
                guard let r = run(l.op, l.acc, x) else { return }
                x = r
            }
            low = Pending(acc: x, op: op)
        }
        value = x
        activeOp = op
        typing = false
        typedKeys = ""
        lastOp = nil
        refresh()
    }

    /// 按 =，返回 true 表示密码正确
    func equals(check: (String) -> Bool) -> Bool {
        if error { clearAll(); return false }

        if hasPending {
            let rhs = current            // 「5 + =」= 10
            var x = rhs
            var used: CalcOp?
            if let h = high {
                guard let r = run(h.op, h.acc, x) else { return false }
                x = r
                used = h.op
            }
            if let l = low {
                guard let r = run(l.op, l.acc, x) else { return false }
                x = r
                used = used ?? l.op
            }
            lastOp = used
            lastOperand = rhs
            low = nil; high = nil; beforePush = nil
            value = x
            typing = false
            activeOp = nil
            typedKeys = ""
            refresh()
            return false
        }

        // 没有进行中的运算：输入的数字就是密码才进入
        if typing, !entry.hasPrefix("-"), check(typedKeys) {
            return true
        }

        var x = current
        if let lo = lastOp, let lr = lastOperand {
            guard let r = run(lo, x, lr) else { return false }
            x = r
        }
        value = x
        typing = false
        typedKeys = ""
        activeOp = nil
        refresh()
        return false
    }

    // MARK: 内部

    private func startTypingIfNeeded() {
        if !typing {
            entry = "0"
            typing = true
            typedKeys = ""
            activeOp = nil
        }
    }

    /// 计算一次；出错（除以 0、溢出）时显示“错误”并返回 nil
    private func run(_ op: CalcOp, _ a: Double, _ b: Double) -> Double? {
        guard let r = op.apply(a, b), r.isFinite else {
            error = true
            low = nil; high = nil; beforePush = nil
            activeOp = nil
            typing = false
            refresh()
            return nil
        }
        return r
    }

    private func refresh() {
        if error {
            display = "错误"
        } else if typing {
            display = CalculatorEngine.formatEntry(entry)
        } else {
            display = CalculatorEngine.format(value)
        }
        showsBackspace = typing && entry != "0" && entry != "-0" && !error
    }

    /// 输入中的数字：整数部分加千分位，保留小数点和末尾的 0
    static func formatEntry(_ e: String) -> String {
        var s = e
        let neg = s.hasPrefix("-")
        if neg { s.removeFirst() }
        let parts = s.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let intPart = String(parts.first ?? "0")
        var out: String
        if intPart.count > 1 && intPart.hasPrefix("0") {
            // 以 0 开头（例如 0321）：原样显示，保留开头的 0
            out = intPart
        } else {
            let f = NumberFormatter()
            f.numberStyle = .decimal
            f.locale = Locale(identifier: "en_US")
            out = f.string(from: NSNumber(value: Int(intPart) ?? 0)) ?? intPart
        }
        if parts.count > 1 { out += "." + parts[1] }
        return (neg ? "-" : "") + out
    }

    /// 结果：最多 9 位有效数字，太大/太小用科学计数法
    static func format(_ x: Double) -> String {
        if !x.isFinite { return "错误" }
        let a = abs(x)
        if a != 0 && (a >= 1e9 || a < 1e-8) {
            let f = NumberFormatter()
            f.numberStyle = .scientific
            f.usesSignificantDigits = true
            f.maximumSignificantDigits = 7
            f.exponentSymbol = "e"
            f.locale = Locale(identifier: "en_US")
            return f.string(from: NSNumber(value: x)) ?? "\(x)"
        }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesSignificantDigits = true
        f.maximumSignificantDigits = 9
        f.locale = Locale(identifier: "en_US")
        let s = f.string(from: NSNumber(value: x)) ?? "\(x)"
        return s == "-0" ? "0" : s
    }
}

// MARK: - 计算器界面（进入密码）

struct LockView: View {
    var onUnlock: () -> Void
    @StateObject private var calc = CalculatorEngine()

    private let fnColor = Color(red: 0.647, green: 0.647, blue: 0.647)
    private let numColor = Color(red: 0.2, green: 0.2, blue: 0.2)
    private let opColor = Color(red: 1.0, green: 0.624, blue: 0.039)

    var body: some View {
        GeometryReader { geo in
            let spacing: CGFloat = 14
            let width = min(geo.size.width, 460)
            let byWidth = (width - spacing * 5) / 4
            let byHeight = (geo.size.height * 0.68 - spacing * 4) / 5
            let b = max(44, min(byWidth, byHeight))

            VStack(spacing: spacing) {
                Spacer(minLength: 0)

                Text(calc.display)
                    .font(.system(size: 88, weight: .light))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.35)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, spacing + 6)
                    .contentShape(Rectangle())
                    // 和系统计算器一样：在数字上左右滑动删除最后一位
                    .gesture(DragGesture(minimumDistance: 20).onEnded { v in
                        if abs(v.translation.width) > 30 { calc.backspace() }
                    })
                    .accessibilityLabel(calc.display)

                HStack(spacing: spacing) {
                    key(icon: calc.showsBackspace ? "delete.left" : nil,
                        text: calc.showsBackspace ? nil : "AC",
                        bg: fnColor, fg: .black, size: b) { calc.clearKey() }
                    key(icon: "plus.forwardslash.minus", bg: fnColor, fg: .black, size: b) { calc.toggleSign() }
                    key(icon: "percent", bg: fnColor, fg: .black, size: b) { calc.percent() }
                    opKey(.div, size: b)
                }
                HStack(spacing: spacing) {
                    numKey(7, b); numKey(8, b); numKey(9, b); opKey(.mul, size: b)
                }
                HStack(spacing: spacing) {
                    numKey(4, b); numKey(5, b); numKey(6, b); opKey(.sub, size: b)
                }
                HStack(spacing: spacing) {
                    numKey(1, b); numKey(2, b); numKey(3, b); opKey(.add, size: b)
                }
                HStack(spacing: spacing) {
                    // 0 是宽键
                    Button { press(0) } label: {
                        Text("0")
                            .font(.system(size: b * 0.42, weight: .regular))
                            .foregroundColor(.white)
                            .padding(.leading, b * 0.38)
                            .frame(width: b * 2 + spacing, height: b, alignment: .leading)
                            .background(Capsule().fill(numColor))
                    }
                    .buttonStyle(CalcKeyStyle())
                    key(text: ".", bg: numColor, fg: .white, size: b) { calc.dot() }
                    key(icon: "equal", bg: opColor, fg: .white, size: b) {
                        if calc.equals(check: { TimePasscode.check($0) }) {
                            onUnlock()
                        }
                    }
                }
            }
            .frame(width: width)
            .padding(.bottom, max(spacing, geo.safeAreaInsets.bottom > 0 ? 6 : spacing))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .statusBarHidden(false)
    }

    // MARK: 按键

    private func numKey(_ n: Int, _ size: CGFloat) -> some View {
        key(text: "\(n)", bg: numColor, fg: .white, size: size) { press(n) }
    }

    /// 按数字键：输完 4 位正好是密码就直接进入，不用按 =
    private func press(_ n: Int) {
        calc.digit(n)
        if TimePasscode.checkExact(calc.typedDigits) {
            onUnlock()
        }
    }

    private func opKey(_ op: CalcOp, size: CGFloat) -> some View {
        let active = calc.activeOp == op
        return key(icon: op.symbol,
                   bg: active ? .white : opColor,
                   fg: active ? opColor : .white,
                   size: size) { calc.setOp(op) }
    }

    private func key(icon: String? = nil, text: String? = nil, bg: Color, fg: Color, size: CGFloat,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(bg)
                if let icon = icon {
                    Image(systemName: icon)
                        .font(.system(size: size * 0.36, weight: .medium))
                } else if let t = text {
                    Text(t)
                        .font(.system(size: t.count > 1 ? size * 0.36 : size * 0.42, weight: t.count > 1 ? .medium : .regular))
                }
            }
            .foregroundColor(fg)
            .frame(width: size, height: size)
        }
        .buttonStyle(CalcKeyStyle())
    }
}

/// 按下时变亮，和系统计算器一样
private struct CalcKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? 0.25 : 0)
            .animation(.easeOut(duration: configuration.isPressed ? 0 : 0.35), value: configuration.isPressed)
    }
}

// Fixture for wasm-split: two @WasmSplit function modules ("settings", sync; "profile", async) sharing a helper,
// function pointers into split code, witness-table dispatch, a class argument moved across, and main
// dispatching through the vtable of a class that only split code creates. TestHooks.c adds data that main reaches
// without a relocation to it.
import TestHooks
import WasmSplit

@inline(never) func sharedHelper(_ x: Int) -> Int { x &* 31 &+ 7 }  // used by main + splits -> stays main

protocol Shape { func area() -> Int }
struct Square: Shape { var s: Int; @inline(never) func area() -> Int { s &* s &+ sharedHelper(s) } }
struct Circle: Shape { var r: Int; @inline(never) func area() -> Int { 3 &* r &* r } }

@inline(never) func splitShared(_ n: Int) -> Int {  // used by both splits -> chunk
    var acc = 0
    for i in 0..<n { acc &+= sharedHelper(i) ^ i }
    return acc
}

@inline(never) func pairShared(_ n: Int) -> Int {  // used by settings and Report only -> a chunk of its own
    var x = n &* 40503
    for i in 0..<6 { x = (x ^ (x >> 13)) &+ i &* 7 }
    return x
}

@inline(never) func pick(_ i: Int) -> (Int) -> Int {  // closures referenced by table index
    i & 1 == 0 ? { $0 &+ 1 } : { $0 &* 2 }
}

@inline(never) func makeShape(_ n: Int) -> any Shape { n & 1 == 0 ? Square(s: n) : Circle(r: n) }

final class Salt { let value: Int; init(_ value: Int) { self.value = value } }

/// Main calls `value()` through the vtable; `SettingsBox` is only created in the settings module, so its
/// override must move there (its metadata has aliased symbols that only split code references).
class Box { @inline(never) func value() -> Int { 1 } }
final class SettingsBox: Box {
    let n: Int
    init(_ n: Int) { self.n = n }
    @inline(never) override func value() -> Int { n &* 97 &+ 13 }
}
@inline(never) func useBox(_ box: Box) -> Int { box.value() &+ 1 }

@inline(never) func profileOnly(_ n: Int) -> Int { var x = n; for _ in 0..<8 { x = x &* 1_103_515_245 &+ 12345 }; return x }

@inline(never) func settingsOnly(_ n: Int) -> Int {  // keeps the settings module above the small-module warning
    var x = n
    for i in 0..<24 {
        switch (x ^ i) & 15 {
        case 0: x = x &* 3 &+ 0x1f2e
        case 1: x = (x >> 3) ^ 0x5a5a &+ i
        case 2: x = x &* 7919 ^ (x << 5)
        case 3: x = (x &+ 0x3c3c) &* 31 &- i
        case 4: x = x ^ (x >> 7) &* 13 &+ 0x7777
        case 5: x = (x &* 104729) ^ (i &* 977)
        case 6: x = (x << 2) &- (x >> 9) &+ 0x2468
        case 7: x = x &* 65599 ^ 0x1357 &+ (i << 3)
        case 8: x = (x ^ 0x0f0f) &* 2531 &- (x >> 4)
        case 9: x = (x &+ i &* 7) << 1 ^ (x >> 11)
        case 10: x = x &* 48271 &+ 0x6b6b ^ (i << 2)
        case 11: x = (x >> 5) &* 37 &+ (x << 3) ^ 0x4d4d
        default: x = x &* 69069 &+ 0x3a3a ^ (x >> 13)
        }
    }
    return x
}

@WasmSplit
func settings(_ n: Int) -> Int {
    var total = makeShape(n).area() &+ makeShape(n &+ 1).area()
    total &+= splitShared(n) &+ pairShared(n)
    total = pick(n)(total)
    total &+= useBox(SettingsBox(n)) &+ settingsOnly(n)
    total &+= Int(ws_registry_split_value() &+ ws_pair_hi_value() &+ ws_exported_table_value(Int32(truncatingIfNeeded: n)))
    return pick(n &+ 1)(total)
}

@WasmSplit
func profile(_ n: Int, salt: Salt) async -> Int {
    await Task.yield()
    return profileOnly(n) ^ splitShared(n &+ 3) ^ salt.value
}

// A @WasmSplit type erased behind a closure box, the way views are erased behind AnyView: main only calls
// through the box, so `Report`'s code moves into the "Report" module.
protocol Reportable { func value() -> Int }

final class AnyReport {
    let value: () -> Int
    init(_ report: some Reportable) { value = { report.value() } }
}

@inline(never) func reportOnly(_ n: Int) -> Int { var x = n &+ 17; for i in 0..<12 { x = (x &* 31) ^ (i &+ splitShared(3)) }; return x }

@WasmSplit(as: AnyReport.self)
struct Report: Reportable {
    let rows: [Int]
    init(n: Int) { rows = (0..<(n &+ 3)).map(reportOnly) + [pairShared(n)] }
    init?(limit: Int, salt: Salt) { guard limit > 0 else { return nil }; rows = [salt.value, limit] }
    @WasmSplitIgnored init(rows: [Int]) { self.rows = rows }
    @inline(never) func value() -> Int { rows.reduce(0) { $0 &* 7 &+ $1 } }
}

// MARK: Test harness: a manually drained executor, driven from JS.

final class TestExecutor: SerialExecutor {
    func enqueue(_ job: consuming ExecutorJob) { fatalError("unused: jobs arrive through the global hook") }
}
let executor = TestExecutor()

let pending = Int.min
let failed = Int.min + 1
nonisolated(unsafe) var lastResult = pending

/// kind 0: settings(n) through a stored `any WasmSplitLazy`, kind 1: profile(n, salt: n * 7), kind 2: Report(n:),
/// kind 3: Report(limit:salt:) after a prefetch
@_expose(wasm, "start") @_cdecl("start")
func start(_ kind: Int, _ n: Int) {
    ws_test_install_hooks()  // reactors don't run main()
    lastResult = pending
    Task {
        do throws(WasmSplitLoadError) {
            if kind == 0 {
                let settings: any WasmSplitLazy<Int> = $settings(n)
                lastResult = try await settings.make() &+ sharedHelper(n)
            } else if kind == 2 {
                lastResult = try await $Report.call(n: n).value()
            } else if kind == 3 {
                $Report.prefetch()
                lastResult = try await $Report.call(limit: n, salt: Salt(n &* 3))?.value() ?? -1
            } else {
                lastResult = try await $profile.call(n, salt: Salt(n &* 7))
            }
        } catch {
            lastResult = failed
        }
    }
}

@_expose(wasm, "drain") @_cdecl("drain")
func drain() -> Int {
    while let job = ws_test_next_job() {
        unsafeBitCast(job, to: UnownedJob.self).runSynchronously(on: executor.asUnownedSerialExecutor())
    }
    return lastResult
}

@_expose(wasm, "runMain") @_cdecl("runMain")
func runMain(_ n: Int) -> Int { sharedHelper(n) &+ useBox(Box()) &+ Int(ws_registry_sum() &+ ws_pair_next()) }

@main struct Main { static func main() {} }

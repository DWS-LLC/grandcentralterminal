// What this machine is doing: CPU per core, memory, swap, GPU, load. The
// platform mechanics stay in here; `gctd stats` only sees Sample.
//
//   macOS   mach host_processor_info / host_statistics64, sysctl, IOKit
//           (IOAccelerator's PerformanceStatistics: Apple Silicon and AMD)
//   Linux   /proc/stat, /proc/meminfo, /proc/loadavg, /proc/uptime;
//           GPU from /sys/class/drm (AMD, Intel) or nvidia-smi
//
// CPU is a rate, so it takes two reads: a SysStats keeps the last ticks and
// each sample() reports the time since.

import Foundation
#if os(macOS)
import Darwin
import IOKit
#endif

struct Sample {
    var cores: [Double] = []        // 0...1 each
    var cpu: Double = 0             // all cores, 0...1
    var memUsed: UInt64 = 0
    var memTotal: UInt64 = 0
    var swapUsed: UInt64 = 0
    var swapTotal: UInt64 = 0
    var gpu: Double?                // 0...1; nil = no GPU we can read
    var gpuMemUsed: UInt64?
    var gpuMemTotal: UInt64?
    var load: [Double] = []         // 1, 5, 15 minutes
    var uptime: TimeInterval = 0
}

final class SysStats {
    // Per core: (busy, total) ticks at the last sample.
    private var last: [(busy: UInt64, total: UInt64)] = []

    func sample() -> Sample {
        var s = Sample()
        let ticks = Self.coreTicks()
        s.cores = zip(ticks, last.count == ticks.count ? last : ticks.map { _ in (0, 0) }).map { now, was in
            let total = now.total &- was.total
            return total == 0 ? 0 : Double(now.busy &- was.busy) / Double(total)
        }
        s.cpu = s.cores.isEmpty ? 0 : s.cores.reduce(0, +) / Double(s.cores.count)
        last = ticks

        Self.memory(&s)
        Self.gpu(&s)
        s.load = Self.loadAverage()
        s.uptime = Self.uptime()
        return s
    }

    private static func loadAverage() -> [Double] {
        var avg = [Double](repeating: 0, count: 3)
        guard getloadavg(&avg, 3) == 3 else { return [] }
        return avg
    }

#if os(macOS)
    // MARK: macOS

    private static let busyStates = [CPU_STATE_USER, CPU_STATE_SYSTEM, CPU_STATE_NICE]
    private static let gpuClass = "IOAccelerator"
    private static let gpuStats = "PerformanceStatistics"
    private static let gpuBusy = "Device Utilization %"
    private static let gpuMemInUse = "In use system memory"
    private static let gpuMemAlloc = "Alloc system memory"

    private static func coreTicks() -> [(busy: UInt64, total: UInt64)] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }

        let states = Int(CPU_STATE_MAX)
        return (0..<Int(count)).map { cpu in
            let at = cpu * states
            let busy = busyStates.reduce(UInt64(0)) { $0 + UInt64(UInt32(bitPattern: info[at + Int($1)])) }
            let idle = UInt64(UInt32(bitPattern: info[at + Int(CPU_STATE_IDLE)]))
            return (busy, busy + idle)
        }
    }

    // "Used" as Activity Monitor counts it: app (active) + wired + compressed.
    private static func memory(_ s: inout Sample) {
        s.memTotal = sysctlValue("hw.memsize") ?? 0

        var vm = vm_statistics64()
        var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let got = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &size)
            }
        }
        if got == KERN_SUCCESS {
            let page = UInt64(vm_kernel_page_size)
            s.memUsed = (UInt64(vm.active_count) + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * page
        }

        var swap = xsw_usage()
        var len = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &len, nil, 0) == 0 {
            s.swapUsed = swap.xsu_used
            s.swapTotal = swap.xsu_total
        }
    }

    // The first accelerator that reports a utilization; unified memory, so
    // its memory is a share of RAM.
    private static func gpu(_ s: inout Sample) {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(gpuClass), &iter) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iter) }

        var entry = IOIteratorNext(iter)
        while entry != 0 {
            defer {
                IOObjectRelease(entry)
                entry = IOIteratorNext(iter)
            }
            guard let raw = IORegistryEntryCreateCFProperty(entry, gpuStats as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue(),
                  let stats = raw as? [String: Any],
                  let busy = (stats[gpuBusy] as? NSNumber)?.doubleValue else { continue }

            s.gpu = busy / 100
            s.gpuMemUsed = (stats[gpuMemInUse] as? NSNumber)?.uint64Value
            s.gpuMemTotal = (stats[gpuMemAlloc] as? NSNumber)?.uint64Value
            return
        }
    }

    private static func uptime() -> TimeInterval {
        var boot = timeval()
        var len = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boot, &len, nil, 0) == 0 else { return 0 }
        return Date().timeIntervalSince1970 - TimeInterval(boot.tv_sec)
    }

    private static func sysctlValue(_ name: String) -> UInt64? {
        var v: UInt64 = 0
        var len = MemoryLayout<UInt64>.size
        return sysctlbyname(name, &v, &len, nil, 0) == 0 ? v : nil
    }
#else
    // MARK: Linux

    private static let kib: UInt64 = 1024
    private static let drm = "/sys/class/drm"
    private static let nvidiaSMI = ["nvidia-smi", "--query-gpu=utilization.gpu,memory.used,memory.total",
                                    "--format=csv,noheader,nounits"]
    private static let mib: UInt64 = 1 << 20
    // /proc/stat cpuN: user nice system idle iowait irq softirq steal ...
    private static let idleFields: Set<Int> = [3, 4]
    private static let tickFields = 8

    private static func read(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }

    private static func coreTicks() -> [(busy: UInt64, total: UInt64)] {
        guard let stat = read("/proc/stat") else { return [] }

        return stat.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ")
            guard let tag = f.first, tag.hasPrefix("cpu"), tag != "cpu" else { return nil }

            let n = f.dropFirst().prefix(tickFields).compactMap { UInt64($0) }
            let total = n.reduce(0, +)
            let idle = n.enumerated().filter { idleFields.contains($0.offset) }.reduce(UInt64(0)) { $0 + $1.element }
            return (total - idle, total)
        }
    }

    // "Used" as free(1) counts it: total minus available.
    private static func memory(_ s: inout Sample) {
        guard let info = read("/proc/meminfo") else { return }

        var kv = [String: UInt64]()
        for line in info.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 2, let v = UInt64(f[1]) else { continue }
            kv[String(f[0].dropLast())] = v * kib
        }
        s.memTotal = kv["MemTotal"] ?? 0
        s.memUsed = s.memTotal - min(s.memTotal, kv["MemAvailable"] ?? 0)
        s.swapTotal = kv["SwapTotal"] ?? 0
        s.swapUsed = s.swapTotal - min(s.swapTotal, kv["SwapFree"] ?? 0)
    }

    // AMD and Intel say how busy they are in sysfs; NVIDIA only through its tool.
    private static func gpu(_ s: inout Sample) {
        let cards = (try? FileManager.default.contentsOfDirectory(atPath: drm))?.filter { !$0.contains("-") } ?? []
        for card in cards.sorted() {
            let dev = "\(drm)/\(card)/device/"
            guard let busy = read(dev + "gpu_busy_percent").flatMap({ Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { continue }

            s.gpu = busy / 100
            s.gpuMemUsed = read(dev + "mem_info_vram_used").flatMap { UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            s.gpuMemTotal = read(dev + "mem_info_vram_total").flatMap { UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return
        }
        nvidia(&s)
    }

    private static func nvidia(_ s: inout Sample) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = nvidiaSMI
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }

        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let f = out.split(separator: "\n").first?.split(separator: ",").compactMap {
            Double($0.trimmingCharacters(in: .whitespaces))
        } ?? []
        guard p.terminationStatus == 0, f.count == 3 else { return }

        s.gpu = f[0] / 100
        s.gpuMemUsed = UInt64(f[1]) * mib
        s.gpuMemTotal = UInt64(f[2]) * mib
    }

    private static func uptime() -> TimeInterval {
        read("/proc/uptime")?.split(separator: " ").first.flatMap { Double($0) } ?? 0
    }
#endif
}

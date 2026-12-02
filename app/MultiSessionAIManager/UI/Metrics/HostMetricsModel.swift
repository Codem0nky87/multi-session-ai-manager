import SwiftUI
import Foundation
import Observation

enum DiskPressure {
    case unknown, healthy, warning, critical

    var color: Color {
        switch self {
        case .unknown: return .gray
        case .healthy: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }

    var label: String {
        switch self {
        case .unknown: return "Unavailable"
        case .healthy: return "Healthy"
        case .warning: return "Low space"
        case .critical: return "Critical"
        }
    }
}

struct DiskVolume: Decodable, Identifiable {
    var id: String
    var name: String
    var mountPoint: String
    var totalGB: Double
    var usedGB: Double
    /// Available to an ordinary user; excludes filesystem reserved blocks.
    var availableGB: Double?
    var isCriticalMount: Bool?

    var freeGB: Double { max(0, availableGB ?? (totalGB - usedGB)) }

    var freePercent: Double? {
        let usable = usedGB + freeGB
        guard totalGB > 0, usable > 0, usable.isFinite, freeGB.isFinite else { return nil }
        return min(100, max(0, 100 * freeGB / usable))
    }

    var usagePercent: Double? { freePercent.map { 100 - $0 } }

    var pressure: DiskPressure {
        guard let freePercent else { return .unknown }
        if freePercent < 10 { return .critical }
        if freePercent < 20 { return .warning }
        return .healthy
    }
}

struct DiskDeviceTemperature: Decodable, Identifiable {
    var id: String
    var model: String
    var temperature: Double
}

struct PhysicalDisk: Decodable, Identifiable {
    var id: String
    var model: String
    var volumes: [DiskVolume]
    /// SMART temperature in °C when the host service can report it (Linux
    /// hwmon). Optional so payloads from older collectors still decode.
    var temperature: Double?
    /// Hardware capacity and free space attributable to its mounted filesystems.
    /// Pool free space cannot always be attributed to a single physical member.
    var totalGB: Double?
    var availableGB: Double?
}

struct DiskMetrics: Decodable {
    var usagePercent: Double = 0.0
    var totalGB: Double = 0.0
    var usedGB: Double = 0.0
    var disks: [PhysicalDisk] = []
    // Additive fields: nil on collectors before 2.2.
    var platform: String?
    var temperatures: [DiskDeviceTemperature]?
    var physicalDisks: [PhysicalDisk]?

    var hardware: [PhysicalDisk] {
        if let physicalDisks { return physicalDisks }
        // Legacy payloads only identify hardware reliably through sensors.
        // Never relabel an LVM group or the Windows catch-all as a physical disk.
        return deviceTemperatures.map {
            PhysicalDisk(id: $0.id, model: $0.model, volumes: [], temperature: $0.temperature)
        }
    }

    var volumes: [DiskVolume] { disks.flatMap(\.volumes) }

    private var hostPlatform: String {
        if let platform { return platform }
        if volumes.contains(where: { $0.mountPoint.contains(":") }) { return "win32" }
        if disks.contains(where: { $0.id.hasPrefix("disk") && $0.model != "Linux Disk" })
            || volumes.contains(where: { $0.id.hasPrefix("/dev/disk") }) {
            return "darwin"
        }
        return "linux"
    }

    func isCritical(_ volume: DiskVolume) -> Bool {
        if let isCriticalMount = volume.isCriticalMount { return isCriticalMount }
        switch hostPlatform {
        case "win32":
            return volume.mountPoint.replacingOccurrences(of: "/", with: "\\")
                .trimmingCharacters(in: CharacterSet(charactersIn: "\\")).uppercased() == "C:"
        case "darwin": return volume.mountPoint == "/"
        default: return true
        }
    }

    /// Linux watches every real mount; macOS watches / and Windows watches C:\.
    /// Rank by available percentage so a large empty disk cannot hide /data.
    var worstVolume: DiskVolume? {
        volumes.filter { isCritical($0) && $0.freePercent != nil }
            .min { ($0.freePercent ?? 100) < ($1.freePercent ?? 100) }
    }

    var pressure: DiskPressure { worstVolume?.pressure ?? .unknown }
    var displayUsagePercent: Double { worstVolume?.usagePercent ?? usagePercent }

    var deviceTemperatures: [DiskDeviceTemperature] {
        // New collectors resolve physical sensors independently of logical volumes.
        // Keep legacy temperatures usable, deduplicating identical device IDs.
        let candidates = temperatures ?? disks.compactMap { disk -> DiskDeviceTemperature? in
            guard let temperature = disk.temperature else { return nil }
            return DiskDeviceTemperature(id: disk.id, model: disk.model, temperature: temperature)
        }
        var devices: [String: DiskDeviceTemperature] = [:]
        for device in candidates where device.temperature.isFinite && device.temperature > 0 {
            if device.temperature >= (devices[device.id]?.temperature ?? 0) {
                devices[device.id] = device
            }
        }
        return devices.values.sorted {
            $0.temperature == $1.temperature ? $0.id < $1.id : $0.temperature > $1.temperature
        }
    }

    /// Hottest physical disk, or nil when no disk reports a temperature.
    var hottestTemperature: Double? {
        deviceTemperatures.map(\.temperature).max()
    }

    /// Above this the disk tile and gauges turn red; between warm and hot, amber.
    static let hotTemperatureThreshold: Double = 50.0
    static let warmTemperatureThreshold: Double = 40.0

    static func temperatureColor(_ temperature: Double?) -> Color {
        guard let temperature, temperature.isFinite else { return .gray }
        if temperature >= hotTemperatureThreshold { return .red }
        if temperature >= warmTemperatureThreshold { return .orange }
        return .green
    }
}

struct ProcessStat: Identifiable, Decodable {
    let id: String
    let name: String
    let usage: Double
    
    enum CodingKeys: String, CodingKey {
        case id, name, usage
    }
}

struct CPUMetrics: Decodable {
    var temperature: Double = 0.0
    // Collectors already report aggregate usage on a 0...100 scale across all
    // logical cores. Only per-process usage needs normalization by core count.
    var utilization: Double = 0.0
    var loadAverage1m: Double = 0.0
    var loadAverage5m: Double = 0.0
    var loadAverage15m: Double = 0.0
    // Optional so collectors shipped with older apps and macOS still decode.
    var coreCount: Int?
    var loadPerCore: Double?
    var perCoreUsage: [Double]?
    
    var systemUsage: Double = 0.0
    var userUsage: Double = 0.0
    var idleUsage: Double = 0.0
    var efficiencyCoreUsage: Double = 0.0
    var performanceCoreUsage: Double = 0.0
    var uptime: String = ""
    
    var freqAllCores: Int = 0
    var freqEfficiency: Int = 0
    var freqPerformance: Int = 0
    
    var history: [Double] = []
    var topProcesses: [ProcessStat] = []
    var powerWatts: Double?

    var utilizationText: String { Self.formatPercent(utilization) }

    var formattedPower: String? {
        guard let powerWatts, powerWatts.isFinite, powerWatts >= 0 else { return nil }
        return PowerMetrics.formatWatts(powerWatts)
    }

    static func formatPercent(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let percent = min(100, max(0, value))
        return String(format: "%.0f%%", percent.rounded())
    }

    func totalUsagePercent(for process: ProcessStat) -> Double? {
        guard let coreCount, coreCount > 0, process.usage.isFinite else { return nil }
        return min(100, max(0, process.usage / Double(coreCount)))
    }
}

struct MemoryProcessStat: Identifiable, Decodable {
    let id: String
    let pid: Int
    let name: String
    let rssBytes: Double
}

struct MemoryMetrics: Decodable {
    var usagePercent: Double = 0.0
    var total: Double = 0.0
    var used: Double = 0.0
    var app: Double = 0.0
    var wired: Double = 0.0
    var compressed: Double = 0.0
    var free: Double = 0.0
    var swap: Double = 0.0
    var available: Double?
    var cache: Double?
    var topProcesses: [MemoryProcessStat]?
}

/// One graphics card of a host. The host lists every card it has, and
/// `GPUMetrics` itself is the machine's figure made of them all.
struct GPUDevice: Decodable, Equatable {
    /// The card's number on its host, as in "GPU 0".
    var index: Int = 0
    var modelName: String = ""
    var usagePercent: Double = 0.0
    var utilizationAvailable: Bool = false
    var temperature: Double = 0.0
    /// MiB, like `GPUMetrics.memoryUsed`.
    var memoryUsed: Double = 0.0
    var memoryTotal: Double = 0.0
    var powerWatts: Double?

    init(index: Int = 0, modelName: String = "", usagePercent: Double = 0.0,
         utilizationAvailable: Bool = false, temperature: Double = 0.0,
         memoryUsed: Double = 0.0, memoryTotal: Double = 0.0, powerWatts: Double? = nil) {
        self.index = index
        self.modelName = modelName
        self.usagePercent = usagePercent
        self.utilizationAvailable = utilizationAvailable
        self.temperature = temperature
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.powerWatts = powerWatts
    }

    private enum CodingKeys: String, CodingKey {
        case index, modelName, usagePercent, utilizationAvailable, temperature
        case memoryUsed, memoryTotal, powerWatts
    }

    /// A figure a card does not give is left at its default: one odd card must
    /// not cost the host its whole reading.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = (try? container.decodeIfPresent(Int.self, forKey: .index)) ?? 0
        modelName = (try? container.decodeIfPresent(String.self, forKey: .modelName)) ?? ""
        usagePercent = (try? container.decodeIfPresent(Double.self, forKey: .usagePercent)) ?? 0.0
        utilizationAvailable = (try? container.decodeIfPresent(Bool.self, forKey: .utilizationAvailable)) ?? false
        temperature = (try? container.decodeIfPresent(Double.self, forKey: .temperature)) ?? 0.0
        memoryUsed = (try? container.decodeIfPresent(Double.self, forKey: .memoryUsed)) ?? 0.0
        memoryTotal = (try? container.decodeIfPresent(Double.self, forKey: .memoryTotal)) ?? 0.0
        powerWatts = try? container.decodeIfPresent(Double.self, forKey: .powerWatts)
    }

    var formattedLoad: String {
        utilizationAvailable ? CPUMetrics.formatPercent(usagePercent) : "—"
    }

    var formattedTemperature: String {
        temperature.isFinite && temperature > 0 ? String(format: "%.0f°C", temperature) : "—"
    }

    var formattedPower: String {
        PowerMetrics.formatWatts(powerWatts)
    }

    /// "1.0 / 15.9 GiB"; a card that gives no size shows what is in use.
    var formattedMemory: String {
        if memoryTotal > 0 {
            return String(format: "%.1f / %.1f GiB", memoryUsed / 1024, memoryTotal / 1024)
        }
        return memoryUsed > 0 ? String(format: "%.0f MiB", memoryUsed) : "—"
    }
}

struct GPUMetrics: Decodable {
    var usagePercent: Double = 0.0
    var modelName: String = ""
    var cores: Int = 0
    var temperature: Double = 0.0
    var memoryUsed: Double = 0.0
    var memoryTotal: Double = 0.0
    var utilizationAvailable: Bool?
    var powerWatts: Double?
    /// Every card of the host, from a host service that lists them. With more
    /// than one, the figures above are the machine's: the average load, the
    /// hottest card, memory and power added up.
    var devices: [GPUDevice]?

    var hasUtilization: Bool { utilizationAvailable ?? !modelName.isEmpty }

    /// The cards to list one by one: none for a host with a single card, whose
    /// figures above are that card's own.
    var cards: [GPUDevice] {
        guard let devices, devices.count > 1 else { return [] }
        return devices
    }

    var formattedPower: String? {
        guard let powerWatts, powerWatts.isFinite, powerWatts >= 0 else { return nil }
        return PowerMetrics.formatWatts(powerWatts)
    }
}

struct NetworkMetrics: Decodable {
    var downloadSpeed: Double = 0.0
    var uploadSpeed: Double = 0.0
    var downloadString: String = "0 KB/s"
    var uploadString: String = "0 KB/s"
}

struct PowerMetrics: Decodable, Equatable {
    var totalWatts: Double?
    var cpuWatts: Double?
    var gpuWatts: Double?
    var source: String?
    var cpuTdpWatts: Double?
    var gpuTdpWatts: Double?
    var psuCeilingWatts: Double?
    /// Where the power supply figure is from: `system` for the maker's own
    /// figure for this machine, `adapter` for the power adapter a laptop is
    /// plugged into, `estimate` for the formula. Nil from an older host service.
    var psuSource: String?

    var effectivePsuWatts: Double {
        guard let psuCeilingWatts, psuCeilingWatts.isFinite, psuCeilingWatts > 0 else {
            return 850.0
        }
        return psuCeilingWatts
    }

    var hasPower: Bool {
        guard let totalWatts, totalWatts.isFinite, totalWatts >= 0 else { return false }
        return true
    }

    var formattedTotalWatts: String {
        Self.formatWatts(totalWatts)
    }

    init(
        totalWatts: Double? = nil,
        cpuWatts: Double? = nil,
        gpuWatts: Double? = nil,
        source: String? = nil,
        cpuTdpWatts: Double? = nil,
        gpuTdpWatts: Double? = nil,
        psuCeilingWatts: Double? = nil,
        psuSource: String? = nil
    ) {
        self.totalWatts = totalWatts
        self.cpuWatts = cpuWatts
        self.gpuWatts = gpuWatts
        self.source = source
        self.cpuTdpWatts = cpuTdpWatts
        self.gpuTdpWatts = gpuTdpWatts
        self.psuCeilingWatts = psuCeilingWatts
        self.psuSource = psuSource
    }

    enum CodingKeys: String, CodingKey {
        case totalWatts, cpuWatts, gpuWatts, source
        case cpuTdpWatts, gpuTdpWatts, psuCeilingWatts, psuSource
        case cpu_tdp_watts, gpu_tdp_watts, psu_ceiling_watts
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        totalWatts = try container.decodeIfPresent(Double.self, forKey: .totalWatts)
        cpuWatts = try container.decodeIfPresent(Double.self, forKey: .cpuWatts)
        gpuWatts = try container.decodeIfPresent(Double.self, forKey: .gpuWatts)
        source = try container.decodeIfPresent(String.self, forKey: .source)
        cpuTdpWatts = try container.decodeIfPresent(Double.self, forKey: .cpuTdpWatts)
            ?? container.decodeIfPresent(Double.self, forKey: .cpu_tdp_watts)
        gpuTdpWatts = try container.decodeIfPresent(Double.self, forKey: .gpuTdpWatts)
            ?? container.decodeIfPresent(Double.self, forKey: .gpu_tdp_watts)
        psuCeilingWatts = try container.decodeIfPresent(Double.self, forKey: .psuCeilingWatts)
            ?? container.decodeIfPresent(Double.self, forKey: .psu_ceiling_watts)
        psuSource = try container.decodeIfPresent(String.self, forKey: .psuSource)
    }

    static func formatWatts(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        if value >= 100 {
            return String(format: "%.0fW", value.rounded())
        } else {
            return String(format: "%.1fW", value)
        }
    }
}

@MainActor
@Observable
final class HostMetricsModel {
    struct MetricsPayload: Decodable {
        let cpu: CPUMetrics?
        let memory: MemoryMetrics?
        let gpu: GPUMetrics?
        let disk: DiskMetrics?
        let network: NetworkMetrics?
        let power: PowerMetrics?
        let providers: [String: ProviderQuota]?
        let terminalAgents: [TerminalAgentSession]?
        let installedIntegrations: [String]?

        init(
            cpu: CPUMetrics? = nil,
            memory: MemoryMetrics? = nil,
            gpu: GPUMetrics? = nil,
            disk: DiskMetrics? = nil,
            network: NetworkMetrics? = nil,
            power: PowerMetrics? = nil,
            providers: [String: ProviderQuota]? = nil,
            terminalAgents: [TerminalAgentSession]? = nil,
            installedIntegrations: [String]? = nil
        ) {
            self.cpu = cpu
            self.memory = memory
            self.gpu = gpu
            self.disk = disk
            self.network = network
            self.power = power
            self.providers = providers
            self.terminalAgents = terminalAgents
            self.installedIntegrations = installedIntegrations
        }

        enum CodingKeys: String, CodingKey {
            case cpu, memory, gpu, disk, network, power, providers
            case terminalAgents = "terminal_agents"
            case installedIntegrations = "installed_integrations"
        }
    }
    
    var cpu = CPUMetrics()
    var memory = MemoryMetrics()
    var gpu = GPUMetrics()
    var disk = DiskMetrics()
    var network = NetworkMetrics()
    var power = PowerMetrics()
    var pulse = ProviderPulseModel()
    var memoryHistory: [Double] = []
    var gpuHistory: [Double] = []
    var powerHistory: [Double] = []
    var diskVolumeHistory: [String: [Double]] = [:]
    var downloadHistory: [Double] = []
    var uploadHistory: [Double] = []
    var hasNetworkSample = false

    private func history(_ values: [Double], appending value: Double) -> [Double] {
        guard value.isFinite else { return values }
        return Array((values + [value]).suffix(30))
    }
    
    func update(from payload: MetricsPayload) {
        if let newCPU = payload.cpu {
            cpu.temperature = newCPU.temperature
            cpu.utilization = newCPU.utilization
            cpu.history = history(cpu.history, appending: newCPU.utilization)
            
            cpu.loadAverage1m = newCPU.loadAverage1m
            cpu.loadAverage5m = newCPU.loadAverage5m
            cpu.loadAverage15m = newCPU.loadAverage15m
            cpu.coreCount = newCPU.coreCount
            cpu.loadPerCore = newCPU.loadPerCore
            cpu.perCoreUsage = newCPU.perCoreUsage
            cpu.systemUsage = newCPU.systemUsage
            cpu.userUsage = newCPU.userUsage
            cpu.idleUsage = newCPU.idleUsage
            cpu.topProcesses = newCPU.topProcesses
            cpu.uptime = newCPU.uptime
            cpu.powerWatts = newCPU.powerWatts
        }
        if let newMem = payload.memory {
            memory.usagePercent = newMem.usagePercent
            memory.total = newMem.total
            memory.used = newMem.used
            memory.app = newMem.app
            memory.wired = newMem.wired
            memory.compressed = newMem.compressed
            memory.free = newMem.free
            memory.swap = newMem.swap
            memory.available = newMem.available
            memory.cache = newMem.cache
            memory.topProcesses = newMem.topProcesses
            memoryHistory = history(memoryHistory, appending: newMem.usagePercent)
        }
        
        if let newDisk = payload.disk {
            disk = newDisk
            var next: [String: [Double]] = [:]
            for volume in newDisk.volumes {
                if let usage = volume.usagePercent {
                    next[volume.id] = history(diskVolumeHistory[volume.id] ?? [], appending: usage)
                }
            }
            diskVolumeHistory = next
        }

        if let newGpu = payload.gpu {
            gpu.usagePercent = newGpu.usagePercent
            gpu.modelName = newGpu.modelName
            gpu.cores = newGpu.cores
            gpu.temperature = newGpu.temperature
            gpu.memoryUsed = newGpu.memoryUsed
            gpu.memoryTotal = newGpu.memoryTotal
            gpu.utilizationAvailable = newGpu.utilizationAvailable
            gpu.powerWatts = newGpu.powerWatts
            gpu.devices = newGpu.devices
            if newGpu.hasUtilization {
                gpuHistory = history(gpuHistory, appending: newGpu.usagePercent)
            } else {
                gpuHistory = []
            }
        }
        if let newNet = payload.network {
            network.downloadSpeed = newNet.downloadSpeed
            network.uploadSpeed = newNet.uploadSpeed
            network.downloadString = newNet.downloadString
            network.uploadString = newNet.uploadString
            hasNetworkSample = true
            downloadHistory = history(downloadHistory, appending: max(0, newNet.downloadSpeed))
            uploadHistory = history(uploadHistory, appending: max(0, newNet.uploadSpeed))
        }
        if let newPower = payload.power {
            power = newPower
            if let total = newPower.totalWatts, total.isFinite, total >= 0 {
                powerHistory = history(powerHistory, appending: total)
            }
        } else {
            power = PowerMetrics()
        }
        if let provs = payload.providers {
            pulse.update(
                providers: provs,
                terminals: payload.terminalAgents ?? [],
                installedIntegrations: payload.installedIntegrations
            )
        }
    }
}

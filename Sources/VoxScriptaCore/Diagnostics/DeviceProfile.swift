import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// What kind of machine this is, for reading a measurement against.
///
/// Every timing in this project is quoted with the machine that produced it,
/// because a number without one is not a measurement. That rule held for the
/// benchmark harness and nowhere else: the apps measured nothing and reported
/// nothing, so "polish takes about 1.4 seconds per second of audio" — a figure
/// taken on one developer Mac — is quoted to users on five platforms, phones
/// included, and nothing has ever compared it to what actually happened on one.
///
/// ## What this deliberately does not collect
///
/// Nothing that identifies a person or a device. The chip's marketing name,
/// the core count, the installed memory and the thermal state are properties of
/// a *model* of computer, shared by everyone who owns one. There is no serial,
/// no UDID, no advertising identifier, no device name — a device name is often
/// a person's own name — and no account, locale or path.
///
/// That restraint is not politeness. §26 promises no telemetry, the Android
/// manifest declares `RECORD_AUDIO` and nothing else so the claim is checkable
/// from the Play listing, and CI fails the build if `Sources/` so much as names
/// `URLSession`. This type exists to make a report a *person* can read and
/// choose to send; it is not a beacon and must never become one.
public enum DeviceProfile: Sendable {

    /// The chip, as its maker names it.
    ///
    /// `machdep.cpu.brand_string` on macOS, which is what the benchmark harness
    /// has always used. On iOS and iPadOS that key does not exist — it returns
    /// nothing at all — so the model identifier is used instead: `iPhone16,1`
    /// rather than `Apple A17 Pro`. Less pretty, and it is the only answer the
    /// system will give; a reader can map it, and more importantly it
    /// distinguishes an iPhone 12 from an iPhone 17, which is the entire point
    /// of recording it.
    public static var chip: String {
        #if canImport(Darwin)
        if let brand = sysctlString("machdep.cpu.brand_string"), !brand.isEmpty {
            return brand
        }
        // iOS, iPadOS, and the simulator, where the CPU brand is withheld.
        if let machine = sysctlString("hw.machine"), !machine.isEmpty {
            return machine
        }
        return "unknown Apple device"
        #elseif os(Windows)
        // PROCESSOR_IDENTIFIER is set by the system and says, for example,
        // "Intel64 Family 6 Model 154 Stepping 3, GenuineIntel". Coarser than
        // a brand string and available without calling into WinSDK.
        //
        // - Important: never run. There is no Windows toolchain on the
        //   development machine, so this is a thing to check on the first
        //   Windows build rather than something that has been seen to work.
        return ProcessInfo.processInfo.environment["PROCESSOR_IDENTIFIER"]
            ?? "unknown Windows CPU"
        #else
        // /proc/cpuinfo spells the field differently per architecture — "model
        // name" on x86, "Model" on many ARM kernels, and on some neither — so
        // all three are tried and the last resort is honest rather than
        // invented. Moved here from voxscripta-cli, which was the only thing
        // that could answer this question.
        let text = (try? String(contentsOf: URL(filePath: "/proc/cpuinfo"),
                                encoding: .utf8)) ?? ""
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "model name" || key == "model" || key == "cpu model" else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return value }
        }
        return "unknown CPU"
        #endif
    }

    /// Cores available to this process, which is what concurrency is sized from.
    public static var cores: Int { ProcessInfo.processInfo.activeProcessorCount }

    /// Installed memory in bytes.
    ///
    /// Recorded because the phone question is not only "how fast" but "does it
    /// survive": a 0.5B model on a 4 GB device and on a 16 GB device are
    /// different experiments, and a timing from one says nothing about the
    /// other.
    public static var memoryBytes: Int64 { Int64(ProcessInfo.processInfo.physicalMemory) }

    /// How hot the device is, where the system will say.
    ///
    /// Apple-only, and the reason it is here: a phone that polishes a short
    /// recording quickly and a long one slowly has usually not changed its
    /// mind — it has been throttled. A timing taken at `.serious` or
    /// `.critical` is not a measurement of the model, and without this field a
    /// reader cannot tell the two apart.
    public static var thermalState: String? {
        #if canImport(Darwin) && !os(macOS)
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
        #else
        // macOS reports `.nominal` indefinitely whatever the fans are doing, so
        // the field is omitted rather than filled with a value that means
        // nothing. Linux and Windows expose nothing comparable.
        nil
        #endif
    }

    /// One line for a report a person reads.
    public static var summary: String {
        var parts = ["\(chip)", "\(cores) cores",
                     "\(memoryBytes / 1_073_741_824) GB"]
        if let thermalState { parts.append("thermal \(thermalState)") }
        return parts.joined(separator: ", ")
    }

    #if canImport(Darwin)
    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }
    #endif
}

import CoreGraphics
import Foundation
import Metal
import QuartzCore

// Times every effect at its defaults with the app's FXProcessor and Release
// Metal library. Built and run by scripts/fx-bench.sh, never by the tests.
//
// FXBench --input <dir> [--size 1080p|4k|both] [--pace 60|120|none]
//         [--runs N] [--frames N] [--warmup N]

struct Size {
    let label: String
    let width: Int
    let height: Int
}

struct Options {
    var sizes = [Size(label: "1920 × 1080", width: 1920, height: 1080),
                 Size(label: "3840 × 2160", width: 3840, height: 2160)]
    var pace: Double? = 60
    var runs = 3
    var frames = 180
    var warmup = 30
    var input = ""
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("fx-bench: \(message)\n".utf8))
    exit(1)
}

func parse() -> Options {
    var options = Options()
    var args = CommandLine.arguments.dropFirst()
    while let flag = args.popFirst() {
        guard let value = args.popFirst() else { fail("\(flag) needs a value") }
        switch flag {
        case "--size":
            switch value {
            case "1080p": options.sizes = [options.sizes[0]]
            case "4k": options.sizes = [options.sizes[1]]
            case "both": break
            default: fail("--size is 1080p, 4k or both")
            }
        case "--pace":
            if value == "none" {
                options.pace = nil
            } else if let hz = Double(value), hz > 0 {
                options.pace = hz
            } else {
                fail("--pace is a rate in Hz or none")
            }
        case "--runs": options.runs = Int(value) ?? 0
        case "--frames": options.frames = Int(value) ?? 0
        case "--warmup": options.warmup = Int(value) ?? -1
        case "--input": options.input = value
        default: fail("unknown option \(flag)")
        }
    }
    guard options.runs > 0, options.frames > 0, options.warmup >= 0, !options.input.isEmpty else {
        fail("--runs and --frames must be positive, --warmup not negative, --input given")
    }
    return options
}

let options = parse()
guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
    fail("no Metal device")
}

/// The script writes each size's frames as raw BGRA, back to back.
func loadInputs(_ size: Size) -> [MTLTexture] {
    let path = "\(options.input)/testsrc2-\(size.width)x\(size.height).bgra"
    guard let data = FileManager.default.contents(atPath: path) else { fail("missing \(path)") }
    let frameBytes = size.width * size.height * 4
    guard data.count >= frameBytes, data.count % frameBytes == 0 else { fail("\(path) is not whole frames") }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm, width: size.width, height: size.height, mipmapped: false
    )
    // Like a deck's conversion texture or Master's composite: private and
    // rendered into, so the GPU may keep it losslessly compressed.
    descriptor.usage = [.shaderRead, .renderTarget]
    descriptor.storageMode = .private
    guard let commandBuffer = queue.makeCommandBuffer(), let blit = commandBuffer.makeBlitCommandEncoder() else {
        fail("no command buffer")
    }
    var textures: [MTLTexture] = []
    for index in 0..<(data.count / frameBytes) {
        guard let texture = device.makeTexture(descriptor: descriptor),
              let staging = data.withUnsafeBytes({ bytes in
                  device.makeBuffer(bytes: bytes.baseAddress! + index * frameBytes, length: frameBytes,
                                    options: .storageModeShared)
              }) else { fail("out of memory") }
        blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: size.width * 4,
                  sourceBytesPerImage: frameBytes, sourceSize: MTLSize(width: size.width, height: size.height, depth: 1),
                  to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        textures.append(texture)
    }
    blit.endEncoding()
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    return textures
}

struct Sample {
    var gpu: Double
    var cpu: Double
}

/// Draws `count` frames of one chain. Paced frames are committed on schedule
/// and never waited for, as a display link does; GPU times arrive in the
/// completion handlers. Unpaced frames wait for each buffer before the next.
func draw(_ chain: FXChain, with processor: FXProcessor, inputs: [MTLTexture], count: Int,
          frameOffset: inout Int) -> [Sample] {
    var samples = [Sample](repeating: Sample(gpu: .nan, cpu: 0), count: count)
    let lock = NSLock()
    let group = DispatchGroup()
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    let interval = options.pace.map { UInt64(1e9 / $0 * Double(timebase.denom) / Double(timebase.numer)) }
    var due = mach_absolute_time()
    let syntheticStart = CACurrentMediaTime()
    for index in 0..<count {
        if let interval {
            mach_wait_until(due)
            due += interval
        }
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard let commandBuffer = queue.makeCommandBuffer() else { fail("no command buffer") }
        let time = options.pace == nil ? syntheticStart + Double(index) / 60 : CACurrentMediaTime()
        // An effect that reads another deck (Displace) reads the clip four
        // frames on, a second of motion away, as that deck's picture.
        var sources: [Int: MTLTexture] = [:]
        if chain.sourceDecks != 0 {
            let picture = inputs[(frameOffset + index + inputs.count / 2) % inputs.count]
            for deck in 1...4 { sources[deck] = picture }
        }
        // So does one that shows a web page (Browser Source), as the page's picture.
        var pages: [UUID: FXPagePicture] = [:]
        for step in chain.steps {
            guard let page = step.page else { continue }
            pages[page.id] = FXPagePicture(texture: inputs[(frameOffset + index + inputs.count / 2) % inputs.count], revision: 0)
        }
        _ = processor.process(input: inputs[(frameOffset + index) % inputs.count], chain: chain,
                              targetTimestamp: time, commandBuffer: commandBuffer, sources: sources, pages: pages)
        group.enter()
        commandBuffer.addCompletedHandler { buffer in
            let gpu = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            lock.lock()
            samples[index].gpu = buffer.status == .completed ? gpu : .nan
            lock.unlock()
            group.leave()
        }
        commandBuffer.commit()
        let cpu = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6
        lock.lock()
        samples[index].cpu = cpu
        lock.unlock()
        if interval == nil { commandBuffer.waitUntilCompleted() }
    }
    group.wait()
    frameOffset += count
    if samples.contains(where: { $0.gpu.isNaN }) { fail("a command buffer failed") }
    return samples
}

func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    let middle = sorted.count / 2
    return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
}

/// Nearest rank: the ceil(p · n)-th smallest value.
func percentile(_ values: [Double], _ p: Double) -> Double {
    let sorted = values.sorted()
    let rank = Int((p * Double(sorted.count)).rounded(.up))
    return sorted[max(0, min(sorted.count - 1, rank - 1))]
}

func loadAverage() -> String {
    var loads = [Double](repeating: 0, count: 3)
    getloadavg(&loads, 3)
    return String(format: "%.2f", loads[0])
}

func thermal() -> String {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
}

func sysctl(_ name: String) -> String {
    var size = 0
    sysctlbyname(name, nil, &size, nil, 0)
    var buffer = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname(name, &buffer, &size, nil, 0)
    return String(cString: buffer)
}

let cases = FXDefinition.all.map { definition -> (FXDefinition, FXChain) in
    var parameters: [String: FXValue] = [:]
    // Without an address there is no page to show, and uncut, Crop is skipped.
    if definition.webPage != nil { parameters["page"] = .text("file:///page.html") }
    if definition.id == FXDefinition.crop.id { parameters["left"] = .slider(0.25) }
    let chain = FXChain([FXInstance(definition, parameters: parameters)])
    if chain.steps.isEmpty { fail("\(definition.displayName) does nothing at its defaults") }
    return (definition, chain)
}
let inputs = options.sizes.map(loadInputs)
let pipelines = try FXPipelines(device: device, definitions: FXDefinition.all)
let started = Date()
let startLoad = loadAverage()
let startThermal = thermal()

// results[size][case] pools every run's recorded frames.
var results = [[[Sample]]](repeating: [[Sample]](repeating: [], count: cases.count), count: options.sizes.count)
var frameOffset = 0
for run in 1...options.runs {
    for (sizeIndex, size) in options.sizes.enumerated() {
        FileHandle.standardError.write(Data("run \(run)/\(options.runs), \(size.label)\n".utf8))
        for (caseIndex, (_, chain)) in cases.enumerated() {
            // A fresh processor per case and run, like an effect added to an
            // empty chain. Warm-up frames absorb its first allocations.
            let processor = FXProcessor(pipelines: pipelines)
            _ = draw(chain, with: processor, inputs: inputs[sizeIndex], count: options.warmup, frameOffset: &frameOffset)
            results[sizeIndex][caseIndex] += draw(chain, with: processor, inputs: inputs[sizeIndex],
                                                  count: options.frames, frameOffset: &frameOffset)
        }
    }
}

let mode = CGDisplayCopyDisplayMode(CGMainDisplayID())
let refresh = mode.map { String(format: "%.0f Hz", $0.refreshRate) } ?? "unknown"
let dateFormatter = DateFormatter()
dateFormatter.locale = Locale(identifier: "en_US_POSIX")
dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"
var memoryBytes: UInt64 = 0
var memorySize = MemoryLayout<UInt64>.size
sysctlbyname("hw.memsize", &memoryBytes, &memorySize, nil, 0)
let pace = options.pace.map { String(format: "%.0f Hz, not waiting for completion", $0) }
    ?? "none, waiting for each buffer"

print("""
    - Date: \(dateFormatter.string(from: started)), \(Int(Date().timeIntervalSince(started))) s
    - Machine: \(device.name) (\(sysctl("hw.model"))), \(memoryBytes >> 30) GB, \
    \(ProcessInfo.processInfo.operatingSystemVersionString)
    - Main display: \(refresh). Pace: \(pace).
    - \(options.runs) runs × \(options.frames) frames per case and size, \(options.warmup) warm-up frames each.
    - Load average: \(startLoad) at start, \(loadAverage()) at end. Thermal state: \(startThermal) at start, \(thermal()) at end.

    GPU time per frame, median / p95 (ms):

    """)
var header = "| Effect | Category |"
var rule = "| --- | --- |"
for size in options.sizes {
    header += " \(size.label) |"
    rule += " ---: |"
}
print(header)
print(rule)
for (caseIndex, (definition, _)) in cases.enumerated() {
    var row = "| \(definition.displayName) | \(definition.category.rawValue) |"
    for sizeIndex in options.sizes.indices {
        let gpu = results[sizeIndex][caseIndex].map(\.gpu)
        row += String(format: " %.3f / %.3f |", median(gpu), percentile(gpu, 0.95))
    }
    print(row)
}

print("\nCPU time to encode and commit, median / p95 (ms):\n")
print(header)
print(rule)
for (caseIndex, (definition, _)) in cases.enumerated() {
    var row = "| \(definition.displayName) | \(definition.category.rawValue) |"
    for sizeIndex in options.sizes.indices {
        let cpu = results[sizeIndex][caseIndex].map(\.cpu)
        row += String(format: " %.3f / %.3f |", median(cpu), percentile(cpu, 0.95))
    }
    print(row)
}

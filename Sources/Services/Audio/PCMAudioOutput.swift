import AVFoundation
import CoreAudio

/// The Core Audio side of one deck's playback: an engine that pulls samples
/// from the render block and plays them on an output device. Any of these
/// calls can block for as long as Core Audio does, so PCMAudioEngine makes
/// them only on its lifecycle queue.
protocol PCMAudioOutput: AnyObject {
    var isRunning: Bool { get }
    /// Connects the source to the output again and starts it. Aggregate and
    /// multi-output devices can change the hardware format, which
    /// invalidates the previous connection.
    func start() throws
    func stop()
    /// Moves the stopped output to `deviceID`; noErr on success.
    func setDevice(_ deviceID: AudioDeviceID) -> OSStatus
    /// Seconds from render to audible on the current output device.
    func deviceLatency() -> Double
    /// Stops the output and detaches the source. Called once, last; the
    /// engine is freed with the output object.
    func tearDown()
}

/// What PCMAudioEngine gives a new output.
struct PCMAudioOutputRequest {
    let format: AVAudioFormat
    let render: AVAudioSourceNodeRenderBlock
    /// Call on any thread when Core Audio changed the output's
    /// configuration. Returns at once; any restart runs on the lifecycle queue.
    let configurationChanged: () -> Void
}

typealias PCMAudioOutputFactory = (PCMAudioOutputRequest) -> PCMAudioOutput

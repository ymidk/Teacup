import AVFoundation
import MediaToolbox

enum EqualizerPreset: String, CaseIterable, Identifiable {
    case flat = "Flat"
    case bassBoost = "Bass Boost"
    case trebleBoost = "Treble Boost"
    case vocal = "Vocal"
    case loudness = "Loudness"

    var id: Self { self }

    var gains: [Double] {
        switch self {
        case .flat: [0, 0, 0, 0, 0]
        case .bassBoost: [5, 3, 0, 0, 0]
        case .trebleBoost: [0, 0, 0, 3, 5]
        case .vocal: [-2, -1, 3, 3, 0]
        case .loudness: [4, 2, 0, 1, 3]
        }
    }
}

final class EqualizerTap {
    static let frequencies: [Double] = [60, 230, 910, 3_600, 14_000]
    private let gains: [Double]
    private var filters: [Filter] = []
    private var x: [Float] = []
    private var y: [Float] = []
    private var channels = 0
    private var headroom: Float = 1

    private struct Filter {
        let b0: Float
        let b1: Float
        let b2: Float
        let a1: Float
        let a2: Float

        init(frequency: Double, gain: Double, sampleRate: Double) {
            let amplitude = pow(10, gain / 40)
            let angle = 2 * Double.pi * min(frequency, sampleRate * 0.45) / sampleRate
            let alpha = sin(angle) / 2
            let normal = 1 + alpha / amplitude
            b0 = Float((1 + alpha * amplitude) / normal)
            b1 = Float(-2 * cos(angle) / normal)
            b2 = Float((1 - alpha * amplitude) / normal)
            a1 = b1
            a2 = Float((1 - alpha / amplitude) / normal)
        }
    }

    init(_ gains: [Double]) { self.gains = gains }

    private func prepare(_ format: AudioStreamBasicDescription) {
        channels = 0
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mBitsPerChannel == 32, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mSampleRate.isFinite, format.mSampleRate > 0,
              (1...8).contains(format.mChannelsPerFrame) else { return }
        channels = Int(format.mChannelsPerFrame)
        filters = zip(Self.frequencies, gains).compactMap { frequency, gain in
            abs(gain) > 1e-6 ? Filter(frequency: frequency, gain: gain, sampleRate: format.mSampleRate) : nil
        }
        x = Array(repeating: 0, count: channels * filters.count)
        y = Array(repeating: 0, count: channels * filters.count)
        headroom = Float(pow(10, -max(0, gains.max() ?? 0) / 20))
    }

    private func render(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard channels > 0 else { return }
        let bandCount = filters.count
        let gain = headroom
        if bandCount == 0 && gain == 1 { return }
        var firstChannel = 0
        for buffer in UnsafeMutableAudioBufferListPointer(bufferList) {
            let width = Int(buffer.mNumberChannels)
            guard width > 0, firstChannel + width <= channels,
                  let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
            let count = min(frames, Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / width)
            guard count > 0 else { firstChannel += width; continue }
            if bandCount == 0 {
                for i in 0..<(count * width) {
                    data[i] = min(1, max(-1, data[i] * gain))
                }
            } else {
                x.withUnsafeMutableBufferPointer { xBuf in
                    y.withUnsafeMutableBufferPointer { yBuf in
                        filters.withUnsafeBufferPointer { fBuf in
                            for channel in 0..<width {
                                let base = (firstChannel + channel) * bandCount
                                if gain != 1 {
                                    var sample = channel
                                    for _ in 0..<count {
                                        data[sample] *= gain
                                        sample += width
                                    }
                                }
                                for band in 0..<bandCount {
                                    let f = fBuf[band]
                                    let b0 = f.b0, b1 = f.b1, b2 = f.b2, a1 = f.a1, a2 = f.a2
                                    let offset = base + band
                                    var z1 = xBuf[offset]
                                    var z2 = yBuf[offset]
                                    var sample = channel
                                    if band == bandCount - 1 {
                                        for _ in 0..<count {
                                            let value = data[sample]
                                            let output = b0 * value + z1
                                            z1 = b1 * value - a1 * output + z2
                                            z2 = b2 * value - a2 * output
                                            data[sample] = min(1, max(-1, output))
                                            sample += width
                                        }
                                    } else {
                                        for _ in 0..<count {
                                            let value = data[sample]
                                            let output = b0 * value + z1
                                            z1 = b1 * value - a1 * output + z2
                                            z2 = b2 * value - a2 * output
                                            data[sample] = output
                                            sample += width
                                        }
                                    }
                                    xBuf[offset] = abs(z1) < 1e-20 ? 0 : z1
                                    yBuf[offset] = abs(z2) < 1e-20 ? 0 : z2
                                }
                            }
                        }
                    }
                }
            }
            firstChannel += width
        }
    }

    func makeTap() -> MTAudioProcessingTap? {
        let reference = Unmanaged.passRetained(self)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: reference.toOpaque(),
            init: { _, client, storage in storage.pointee = client },
            finalize: { tap in Unmanaged<EqualizerTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                Unmanaged<EqualizerTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue().prepare(format.pointee)
            },
            unprepare: nil,
            process: { tap, frames, _, buffer, outCount, outFlags in
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffer, outFlags, nil, outCount) == noErr else {
                    outCount.pointee = 0
                    return
                }
                Unmanaged<EqualizerTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap))
                    .takeUnretainedValue().render(buffer, frames: Int(outCount.pointee))
            }
        )
        let (status, tap) = Self.createAudioTap(&callbacks, using: MTAudioProcessingTapCreate)
        if status != noErr { reference.release() }
        return tap
    }

    // macOS 15 SDK imports MTAudioProcessingTapCreate's out-parameter as Unmanaged<MTAudioProcessingTap>?,
    // while macOS 26+ audits it as MTAudioProcessingTap?. Overloading on the creator signature handles both.
    private static func createAudioTap(
        _ callbacks: inout MTAudioProcessingTapCallbacks,
        using creator: (CFAllocator?, UnsafePointer<MTAudioProcessingTapCallbacks>,
                        MTAudioProcessingTapCreationFlags, UnsafeMutablePointer<MTAudioProcessingTap?>) -> OSStatus
    ) -> (OSStatus, MTAudioProcessingTap?) {
        var tap: MTAudioProcessingTap?
        let status = creator(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        return (status, tap)
    }

    private static func createAudioTap(
        _ callbacks: inout MTAudioProcessingTapCallbacks,
        using creator: (CFAllocator?, UnsafePointer<MTAudioProcessingTapCallbacks>,
                        MTAudioProcessingTapCreationFlags, UnsafeMutablePointer<Unmanaged<MTAudioProcessingTap>?>) -> OSStatus
    ) -> (OSStatus, MTAudioProcessingTap?) {
        var tap: Unmanaged<MTAudioProcessingTap>?
        let status = creator(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        return (status, tap?.takeRetainedValue())
    }
}

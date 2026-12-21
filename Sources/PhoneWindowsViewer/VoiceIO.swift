import AudioToolbox
import Foundation

/// Apple's voice-processing I/O unit used directly (AVAudioEngine's voice processing fails to
/// initialize on macOS 26.4–27.2 with -10875; this unit works on the same Macs). It plays
/// `render` to the default output and hands back the mic with the echo of that output
/// cancelled, both 48 kHz mono float.
final class VoiceIO {
    private var unit: AudioUnit?
    let render: (UnsafeMutablePointer<Float>, Int) -> Void
    let mic: (UnsafePointer<Float>, Int) -> Void
    private var micBuffer = [Float](repeating: 0, count: 4096)
    private(set) var micCallbacks = 0
    private(set) var renderCallbacks = 0

    init(render: @escaping (UnsafeMutablePointer<Float>, Int) -> Void,
         mic: @escaping (UnsafePointer<Float>, Int) -> Void) {
        self.render = render
        self.mic = mic
    }

    /// nil on success, else a description of the failing step.
    func start() -> String? {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_VoiceProcessingIO,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { return "no voice-processing unit" }
        var u: AudioUnit?
        if let e = check(AudioComponentInstanceNew(comp, &u), "new") { return e }
        guard let u else { return "no unit" }
        unit = u
        var one: UInt32 = 1
        let size32 = UInt32(MemoryLayout<UInt32>.size)
        if let e = check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, size32), "enable input") { return e }
        if let e = check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, size32), "enable output") { return e }
        var fmt = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                              mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                                              mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                              mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        let fsize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        // What we feed the speaker (bus 0, input side) and what we get from the mic (bus 1, output side).
        if let e = check(AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, fsize), "speaker format") { return e }
        if let e = check(AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &fmt, fsize), "mic format") { return e }
        var bypass: UInt32 = 0   // 0: voice processing on
        _ = AudioUnitSetProperty(u, kAUVoiceIOProperty_BypassVoiceProcessing, kAudioUnitScope_Global, 0, &bypass, size32)

        let ref = Unmanaged.passUnretained(self).toOpaque()
        var play = AURenderCallbackStruct(inputProc: { ref, _, _, _, frames, abl in
            let me = Unmanaged<VoiceIO>.fromOpaque(ref).takeUnretainedValue()
            me.renderCallbacks += 1
            let b = UnsafeMutableAudioBufferListPointer(abl!)
            if let p = b[0].mData?.assumingMemoryBound(to: Float.self) { me.render(p, Int(frames)) }
            return noErr
        }, inputProcRefCon: ref)
        if let e = check(AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &play,
                                              UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "render callback") { return e }
        var rec = AURenderCallbackStruct(inputProc: { ref, flags, ts, _, frames, _ in
            let me = Unmanaged<VoiceIO>.fromOpaque(ref).takeUnretainedValue()
            guard let unit = me.unit else { return noErr }
            me.micCallbacks += 1
            let n = Int(frames)
            if me.micBuffer.count < n { return noErr }
            return me.micBuffer.withUnsafeMutableBufferPointer { buf -> OSStatus in
                var abl = AudioBufferList(mNumberBuffers: 1,
                                          mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4),
                                                                mData: UnsafeMutableRawPointer(buf.baseAddress)))
                let s = AudioUnitRender(unit, flags, ts, 1, frames, &abl)
                if s == noErr { me.mic(buf.baseAddress!, n) }
                return s
            }
        }, inputProcRefCon: ref)
        if let e = check(AudioUnitSetProperty(u, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1, &rec,
                                              UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "input callback") { return e }
        if let e = check(AudioUnitInitialize(u), "initialize") { return e }
        if let e = check(AudioOutputUnitStart(u), "start") { return e }
        return nil
    }

    func stop() {
        guard let u = unit else { return }
        AudioOutputUnitStop(u)
        AudioUnitUninitialize(u)
        AudioComponentInstanceDispose(u)
        unit = nil
    }

    private func check(_ s: OSStatus, _ step: String) -> String? {
        s == noErr ? nil : "\(step) failed (\(s))"
    }
}

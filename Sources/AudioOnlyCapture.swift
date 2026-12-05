import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
import Darwin
import Synchronization

/// Audio-only system tap. Never requests screen contents.
/// Using .muted stops tapped app audio from reaching Mac output without
/// changing the user's system volume or muting system-wide alert devices.
final class AudioOnlyCapture {
    enum TapError: LocalizedError {
        case unavailable(String)
        case hardware(String, OSStatus)
        var errorDescription: String? {
            switch self {
            case .unavailable(let reason): return reason
            case .hardware(let stage, let status): return "\(stage) failed (Core Audio status \(status))"
            }
        }
    }

    private let tapName = "Mac to iPhone Audio Only"
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var tapDescription: CATapDescription?
    private var pipe: Pipe?
    private let writerQueue = DispatchQueue(label: "mac-to-iphone.tap.audio.writer", qos: .userInitiated)
    private let pendingBlocks = Atomic<Int>(0)
    private let started = Atomic<Bool>(false)
    private let firstAudio = Atomic<Bool>(false)
    var onFirstAudio: (() -> Void)?
    private(set) var sampleRate = 48_000.0

    private func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private func processObject(_ pid: pid_t) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var qualifier = pid
        var reply = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                          &addr, UInt32(MemoryLayout<pid_t>.size), &qualifier, &size, &reply)
        return status == noErr && reply != AudioObjectID(kAudioObjectUnknown) ? reply : nil
    }

    private func tapFormat() throws -> AudioStreamBasicDescription {
        var addr = address(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let result = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &format)
        guard result == noErr else { throw TapError.hardware("Read tap format", result) }
        return format
    }

    private func tapUID() -> String {
        var addr = address(kAudioTapPropertyUID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let result = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &value)
        return result == noErr ? (value?.takeRetainedValue() as String? ?? tapDescription?.uuid.uuidString ?? "")
                                 : (tapDescription?.uuid.uuidString ?? "")
    }

    func start(writingTo output: Pipe, playOnMac: Bool) throws {
        stop()
        // The menu-bar app may have no Core Audio playback process yet.
        // It does not play sound itself, so a global tap without exclusions
        // is also safe in that case; exclude our playback if macOS knows it.
        let excludedProcesses = processObject(getpid()).map { [$0] } ?? []
        pipe = output
        let tap = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
        tap.name = tapName
        tap.isPrivate = true
        tap.uuid = UUID()
        tap.muteBehavior = playOnMac ? .unmuted : .muted
        tapDescription = tap

        var newTap = AudioObjectID(kAudioObjectUnknown)
        let made = AudioHardwareCreateProcessTap(tap, &newTap)
        guard made == noErr else {
            pipe = nil
            throw TapError.hardware("Create audio-only tap", made)
        }
        tapID = newTap
        do {
            let format = try tapFormat()
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mSampleRate == 48_000,
                  (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
                  format.mBitsPerChannel == 32 else {
                throw TapError.unavailable("Unsupported tap sample format \(format.mSampleRate)Hz / \(format.mFormatID). Expected stereo 48 kHz float32.")
            }
            sampleRate = format.mSampleRate
            let aggregateSettings: [String: Any] = [
                kAudioAggregateDeviceNameKey: tapName + " Aggregate",
                kAudioAggregateDeviceUIDKey: "dev.openair.iphone.tap.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: tapUID(),
                    kAudioSubTapDriftCompensationKey: true
                ]]
            ]
            var aggregate = AudioObjectID(kAudioObjectUnknown)
            let built = AudioHardwareCreateAggregateDevice(aggregateSettings as CFDictionary, &aggregate)
            guard built == noErr else { throw TapError.hardware("Create private audio tap device", built) }
            aggregateID = aggregate

            var callbackID: AudioDeviceIOProcID?
            let callbackStatus = AudioDeviceCreateIOProcIDWithBlock(&callbackID, aggregateID, nil) {
                [weak self] _, inputs, _, _, _ in
                self?.writeInput(inputs)
            }
            guard callbackStatus == noErr, let callbackID else {
                throw TapError.hardware("Create capture callback", callbackStatus)
            }
            ioProc = callbackID
            started.store(true, ordering: .releasing)
            let running = AudioDeviceStart(aggregateID, callbackID)
            guard running == noErr else { throw TapError.hardware("Start capture", running) }
        } catch {
            stop()
            throw error
        }
    }

    /// Safe live toggle: alter the tap's playback behavior instead of
    /// changing macOS output volume. If the device refuses, the UI reports it.
    func setPlayOnMac(_ enabled: Bool) throws {
        guard tapID != AudioObjectID(kAudioObjectUnknown), let tapDescription else { return }
        tapDescription.muteBehavior = enabled ? .unmuted : .muted
        var property = address(kAudioTapPropertyDescription)
        var value = tapDescription
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectSetPropertyData(tapID, &property, 0, nil,
                   UInt32(MemoryLayout<CATapDescription>.size), $0)
        }
        guard status == noErr else {
            tapDescription.muteBehavior = enabled ? .muted : .unmuted
            throw TapError.hardware("Change Mac playback", status)
        }
    }

    private func writeInput(_ list: UnsafePointer<AudioBufferList>) {
        guard started.load(ordering: .acquiring) else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard !buffers.isEmpty else { return }
        // Tap audio uses 48 kHz, 32-bit interleaved or planar stereo PCM.
        // Convert to stereo float32 for the existing FFmpeg input.
        let isPlanar = buffers.count >= 2
        let left = buffers[0]
        guard let pointer = left.mData else { return }
        let right = isPlanar ? buffers[1] : left
        guard let pointerR = right.mData else { return }
        let frames = isPlanar ? min(Int(left.mDataByteSize), Int(right.mDataByteSize)) / 4
                              : Int(left.mDataByteSize) / 8
        guard frames > 0, frames < 200_000 else { return }
        if pendingBlocks.load(ordering: .relaxed) >= 12 { return }
        pendingBlocks.wrappingAdd(1, ordering: .relaxed)
        let l = pointer.assumingMemoryBound(to: Float.self)
        let r = pointerR.assumingMemoryBound(to: Float.self)
        var audio = [Float](repeating: 0, count: frames * 2)
        if isPlanar {
            for i in 0..<frames { audio[2*i] = l[i]; audio[2*i+1] = r[i] }
        } else {
            for i in 0..<(frames * 2) { audio[i] = l[i] }
        }
        if !firstAudio.exchange(true, ordering: .relaxed) { onFirstAudio?() }
        let data = audio.withUnsafeBytes { raw -> Data in
            Data(bytes: raw.baseAddress!, count: raw.count)
        }
        writerQueue.async { [weak self] in
            guard let self else { return }
            defer { self.pendingBlocks.wrappingSubtract(1, ordering: .relaxed) }
            guard self.started.load(ordering: .acquiring), let handle = self.pipe?.fileHandleForWriting else { return }
            try? handle.write(contentsOf: data)
        }
    }

    func stop() {
        started.store(false, ordering: .releasing)
        if let ioProc {
            AudioDeviceStop(aggregateID, ioProc)
            AudioDeviceDestroyIOProcID(aggregateID, ioProc)
        }
        ioProc = nil
        writerQueue.sync {}
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = AudioObjectID(kAudioObjectUnknown)
        tapDescription = nil
        firstAudio.store(false, ordering: .relaxed)
        pipe = nil
    }

    deinit { stop() }
}

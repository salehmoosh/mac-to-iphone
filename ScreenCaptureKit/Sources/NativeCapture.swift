import Foundation
import ScreenCaptureKit
import CoreMedia
import AVFoundation
import Darwin

/// Receives macOS system audio in the main app process so TCC permission
/// belongs to Mac to iPhone, not a separately launched command line helper.
final class NativeAudioCapture: NSObject, SCStreamOutput {
    private var stream: SCStream?
    private var pcmPipe: Pipe?
    private var firstAudio = false
    var onFirstAudio: (() -> Void)?
    private let writeQueue = DispatchQueue(label: "mac-to-iphone.pcm-writer", qos: .userInitiated)
    private var closed = false

    func start(writingTo pipe: Pipe) async throws {
        pcmPipe = pipe
        closed = false
        let available = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = available.displays.first else {
            throw NSError(domain: "MacToiPhone", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No display available for system audio capture"])
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 2
        config.height = 2
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(self, type: .audio,
                    sampleHandlerQueue: DispatchQueue(label: "mac-to-iphone.capture.audio"))
        try stream.addStreamOutput(self, type: .screen,
                    sampleHandlerQueue: DispatchQueue(label: "mac-to-iphone.discard.video"))
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async {
        closed = true
        if let stream { try? await stream.stopCapture() }
        stream = nil
        writeQueue.sync {}
        try? pcmPipe?.fileHandleForWriting.close()
        pcmPipe = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sample.isValid,
              let description = sample.formatDescription else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard format.commonFormat == .pcmFormatFloat32, format.channelCount > 0,
              Int(sample.numSamples) > 0 else { return }
        var requiredBytes = 0
        let sizing = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: &requiredBytes, bufferListOut: nil,
            bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: nil)
        guard (sizing == noErr || sizing == kCMSampleBufferError_ArrayTooSmall),
              requiredBytes >= MemoryLayout<AudioBufferList>.size else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: requiredBytes,
                        alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: requiredBytes)
        var block: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: &requiredBytes,
            bufferListOut: raw.assumingMemoryBound(to: AudioBufferList.self),
            bufferListSize: requiredBytes, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block)
        guard status == noErr,
              let pcm = AVAudioPCMBuffer(pcmFormat: format,
                                  bufferListNoCopy: raw.assumingMemoryBound(to: AudioBufferList.self)),
              let channels = pcm.floatChannelData else { return }
        let frames = Int(sample.numSamples)
        let n = Int(format.channelCount)
        var stereo = [Float](repeating: 0, count: frames * 2)
        if format.isInterleaved {
            let samples = channels[0]
            for i in 0..<frames {
                stereo[2*i] = samples[i*n]
                stereo[2*i+1] = samples[i*n+min(1,n-1)]
            }
        } else {
            let left = channels[0]
            let right = channels[min(1,n-1)]
            for i in 0..<frames {
                stereo[2*i] = left[i]
                stereo[2*i+1] = right[i]
            }
        }
        if !firstAudio {
            firstAudio = true
            onFirstAudio?()
        }
        let data = stereo.withUnsafeBytes { Data($0) }
        writeQueue.async { [weak self] in
            guard let self, !self.closed, let handle = self.pcmPipe?.fileHandleForWriting else { return }
            // Pipe writes run off the real-time ScreenCaptureKit callback.
            // An IOException closes the capture cleanly when the server stops.
            try? handle.write(contentsOf: data)
        }
    }
}

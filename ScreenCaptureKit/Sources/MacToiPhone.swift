import SwiftUI
import AppKit
import Foundation
import CoreImage.CIFilterBuiltins
import Darwin

@MainActor
final class ReceiverService: ObservableObject {
    @Published private(set) var status = "Stopped"
    @Published private(set) var receiverURL: String?
    @Published private(set) var lastMessage = "Ready to stream Mac audio to your iPhone"
    @Published private(set) var needsPermission = false
    @Published var playOnMac = true

    private var task: Process?
    private var outputPipe: Pipe?
    private var pcmPipe: Pipe?
    private var audioCapture: NativeAudioCapture?
    private let macOutput = MacOutputMute()
    private var readBuffer = ""
    private var pendingURL: String?
    private var audioReady = false
    private var session = UUID()

    var isActive: Bool { task?.isRunning == true }
    var canStart: Bool { task == nil }
    var isStreaming: Bool { receiverURL != nil && audioReady }

    func start() {
        guard task == nil else { return }
        guard let resources = Bundle.main.resourceURL else {
            status = "Error"; lastMessage = "App resources missing"; return
        }
        let script = resources.appendingPathComponent("receiver/receiver.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            status = "Error"; lastMessage = "Receiver script is missing"; return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", "-u", script.path]
        proc.currentDirectoryURL = script.deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["RECEIVER_PORT"] = "8766"
        env["RECEIVER_EXTERNAL_PCM"] = "1"
        proc.environment = env

        let output = Pipe()
        let input = Pipe()
        proc.standardOutput = output
        proc.standardError = output
        proc.standardInput = input
        outputPipe = output
        pcmPipe = input
        receiverURL = nil
        pendingURL = nil
        audioReady = false
        needsPermission = false
        status = "Starting"
        lastMessage = "Requesting system audio capture permission…"
        readBuffer = ""
        let id = UUID()
        session = id

        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            guard !bytes.isEmpty else { return }
            let lines = String(decoding: bytes, as: UTF8.self)
            Task { @MainActor [weak self] in
                guard let self, self.session == id else { return }
                self.consume(lines)
            }
        }
        proc.terminationHandler = { [weak self] terminated in
            Task { @MainActor [weak self] in
                guard let self, self.session == id else { return }
                if self.task === terminated { self.finishSession(unexpected: true) }
            }
        }
        do {
            try proc.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            outputPipe = nil
            pcmPipe = nil
            status = "Error"
            lastMessage = "Unable to start audio server: \(error.localizedDescription)"
            return
        }
        task = proc
        let capture = NativeAudioCapture()
        audioCapture = capture
        capture.onFirstAudio = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.session == id else { return }
                self.audioReady = true
                self.publishReadyIfPossible()
            }
        }
        Task { [weak self] in
            do {
                try await capture.start(writingTo: input)
                await MainActor.run {
                    guard let self, self.session == id else { return }
                    if !self.isStreaming {
                        self.status = "Connecting"
                        self.lastMessage = "System audio capture started. Connecting iPhone…"
                    }
                    if !self.playOnMac {
                        self.changeMacOutputMute(shouldMute: true)
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self, self.session == id else { return }
                    self.status = "Permission needed"
                    self.needsPermission = true
                    self.lastMessage = "Audio-only capture could not start. Check System Audio Recording permission, then restart the app if needed. (\(error.localizedDescription))"
                    self.stopBackendPreservingError()
                }
            }
        }
    }

    private func consume(_ chunk: String) {
        readBuffer += chunk
        if readBuffer.count > 24_000 { readBuffer = String(readBuffer.suffix(12_000)) }
        while let boundary = readBuffer.firstIndex(of: "\n") {
            let line = String(readBuffer[..<boundary])
            readBuffer = String(readBuffer[readBuffer.index(after: boundary)...])
            if line.hasPrefix("On your iPhone (same Wi-Fi), open: ") {
                pendingURL = String(line.dropFirst("On your iPhone (same Wi-Fi), open: ".count))
                publishReadyIfPossible()
            } else if line.contains("Address already in use") || line.contains("Traceback") {
                if !line.contains("Preferred port") {
                    status = "Error"
                    lastMessage = "Audio server failed to start. Stop and try again."
                }
            }
        }
    }

    private func publishReadyIfPossible() {
        guard audioReady, let pendingURL else { return }
        receiverURL = pendingURL
        status = "Streaming"
        lastMessage = "Mac audio is streaming. Scan the QR code on your iPhone."
    }

    private func stopBackendPreservingError() {
        let current = task
        task = nil
        session = UUID()
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        outputPipe = nil
        receiverURL = nil
        pendingURL = nil
        audioReady = false
        let capture = audioCapture
        audioCapture = nil
        let input = pcmPipe
        pcmPipe = nil
        do { try macOutput.restore() } catch {
            lastMessage = "Could not restore Mac output mute. Check Sound settings: \(error.localizedDescription)"
        }
        Task {
            await capture?.stop()
            try? input?.fileHandleForWriting.close()
            if current?.isRunning == true { current?.terminate() }
        }
    }

    private func finishSession(unexpected: Bool) {
        stopBackendPreservingError()
        if unexpected && status != "Permission needed" {
            status = "Stopped"
            lastMessage = "Stream ended. Click Start Streaming to reconnect."
        }
    }

    func stop() {
        guard task != nil else { return }
        status = "Stopped"
        lastMessage = "Streaming stopped. Your iPhone link is no longer active."
        needsPermission = false
        stopBackendPreservingError()
    }

    private func changeMacOutputMute(shouldMute: Bool) {
        do {
            if shouldMute { try macOutput.silenceMac() }
            else { try macOutput.restore() }
            lastMessage = shouldMute
                ? "Mac output temporarily muted. iPhone stream continues."
                : "Mac output restored. iPhone stream continues."
        } catch {
            playOnMac = true
            lastMessage = "Mac playback toggle failed: \(error.localizedDescription)"
        }
    }

    func changePlayOnMac(_ enabled: Bool) {
        guard playOnMac != enabled else { return }
        playOnMac = enabled
        if task != nil { changeMacOutputMute(shouldMute: !enabled) }
    }

    func stopOnAppQuit() {
        if let task, task.isRunning { _ = Darwin.kill(task.processIdentifier, SIGTERM) }
        stop()
    }

    func copyLink() {
        guard let receiverURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(receiverURL, forType: .string)
        lastMessage = "Link copied. Keep it private; anyone with it on your Wi-Fi may listen."
    }

    func openPermissions() {
        if let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(settings)
        }
    }
}

struct PairingQR: View {
    let content: String

    private var qr: NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(content.utf8)
        filter.correctionLevel = "M"
        let context = CIContext()
        guard let result = filter.outputImage else { return nil }
        let scaled = result.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 190, height: 190))
    }

    var body: some View {
        if let qr {
            Image(nsImage: qr)
                .interpolation(.none)
                .resizable()
                .frame(width: 190, height: 190)
                .accessibilityLabel("QR code to connect your iPhone")
                .padding(10)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

struct ReceiverControls: View {
    @ObservedObject var receiver: ReceiverService

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: "airplayaudio")
                        .font(.system(size: 32, weight: .medium))
                        .foregroundStyle(.mint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Mac to iPhone SC").font(.title2.bold())
                        Text(receiver.status).foregroundStyle(receiver.needsPermission ? .orange : .secondary)
                    }
                    Spacer()
                    if receiver.isStreaming {
                        Image(systemName: "waveform").foregroundStyle(.mint)
                    }
                }
                Divider()
                Text(receiver.lastMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if receiver.needsPermission {
                    Button("Open macOS Audio Recording Permissions") { receiver.openPermissions() }
                    Text("Allow Mac to iPhone under System Audio Recording, quit and relaunch the app if needed, then click Start.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let link = receiver.receiverURL {
                    HStack(alignment: .center, spacing: 18) {
                        PairingQR(content: link)
                        VStack(alignment: .leading, spacing: 9) {
                            Text("Scan with iPhone Camera").font(.headline)
                            Text("Same Wi-Fi required. Open the QR link in Safari, then tap Connect & Listen.")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Copy iPhone Link") { receiver.copyLink() }
                                .buttonStyle(.borderedProminent)
                            Text("Private pairing link — don't share publicly")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Text(link)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: Binding(
                    get: { receiver.playOnMac },
                    set: { receiver.changePlayOnMac($0) }
                )) {
                    Label("Play audio on Mac too", systemImage: "speaker.wave.2")
                }
                .toggleStyle(.switch)
                .help("Off temporarily mutes Mac output and restores the previous mute state when streaming stops. It affects other Mac sounds too.")
                HStack {
                    if receiver.isActive {
                        Button("Stop Streaming") { receiver.stop() }
                            .tint(.red)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    } else {
                        Button("Start Streaming") { receiver.start() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    }
                }
                Divider()
                Label("Audio captured without saving screen frames • Local Wi-Fi • HTTP is not encrypted", systemImage: "waveform")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(minWidth: 440, idealWidth: 510, maxWidth: 600)
        }
        .frame(minWidth: 460, minHeight: 320)
    }
}

@main
struct IPhoneReceiverApp: App {
    @StateObject private var receiver = ReceiverService()
    init() { MacOutputMute.restoreAfterPreviousCrashIfNeeded() }
    var body: some Scene {
        WindowGroup("Mac to iPhone SC") {
            ReceiverControls(receiver: receiver)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    receiver.stopOnAppQuit()
                }
        }
        .defaultSize(width: 540, height: 435)

        MenuBarExtra("Mac to iPhone SC", systemImage: "airplayaudio") {
            ReceiverControls(receiver: receiver)
            Divider()
            Button("Quit Mac to iPhone SC") {
                receiver.stopOnAppQuit()
                NSApplication.shared.terminate(nil)
            }
        }
        .menuBarExtraStyle(.window)
    }
}

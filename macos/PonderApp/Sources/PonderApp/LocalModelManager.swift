import Foundation

@MainActor
final class LocalModelManager: ObservableObject {
    @Published var isInstalled = false
    @Published var sizeBytes: UInt64 = 0
    @Published var isDownloading = false
    @Published var isRemoving = false
    @Published var downloadStatus = ""
    @Published var isHelperRunning = false
    @Published var helperPort: Int?
    @Published var lastError: String?

    /// Invoked on the MainActor after a download finishes and `isInstalled` has been verified.
    var onDownloadFinished: ((Bool) -> Void)?
    /// Invoked on the MainActor after a model removal finishes and `isInstalled` has been verified.
    var onRemovalFinished: ((Bool) -> Void)?

    private var helperProcess: Process?
    private var downloadProcess: Process?

    let modelsDir: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Ponder/models", isDirectory: true)
    }()

    let vocabFile: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Ponder/vocab.json", isDirectory: false)
    }()

    func helperBinaryURL() -> URL? {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/ponder-local")
        if FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        if let execURL = Bundle.main.executableURL {
            let sibling = execURL.deletingLastPathComponent().appendingPathComponent("ponder-local")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        let homeBin = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/ponder-local")
        if FileManager.default.isExecutableFile(atPath: homeBin.path) {
            return homeBin
        }
        return nil
    }

    func refreshStatus() {
        Task { [weak self] in
            _ = await self?.refreshStatusAsync()
        }
    }

    /// Runs `ponder-local status` and returns the verified `installed` state, or `nil` if
    /// the status check failed to execute, exited non-zero, or returned undecodable output.
    @discardableResult
    func refreshStatusAsync() async -> Bool? {
        guard let bin = helperBinaryURL() else {
            isInstalled = false
            sizeBytes = 0
            lastError = "ponder-local helper binary not found."
            return nil
        }
        let dirPath = modelsDir.path
        let result: Result<LocalModelStatus?, Error> = await Task.detached {
            let proc = Process()
            proc.executableURL = bin
            proc.arguments = ["status", "--models-dir", dirPath]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = Pipe()
            do {
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else {
                    return .success(nil)
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                return .success(try? JSONDecoder().decode(LocalModelStatus.self, from: data))
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let status?):
            if isInstalled != status.installed { isInstalled = status.installed }
            if sizeBytes != status.size_bytes { sizeBytes = status.size_bytes }
            if lastError != nil { lastError = nil }
            return status.installed
        case .success(nil):
            return nil
        case .failure(let error):
            lastError = error.localizedDescription
            return nil
        }
    }

    private final class LineBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = ""
        private var tail = ""
        private let maxTailChars = 4096

        func appendLines(_ chunk: String) -> [String] {
            lock.lock()
            defer { lock.unlock() }
            buffer += chunk
            var out: [String] = []
            while let nl = buffer.firstIndex(of: "\n") {
                out.append(String(buffer[..<nl]))
                buffer.removeSubrange(...nl)
            }
            return out
        }

        func flushRemaining() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            buffer.removeAll(keepingCapacity: false)
            return trimmed.isEmpty ? [] : [trimmed]
        }

        func appendTail(_ chunk: String) {
            lock.lock()
            defer { lock.unlock() }
            tail += chunk
            if tail.count > maxTailChars {
                tail = String(tail.suffix(maxTailChars))
            }
        }

        func currentTail() -> String {
            lock.lock()
            defer { lock.unlock() }
            return tail.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func downloadModel() {
        guard !isDownloading else { return }
        guard let bin = helperBinaryURL() else {
            lastError = "ponder-local helper binary not found."
            return
        }
        isDownloading = true
        downloadStatus = "Downloading Parakeet v3 Core ML (~600 MB)..."
        lastError = nil

        let dirPath = modelsDir.path
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["download", "--models-dir", dirPath]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        downloadProcess = proc

        let outBuf = LineBuffer()
        let errBuf = LineBuffer()

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            guard let chunk = String(data: data, encoding: .utf8) else { return }
            for line in outBuf.appendLines(chunk) {
                if let jsonData = line.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                   let event = obj["event"] as? String
                {
                    let sizeVal = obj["size_bytes"] as? UInt64
                    Task { @MainActor in
                        switch event {
                        case "starting":
                            self?.downloadStatus = "Downloading Parakeet v3 Core ML (~600 MB)..."
                        case "verifying":
                            self?.downloadStatus = "Verifying Core ML model..."
                        case "done":
                            // Treat `done` as progress only; `refreshStatusAsync()` verifies disk state before publishing `isInstalled`.
                            if let bytes = sizeVal { self?.sizeBytes = bytes }
                            self?.downloadStatus = "Verifying Core ML model…"
                        default:
                            break
                        }
                    }
                }
            }
        }

        errPipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            if let s = String(data: data, encoding: .utf8) {
                errBuf.appendTail(s)
            }
        }

        proc.terminationHandler = { [weak self] finished in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let trailingOut = outPipe.fileHandleForReading.readDataToEndOfFile()
            var finalLines: [String] = []
            if !trailingOut.isEmpty, let s = String(data: trailingOut, encoding: .utf8) {
                finalLines.append(contentsOf: outBuf.appendLines(s))
            }
            finalLines.append(contentsOf: outBuf.flushRemaining())

            var doneSizeBytes: UInt64?
            var sawDone = false
            for line in finalLines {
                if let jsonData = line.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                   obj["event"] as? String == "done"
                {
                    sawDone = true
                    doneSizeBytes = obj["size_bytes"] as? UInt64
                }
            }

            let trailingErr = errPipe.fileHandleForReading.readDataToEndOfFile()
            if !trailingErr.isEmpty, let s = String(data: trailingErr, encoding: .utf8) {
                errBuf.appendTail(s)
            }
            let errText = errBuf.currentTail()
            let exitCode = finished.terminationStatus

            Task { @MainActor in
                guard let self, self.downloadProcess === finished else { return }
                if exitCode != 0 {
                    self.downloadProcess = nil
                    self.isDownloading = false
                    self.downloadStatus = ""
                    self.lastError = errText.isEmpty ? "Download failed (exit \(exitCode))." : errText
                    self.onDownloadFinished?(false)
                    return
                }

                if sawDone, let bytes = doneSizeBytes {
                    self.sizeBytes = bytes
                    self.downloadStatus = "Verifying Core ML model…"
                }
                // Require a clean zero-exit, decoded `status` check before publishing `isInstalled`
                // or firing the completion callback so cached values never mask a failed verification.
                let verifiedInstalled = (await self.refreshStatusAsync()) == true
                guard self.downloadProcess === finished else { return }
                self.downloadProcess = nil
                self.isDownloading = false
                if verifiedInstalled {
                    self.downloadStatus = "Installed"
                } else {
                    self.downloadStatus = ""
                    self.lastError = "Download completed but model files could not be verified."
                }
                self.onDownloadFinished?(verifiedInstalled)
            }
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            downloadProcess = nil
            isDownloading = false
            downloadStatus = ""
            lastError = error.localizedDescription
            onDownloadFinished?(false)
        }
    }

    func removeModel() {
        guard !isRemoving else { return }
        stopHelper()
        guard let bin = helperBinaryURL() else {
            lastError = "ponder-local helper binary not found."
            onRemovalFinished?(false)
            return
        }
        isRemoving = true
        lastError = nil
        let dirPath = modelsDir.path
        Task { [weak self] in
            let outcome: (exitCode: Int32, stderr: String, launchError: Error?) = await Task.detached {
                let proc = Process()
                proc.executableURL = bin
                proc.arguments = ["remove", "--models-dir", dirPath]
                proc.standardOutput = Pipe()
                let errPipe = Pipe()
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return (proc.terminationStatus, errText, nil)
                } catch {
                    return (-1, "", error)
                }
            }.value

            guard let self else { return }
            defer { self.isRemoving = false }
            if let launchError = outcome.launchError {
                self.lastError = launchError.localizedDescription
                self.onRemovalFinished?(false)
                return
            }
            if outcome.exitCode != 0 {
                // Refresh on-disk state first so a successful status probe does not overwrite the removal error.
                _ = await self.refreshStatusAsync()
                self.lastError = outcome.stderr.isEmpty
                    ? "Failed to remove local model (exit \(outcome.exitCode))."
                    : outcome.stderr
                self.onRemovalFinished?(false)
                return
            }

            let verifiedInstalled = await self.refreshStatusAsync()
            if verifiedInstalled == false {
                self.sizeBytes = 0
                self.downloadStatus = ""
                self.lastError = nil
                self.onRemovalFinished?(true)
            } else {
                self.lastError = "Local model files could not be verified as removed."
                self.onRemovalFinished?(false)
            }
        }
    }

    private final class ReadyLatch: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private var buffer = ""

        func appendAndFindPort(_ chunk: String) -> Int? {
            lock.lock()
            defer { lock.unlock() }
            if resumed { return nil }
            buffer += chunk
            while let nl = buffer.firstIndex(of: "\n") {
                let line = String(buffer[..<nl])
                buffer.removeSubrange(...nl)
                if let jd = line.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: jd) as? [String: Any],
                   obj["event"] as? String == "ready",
                   let p = obj["port"] as? Int
                {
                    resumed = true
                    buffer.removeAll(keepingCapacity: false)
                    return p
                }
            }
            return nil
        }

        func claimErrorResume() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if resumed { return false }
            resumed = true
            return true
        }
    }

    func ensureHelperRunning() async throws -> URL {
        guard !isRemoving else {
            throw NSError(domain: "PonderLocal", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Local Core ML model is being removed."
            ])
        }
        if let proc = helperProcess, proc.isRunning, let port = helperPort {
            return URL(string: "http://127.0.0.1:\(port)")!
        }
        guard isInstalled else {
            throw NSError(domain: "PonderLocal", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Local Core ML model is not installed. Download it in Settings."
            ])
        }
        guard let bin = helperBinaryURL() else {
            throw NSError(domain: "PonderLocal", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "ponder-local helper binary not found."
            ])
        }

        let dirPath = modelsDir.path
        let vocabPath = vocabFile.path
        let ppid = String(ProcessInfo.processInfo.processIdentifier)

        let proc = Process()
        proc.executableURL = bin
        proc.arguments = [
            "serve",
            "--models-dir", dirPath,
            "--vocab", vocabPath,
            "--port", "0",
            "--parent-pid", ppid
        ]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let latch = ReadyLatch()
        let errBuf = LineBuffer()

        // Continuously drain stderr so a chatty Core ML / Metal process never blocks on a full 64 KB pipe.
        errPipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            if let s = String(data: data, encoding: .utf8) {
                errBuf.appendTail(s)
            }
        }

        helperProcess = proc
        var timeoutTask: Task<Void, Never>?

        let port: Int
        do {
            port = try await withCheckedThrowingContinuation { continuation in
                // Install stdout and termination handlers before proc.run() so fast startup or exit never races.
                outPipe.fileHandleForReading.readabilityHandler = { fh in
                    let data = fh.availableData
                    if data.isEmpty {
                        fh.readabilityHandler = nil
                        return
                    }
                    guard let s = String(data: data, encoding: .utf8) else { return }
                    if let p = latch.appendAndFindPort(s) {
                        continuation.resume(returning: p)
                    }
                }
                proc.terminationHandler = { [weak self] finished in
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    let trailingErr = errPipe.fileHandleForReading.readDataToEndOfFile()
                    if !trailingErr.isEmpty, let s = String(data: trailingErr, encoding: .utf8) {
                        errBuf.appendTail(s)
                    }
                    let errMsg = errBuf.currentTail()
                    Task { @MainActor in
                        guard let self, self.helperProcess === finished else { return }
                        self.isHelperRunning = false
                        self.helperPort = nil
                        self.helperProcess = nil
                    }
                    if latch.claimErrorResume() {
                        continuation.resume(throwing: NSError(domain: "PonderLocal", code: Int(finished.terminationStatus), userInfo: [
                            NSLocalizedDescriptionKey: errMsg.isEmpty ? "Local helper exited unexpectedly." : errMsg
                        ]))
                    }
                }

                do {
                    try proc.run()
                } catch {
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    if latch.claimErrorResume() {
                        continuation.resume(throwing: error)
                    }
                    return
                }

                timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(25))
                    guard !Task.isCancelled else { return }
                    if latch.claimErrorResume() {
                        if proc.isRunning { proc.terminate() }
                        await MainActor.run {
                            guard let self, self.helperProcess === proc else { return }
                            self.isHelperRunning = false
                            self.helperPort = nil
                            self.helperProcess = nil
                        }
                        continuation.resume(throwing: NSError(domain: "PonderLocal", code: 408, userInfo: [
                            NSLocalizedDescriptionKey: "Local Core ML helper timed out while starting."
                        ]))
                    }
                }
            }
        } catch {
            timeoutTask?.cancel()
            if helperProcess === proc {
                helperProcess = nil
                helperPort = nil
                isHelperRunning = false
            }
            throw error
        }
        timeoutTask?.cancel()

        guard !isRemoving, helperProcess === proc, proc.isRunning else {
            if proc.isRunning { proc.terminate() }
            throw NSError(domain: "PonderLocal", code: 499, userInfo: [
                NSLocalizedDescriptionKey: "Local helper was stopped before becoming ready."
            ])
        }
        helperPort = port
        isHelperRunning = true
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    func stopHelper() {
        if let proc = helperProcess, proc.isRunning {
            proc.terminate()
        }
        helperProcess = nil
        helperPort = nil
        isHelperRunning = false
    }

    func cancelDownload() {
        let wasDownloading = isDownloading || downloadProcess != nil
        if let proc = downloadProcess, proc.isRunning {
            proc.terminate()
        }
        downloadProcess = nil
        isDownloading = false
        if wasDownloading {
            onDownloadFinished?(false)
        }
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
    }
}

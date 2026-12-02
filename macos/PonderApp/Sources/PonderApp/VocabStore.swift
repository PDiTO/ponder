import Foundation

/// Where the vocabulary last landed, for the one-word pill on the Vocabulary page.
enum VocabSyncState: Equatable {
    /// Never reached the server this session; edits live in the local file.
    case local
    /// Matches the server.
    case synced
    /// The last push failed; saved locally until the server is back.
    case offline

    var label: String {
        switch self {
        case .local: return "Local"
        case .synced: return "Synced"
        case .offline: return "Offline"
        }
    }

    var detail: String {
        switch self {
        case .local: return "Saved on this Mac. Syncs when the server is reachable."
        case .synced: return "Matches the server, so every Mac uses the same list."
        case .offline: return "Server offline. Pending local changes will push when it returns."
        }
    }
}

@MainActor
final class VocabStore: ObservableObject {
    @Published var config: VocabConfig = .empty
    @Published var syncState: VocabSyncState = .local

    private let fileURL: URL
    private let pendingKey = "ponder.vocabPendingPush"
    private var revision: UInt64 = 0
    private var activeEndpoint: URL?
    private var hasPendingLocalChanges: Bool {
        didSet { UserDefaults.standard.set(hasPendingLocalChanges, forKey: pendingKey) }
    }
    /// Single serialized queue for both reconnect syncs and user edit pushes so
    /// an older PUT can never overtake a newer edit.
    private var syncTask: Task<Void, Never>?

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        fileURL = appSupport.appendingPathComponent("Ponder/vocab.json", isDirectory: false)
        hasPendingLocalChanges = UserDefaults.standard.bool(forKey: pendingKey)
        loadLocal()
    }

    func loadLocal() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(VocabConfig.self, from: data)
        else { return }
        config = decoded
    }

    func saveLocal() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(config) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// Invalidates synced state when the user points Ponder at a different server URL.
    func setActiveEndpoint(_ url: URL?) {
        guard activeEndpoint != url else { return }
        activeEndpoint = url
        if syncState == .synced {
            syncState = .local
        }
    }

    private func markLocalEdit() {
        revision &+= 1
        hasPendingLocalChanges = true
        saveLocal()
    }

    @discardableResult
    func addWord(_ word: String) -> Bool {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if !config.words.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            config.words.append(trimmed)
            config.words.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            markLocalEdit()
            return true
        }
        return false
    }

    @discardableResult
    func removeWord(_ word: String) -> Bool {
        let before = config.words.count
        config.words.removeAll { $0 == word }
        if config.words.count != before {
            markLocalEdit()
            return true
        }
        return false
    }

    @discardableResult
    func setAlias(heard: String, written: String) -> Bool {
        let k = heard.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let v = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, !v.isEmpty else { return false }
        if config.aliases[k] != v {
            config.aliases[k] = v
            markLocalEdit()
            return true
        }
        return false
    }

    @discardableResult
    func removeAlias(key: String) -> Bool {
        if config.aliases.removeValue(forKey: key) != nil {
            markLocalEdit()
            return true
        }
        return false
    }

    func syncFromServer(
        client: TranscriptionClient,
        baseURL: URL,
        localURLProvider: (@MainActor () -> URL?)? = nil
    ) async {
        activeEndpoint = baseURL
        let previous = syncTask
        let task = Task { [weak self] in
            await previous?.value
            guard let self, self.activeEndpoint == baseURL else { return }
            let startRevision = self.revision

            do {
                if self.hasPendingLocalChanges {
                    let snapshot = self.config
                    try await client.pushVocab(snapshot, baseURL: baseURL)
                    guard self.activeEndpoint == baseURL, self.revision == startRevision else { return }
                    self.hasPendingLocalChanges = false
                    self.syncState = .synced
                    if let localURL = localURLProvider?() {
                        try? await client.pushVocab(snapshot, baseURL: localURL)
                    }
                    return
                }

                let remote = try await client.fetchVocab(baseURL: baseURL)
                guard self.activeEndpoint == baseURL, self.revision == startRevision else { return }

                if remote.words.isEmpty && remote.aliases.isEmpty && (!self.config.words.isEmpty || !self.config.aliases.isEmpty) {
                    let snapshot = self.config
                    try await client.pushVocab(snapshot, baseURL: baseURL)
                    guard self.activeEndpoint == baseURL, self.revision == startRevision else { return }
                    self.hasPendingLocalChanges = false
                    self.syncState = .synced
                    if let localURL = localURLProvider?() {
                        try? await client.pushVocab(snapshot, baseURL: localURL)
                    }
                } else {
                    if self.config != remote {
                        self.revision &+= 1
                        self.config = remote
                        self.saveLocal()
                    }
                    self.syncState = .synced
                    // Resolve the live helper URL after saving so a helper that started during the
                    // network fetch receives the updated vocabulary right away.
                    if let localURL = localURLProvider?() {
                        try? await client.pushVocab(remote, baseURL: localURL)
                    }
                }
            } catch {
                guard self.activeEndpoint == baseURL, self.revision == startRevision else { return }
                self.syncState = self.hasPendingLocalChanges ? .offline : .local
            }
        }
        syncTask = task
        await task.value
    }

    /// Serializes rapid vocabulary writes with reconnect syncs so an older request
    /// can never overwrite a newer edit or flip sync status for a different endpoint.
    func enqueuePushEverywhere(
        client: TranscriptionClient,
        serverURL: URL?,
        localURLProvider: (@MainActor () -> URL?)?,
        expectServerSync: Bool
    ) {
        let previous = syncTask
        let targetRevision = revision
        let targetEndpoint = activeEndpoint
        let snapshot = config
        saveLocal()

        syncTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            guard self.revision == targetRevision else { return }

            if let serverURL {
                guard self.activeEndpoint == nil || self.activeEndpoint == serverURL else { return }
                do {
                    try await client.pushVocab(snapshot, baseURL: serverURL)
                    if self.revision == targetRevision, self.activeEndpoint == nil || self.activeEndpoint == serverURL {
                        self.activeEndpoint = serverURL
                        self.hasPendingLocalChanges = false
                        self.syncState = .synced
                    }
                } catch {
                    if self.revision == targetRevision, self.activeEndpoint == nil || self.activeEndpoint == serverURL {
                        self.syncState = .offline
                    }
                }
            } else if self.revision == targetRevision, self.activeEndpoint == targetEndpoint {
                self.syncState = expectServerSync ? .offline : .local
            }

            if let localURL = localURLProvider?() {
                try? await client.pushVocab(snapshot, baseURL: localURL)
            }
        }
    }
}

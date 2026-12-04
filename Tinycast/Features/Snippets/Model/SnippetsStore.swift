import Darwin
import Foundation

@MainActor
@Observable
final class SnippetsStore {
    enum State: Sendable, Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    private(set) var snippets: [StoredSnippet] = []
    private(set) var state: State = .idle
    private(set) var issues: [SnippetRepository.Issue] = []
    private(set) var operationError: String?

    private(set) var snippetsDirectory: URL
    private(set) var extraDirectories: [URL]
    var onSnapshot: ((SnippetRepository.Snapshot) -> Void)?

    private var library: SnippetLibrary
    private let waitBeforeReload: @MainActor (Duration) async throws -> Void
    @ObservationIgnored private var shadowedFiles: [URL] = []
    @ObservationIgnored private var directoryWatchers: [String: DispatchSourceFileSystemObject] = [:]
    @ObservationIgnored private var fileWatchers: [String: DispatchSourceFileSystemObject] = [:]
    @ObservationIgnored private(set) var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var watcherRetryTask: Task<Void, Never>?
    private var generation = 0
    private var watcherGeneration = 0
    private var isStarted = false

    init(
        library: SnippetLibrary = SnippetLibrary(),
        waitBeforeReload: @escaping @MainActor (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.library = library
        self.waitBeforeReload = waitBeforeReload
        snippetsDirectory = library.primary.snippetsDirectory
        extraDirectories = library.extraDirectories
    }

    isolated deinit {
        reloadTask?.cancel()
        watcherRetryTask?.cancel()
        for source in directoryWatchers.values { source.cancel() }
        for source in fileWatchers.values { source.cancel() }
    }

    func start() async {
        guard !isStarted else { return }
        isStarted = true
        await reload(showLoadingState: true)
    }

    func stop() {
        isStarted = false
        generation &+= 1
        reloadTask?.cancel()
        reloadTask = nil
        watcherRetryTask?.cancel()
        watcherRetryTask = nil
        stopWatchers()
    }

    func relocate(to library: SnippetLibrary) async {
        guard library.directories != self.library.directories else { return }
        let movesMainFolder = library.primary.snippetsDirectory != snippetsDirectory
        let wasStarted = isStarted
        stop()
        self.library = library
        snippetsDirectory = library.primary.snippetsDirectory
        extraDirectories = library.extraDirectories
        // Emptied first, so a folder that fails to load leaves no old snippet expanding.
        if movesMainFolder, !snippets.isEmpty || !issues.isEmpty || !shadowedFiles.isEmpty {
            snippets = []
            issues = []
            shadowedFiles = []
            onSnapshot?(SnippetRepository.Snapshot(records: [], issues: []))
        }
        guard wasStarted else { return }
        await start()
    }

    func retry() {
        guard isStarted else { return }
        scheduleReload(after: .zero, showLoadingState: true)
    }

    @discardableResult
    func create(_ snippet: Snippet) async throws -> StoredSnippet {
        let record = try await performMutation { try $0.primary.create(snippet) }
        guard isStarted else { return record }
        var records = snippets.filter { $0.id != record.id }
        records.append(record)
        publishLocal(records: records)
        scheduleReload(after: .zero)
        return record
    }

    @discardableResult
    func importSnippets(_ imported: [Snippet]) async throws -> [StoredSnippet] {
        guard !imported.isEmpty else { return [] }
        let created = try await performMutation { try $0.primary.create(imported) }
        guard isStarted else { return created }
        let createdIDs = Set(created.map(\.id))
        publishLocal(records: snippets.filter { !createdIDs.contains($0.id) } + created)
        scheduleReload(after: .zero)
        return created
    }

    @discardableResult
    func save(_ record: StoredSnippet) async throws -> StoredSnippet {
        let saved = try await performMutation {
            try $0.repository(owning: record.fileURL).save(
                record.snippet,
                fileURL: record.fileURL,
                expectedRevision: record.sourceRevision)
        }
        guard isStarted else { return saved }
        var records = snippets.filter { $0.id != saved.id }
        records.append(saved)
        publishLocal(records: records)
        scheduleReload(after: .zero)
        return saved
    }

    func delete(id: StoredSnippet.ID) async throws {
        guard let record = record(id: id) else {
            throw SnippetRepository.RepositoryError.fileNotFound(URL(fileURLWithPath: id))
        }
        try await performMutation {
            try $0.repository(owning: record.fileURL).delete(
                fileURL: record.fileURL,
                expectedRevision: record.sourceRevision)
        }
        guard isStarted else { return }
        publishLocal(records: snippets.filter { $0.id != id })
        scheduleReload(after: .zero)
    }

    // MARK: - Sync

    /// The main folder's bytes by file name; nil unless the store is running and has listed.
    func syncedFiles() async -> [String: Data]? {
        guard isStarted, state == .ready else { return nil }
        let repository = library.primary
        return await Task.detached(priority: .utility) { try? repository.files() }.value
    }

    func syncedFile(named name: String) async -> Data? {
        guard isStarted else { return nil }
        let url = snippetsDirectory.appendingPathComponent(name)
        return await Task.detached(priority: .utility) { try? Data(contentsOf: url) }.value
    }

    /// Writes and trashes what another Mac changed; false when the folder refused.
    func applySynced(_ files: [String: Data], trashing names: Set<String>) async -> Bool {
        guard isStarted else { return false }
        let succeeded =
            (try? await performMutation { try $0.primary.apply(writing: files, trashing: names) }) != nil
        scheduleReload(after: .zero)
        return succeeded
    }

    func setAside(_ name: String) async -> Bool {
        guard isStarted else { return false }
        let succeeded = (try? await performMutation { try $0.primary.setAside(fileName: name) }) != nil
        scheduleReload(after: .zero)
        return succeeded
    }

    func record(id: StoredSnippet.ID) -> StoredSnippet? {
        snippets.first(where: { $0.id == id })
    }

    /// A disabled snippet is off everywhere, so the browser lists exactly what the launcher does.
    func browserRows(matching query: String) -> [StoredSnippet] {
        let query = query.trimmingCharacters(in: .whitespaces)
        let matches = snippets.filter { record in
            record.snippet.isEnabled
                && (query.isEmpty
                    || record.snippet.name.localizedCaseInsensitiveContains(query)
                    || record.snippet.keyword?.localizedCaseInsensitiveContains(query) == true)
        }
        return matches.filter(\.snippet.isPinned) + matches.filter { !$0.snippet.isPinned }
    }

    private enum RepositoryResult<Value: Sendable>: Sendable {
        case success(Value)
        case failure(SnippetRepository.RepositoryError)
    }

    private func performMutation<Value: Sendable>(
        _ operation: @escaping @Sendable (SnippetLibrary) throws -> Value
    ) async throws -> Value {
        reloadTask?.cancel()
        reloadTask = nil
        generation &+= 1
        let library = library

        let result = await Task.detached(priority: .utility) {
            do {
                return RepositoryResult.success(try operation(library))
            } catch let error as SnippetRepository.RepositoryError {
                return RepositoryResult.failure(error)
            } catch {
                return RepositoryResult.failure(
                    .io(
                        fileURL: library.primary.snippetsDirectory,
                        message: error.localizedDescription))
            }
        }.value

        switch result {
        case .success(let value):
            operationError = nil
            return value
        case .failure(let error):
            operationError = error.localizedDescription
            throw error
        }
    }

    private func reload(showLoadingState: Bool) async {
        guard isStarted else { return }
        generation &+= 1
        let loadGeneration = generation
        if showLoadingState { state = .loading }
        let library = library

        let result = await Task.detached(priority: .utility) {
            do {
                return RepositoryResult.success(try library.load())
            } catch let error as SnippetRepository.RepositoryError {
                return RepositoryResult.failure(error)
            } catch {
                return RepositoryResult.failure(
                    .io(
                        fileURL: library.primary.snippetsDirectory,
                        message: error.localizedDescription))
            }
        }.value

        guard isStarted, loadGeneration == generation else { return }
        switch result {
        case .success(let snapshot):
            apply(snapshot)
        case .failure(let error):
            state = .failed(error.localizedDescription)
            scheduleWatcherRetry()
        }
    }

    private func publishLocal(records: [StoredSnippet]) {
        apply(
            SnippetRepository.Snapshot(
                records: records.sorted(by: SnippetRepository.recordOrder),
                issues: issues,
                shadowedFiles: shadowedFiles))
    }

    private func apply(_ snapshot: SnippetRepository.Snapshot) {
        guard isStarted else { return }
        let isUnchanged =
            state == .ready
            && snippets == snapshot.records
            && issues == snapshot.issues
            && shadowedFiles == snapshot.shadowedFiles
        if !isUnchanged {
            snippets = snapshot.records
            issues = snapshot.issues
            shadowedFiles = snapshot.shadowedFiles
            state = .ready
            onSnapshot?(snapshot)
        }
        if syncWatchers(with: snapshot) {
            scheduleReload(after: .milliseconds(150))
        }
    }

    private func scheduleReload(after delay: Duration, showLoadingState: Bool = false) {
        guard isStarted else { return }
        reloadTask?.cancel()
        reloadTask = Task { [weak self, waitBeforeReload] in
            if delay != .zero {
                do {
                    try await waitBeforeReload(delay)
                } catch {
                    return
                }
            }
            guard let self, self.isStarted, !Task.isCancelled else { return }
            await self.reload(showLoadingState: showLoadingState)
        }
    }

    private func syncWatchers(with snapshot: SnippetRepository.Snapshot) -> Bool {
        guard isStarted else { return false }
        watcherRetryTask?.cancel()
        watcherRetryTask = nil

        var changed = false
        let directoryPaths = library.directories.map(\.standardizedFileURL.path)
        for path in directoryPaths where directoryWatchers[path] == nil {
            changed = armDirectoryWatcher(path: path) || changed
        }

        // A folder that failed to list is an issue too, and its directory watcher covers it.
        let desiredPaths = snapshot.fileIDs.subtracting(directoryPaths)
        for path in Array(fileWatchers.keys) where !desiredPaths.contains(path) {
            fileWatchers.removeValue(forKey: path)?.cancel()
            changed = true
        }
        for path in desiredPaths where fileWatchers[path] == nil {
            changed = armFileWatcher(path: path) || changed
        }

        // Retry while anything is unwatched; a failed file watcher blinds us like a missing one.
        let isBlind =
            directoryPaths.contains { directoryWatchers[$0] == nil }
            || desiredPaths.contains { fileWatchers[$0] == nil }
        if isBlind {
            scheduleWatcherRetry()
        }
        return changed
    }

    @discardableResult
    private func armDirectoryWatcher(path: String) -> Bool {
        let descriptor = Darwin.open(path, O_EVTONLY)
        guard descriptor >= 0 else { return false }

        let installedGeneration = watcherGeneration
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke],
            queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleDirectoryEvent(path: path, generation: installedGeneration)
            }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        directoryWatchers[path] = source
        source.resume()
        return true
    }

    @discardableResult
    private func armFileWatcher(path: String) -> Bool {
        let descriptor = Darwin.open(path, O_EVTONLY)
        guard descriptor >= 0 else { return false }

        let installedGeneration = watcherGeneration
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke],
            queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleFileEvent(path: path, generation: installedGeneration)
            }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        fileWatchers[path] = source
        source.resume()
        return true
    }

    private func handleDirectoryEvent(path: String, generation installedGeneration: Int) {
        guard isStarted, installedGeneration == watcherGeneration,
            let events = directoryWatchers[path]?.data
        else { return }

        if !events.isDisjoint(with: [.delete, .rename, .revoke]) {
            stopWatchers()
        }
        noteFilesystemChange()
    }

    private func handleFileEvent(path: String, generation installedGeneration: Int) {
        guard isStarted, installedGeneration == watcherGeneration,
            let source = fileWatchers[path]
        else { return }

        if !source.data.isDisjoint(with: [.delete, .rename, .revoke]) {
            fileWatchers.removeValue(forKey: path)?.cancel()
        }
        noteFilesystemChange()
    }

    private func noteFilesystemChange() {
        generation &+= 1
        scheduleReload(after: .milliseconds(150))
    }

    private func stopWatchers() {
        watcherGeneration &+= 1
        for source in directoryWatchers.values { source.cancel() }
        directoryWatchers.removeAll()
        for source in fileWatchers.values { source.cancel() }
        fileWatchers.removeAll()
    }

    private func scheduleWatcherRetry() {
        guard isStarted, watcherRetryTask == nil else { return }
        watcherRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            guard let self, self.isStarted, !Task.isCancelled else { return }
            self.watcherRetryTask = nil
            await self.reload(showLoadingState: false)
        }
    }
}

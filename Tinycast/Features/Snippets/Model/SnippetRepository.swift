import Foundation

struct SnippetRepository: Sendable {
    /// Holds no state beyond the `NSLock` every access already goes through.
    private final class DirectoryLock: @unchecked Sendable {
        private let lock = NSLock()

        func withLock<Value>(
            _ operation: () throws(RepositoryError) -> Value
        ) throws(RepositoryError) -> Value {
            lock.lock()
            defer { lock.unlock() }
            return try operation()
        }
    }

    /// `locks` is only ever read or written inside `lock.withLock`, which is the whole guarantee.
    private final class DirectoryLockTable: @unchecked Sendable {
        private let lock = NSLock()
        private var locks: [String: DirectoryLock] = [:]

        func directoryLock(for directory: URL) -> DirectoryLock {
            let identity = canonicalIdentity(for: directory)
            return lock.withLock {
                if let existing = locks[identity] { return existing }
                let directoryLock = DirectoryLock()
                locks[identity] = directoryLock
                return directoryLock
            }
        }

        private func canonicalIdentity(for directory: URL) -> String {
            let fileManager = FileManager.default
            var existingAncestor = directory.standardizedFileURL
            var missingComponents: [String] = []

            while !fileManager.fileExists(atPath: existingAncestor.path) {
                let parent = existingAncestor.deletingLastPathComponent()
                guard parent.path != existingAncestor.path else { break }
                missingComponents.append(existingAncestor.lastPathComponent)
                existingAncestor = parent
            }

            var resolved = existingAncestor.resolvingSymlinksInPath().standardizedFileURL
            for component in missingComponents.reversed() {
                resolved.appendPathComponent(component, isDirectory: true)
            }
            return resolved.standardizedFileURL.path
        }
    }

    private static let directoryLocks = DirectoryLockTable()

    enum Mutation: Sendable {
        case save
        case delete
    }

    struct MutationHooks: Sendable {
        var beforeRevalidation: @Sendable (Mutation, URL) -> Void = { _, _ in }
    }

    struct Snapshot: Sendable, Equatable {
        let records: [StoredSnippet]
        let issues: [Issue]
        /// Extra-folder files a snippet ahead of them hides; still on disk, so still watched.
        var shadowedFiles: [URL] = []

        /// Every file still on disk: one that fails to parse is mid-edit, not deleted.
        var fileIDs: Set<StoredSnippet.ID> {
            Set(records.map(\.id) + issues.map(\.id) + shadowedFiles.map(\.standardizedFileURL.path))
        }
    }

    struct Issue: Identifiable, Sendable, Equatable {
        let fileURL: URL
        let message: String

        var id: String { fileURL.standardizedFileURL.path }
    }

    enum RepositoryError: Error, LocalizedError, Sendable, Equatable {
        case conflict(
            fileURL: URL,
            expected: SnippetSourceRevision,
            actual: SnippetSourceRevision?
        )
        case fileNotFound(URL)
        case invalidFileLocation(URL)
        case io(fileURL: URL, message: String)

        var errorDescription: String? {
            switch self {
            case .conflict(let fileURL, _, _):
                return String(
                    localized: """
                        The snippet changed on disk. Reload it before saving or deleting. \
                        (\(fileURL.lastPathComponent))
                        """)
            case .fileNotFound(let fileURL):
                return String(localized: "The snippet file no longer exists. (\(fileURL.lastPathComponent))")
            case .invalidFileLocation(let fileURL):
                return String(
                    localized: "The snippet file is outside this Tinycast channel. (\(fileURL.path))")
            case .io(let fileURL, let message):
                return String(localized: "Could not access \(fileURL.path): \(message)")
            }
        }
    }

    let bundleIdentifier: String
    let channelDirectory: URL
    let snippetsDirectory: URL

    private let directoryLock: DirectoryLock
    private let mutationHooks: MutationHooks

    init(
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "com.abueammar.tinycast",
        applicationSupportRoot: URL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0],
        snippetsDirectory: URL? = nil,
        mutationHooks: MutationHooks = MutationHooks()
    ) {
        let channelDirectory = applicationSupportRoot.appendingPathComponent(
            bundleIdentifier,
            isDirectory: true)
        self.init(
            bundleIdentifier: bundleIdentifier,
            channelDirectory: channelDirectory,
            snippetsDirectory: snippetsDirectory
                ?? channelDirectory.appendingPathComponent("Snippets", isDirectory: true),
            mutationHooks: mutationHooks)
    }

    private init(
        bundleIdentifier: String, channelDirectory: URL, snippetsDirectory: URL,
        mutationHooks: MutationHooks
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.channelDirectory = channelDirectory
        self.snippetsDirectory = snippetsDirectory
        directoryLock = Self.directoryLocks.directoryLock(for: snippetsDirectory)
        self.mutationHooks = mutationHooks
    }

    /// The same channel over another folder, which is how an extra folder is read.
    func reading(_ directory: URL) -> SnippetRepository {
        SnippetRepository(
            bundleIdentifier: bundleIdentifier, channelDirectory: channelDirectory,
            snippetsDirectory: directory, mutationHooks: mutationHooks)
    }

    /// Symlinks resolved, so one folder reached by two paths is still one folder.
    var directoryIdentity: String {
        snippetsDirectory.standardizedFileURL.resolvingSymlinksInPath().path
    }

    func owns(_ fileURL: URL) -> Bool {
        let parent = fileURL.standardizedFileURL.deletingLastPathComponent()
        return parent.resolvingSymlinksInPath().path == directoryIdentity
    }

    func load() throws(RepositoryError) -> Snapshot {
        try directoryLock.withLock { () throws(RepositoryError) -> Snapshot in
            try mappedError(at: snippetsDirectory) {
                try ensureSnippetsDirectory()
                let files = try markdownFiles(in: snippetsDirectory)
                var records: [StoredSnippet] = []
                var issues: [Issue] = []

                for fileURL in files {
                    do {
                        let content = try String(contentsOf: fileURL, encoding: .utf8)
                        let snippet = try SnippetMarkdownSerializer.parse(
                            content: content,
                            fileURL: fileURL)
                        records.append(
                            StoredSnippet(
                                fileURL: fileURL,
                                snippet: snippet,
                                sourceRevision: SnippetSourceRevision(content: content)))
                    } catch {
                        issues.append(Issue(fileURL: fileURL, message: error.localizedDescription))
                    }
                }

                records.sort(by: Self.recordOrder)
                issues.sort { $0.fileURL.path < $1.fileURL.path }
                return Snapshot(records: records, issues: issues)
            }
        }
    }

    func create(_ snippet: Snippet) throws(RepositoryError) -> StoredSnippet {
        try directoryLock.withLock { () throws(RepositoryError) -> StoredSnippet in
            try mappedError(at: snippetsDirectory) {
                try ensureSnippetsDirectory()
                return try createUnlocked(snippet)
            }
        }
    }

    func create(_ snippets: [Snippet]) throws(RepositoryError) -> [StoredSnippet] {
        try directoryLock.withLock { () throws(RepositoryError) -> [StoredSnippet] in
            try mappedError(at: snippetsDirectory) {
                try ensureSnippetsDirectory()
                var created: [StoredSnippet] = []
                do {
                    for snippet in snippets {
                        created.append(try createUnlocked(snippet))
                    }
                    return created
                } catch {
                    for record in created.reversed() {
                        try? FileManager.default.removeItem(at: record.fileURL)
                    }
                    throw error
                }
            }
        }
    }

    func save(
        _ snippet: Snippet,
        fileURL: URL,
        expectedRevision: SnippetSourceRevision
    ) throws(RepositoryError) -> StoredSnippet {
        try directoryLock.withLock { () throws(RepositoryError) -> StoredSnippet in
            try mappedError(at: fileURL) {
                let fileURL = try validatedFileURL(fileURL)
                let content = SnippetMarkdownSerializer.serialize(snippet)
                return try coordinatedMutation(at: fileURL, options: .forReplacing) { coordinatedURL in
                    mutationHooks.beforeRevalidation(.save, coordinatedURL)
                    let mutationURL = try validatedFileURL(coordinatedURL)
                    let actualRevision = try revision(at: mutationURL)
                    guard actualRevision == expectedRevision else {
                        throw RepositoryError.conflict(
                            fileURL: fileURL,
                            expected: expectedRevision,
                            actual: actualRevision)
                    }
                    try Data(content.utf8).write(to: mutationURL, options: .atomic)
                    return StoredSnippet(
                        fileURL: fileURL,
                        snippet: snippet,
                        sourceRevision: SnippetSourceRevision(content: content))
                }
            }
        }
    }

    func delete(
        fileURL: URL,
        expectedRevision: SnippetSourceRevision
    ) throws(RepositoryError) {
        try directoryLock.withLock { () throws(RepositoryError) in
            try mappedError(at: fileURL) {
                let fileURL = try validatedFileURL(fileURL)
                try coordinatedMutation(at: fileURL, options: .forDeleting) { coordinatedURL in
                    mutationHooks.beforeRevalidation(.delete, coordinatedURL)
                    let mutationURL = try validatedFileURL(coordinatedURL)
                    let actualRevision = try revision(at: mutationURL)
                    guard actualRevision == expectedRevision else {
                        throw RepositoryError.conflict(
                            fileURL: fileURL,
                            expected: expectedRevision,
                            actual: actualRevision)
                    }
                    try FileManager.default.removeItem(at: mutationURL)
                }
            }
        }
    }

    // MARK: - Sync

    /// Each snippet file's bytes by file name, which is a snippet's identity across Macs.
    func files() throws(RepositoryError) -> [String: Data] {
        try directoryLock.withLock { () throws(RepositoryError) -> [String: Data] in
            try mappedError(at: snippetsDirectory) {
                var files: [String: Data] = [:]
                for fileURL in try markdownFiles(in: snippetsDirectory) {
                    files[fileURL.lastPathComponent] = try Data(contentsOf: fileURL)
                }
                return files
            }
        }
    }

    func write(fileName: String, contents: Data) throws(RepositoryError) {
        try directoryLock.withLock { () throws(RepositoryError) in
            let fileURL = snippetsDirectory.appendingPathComponent(fileName)
            try mappedError(at: fileURL) {
                try ensureSnippetsDirectory()
                let fileURL = try validatedFileURL(fileURL)
                try coordinatedMutation(at: fileURL, options: .forReplacing) { coordinatedURL in
                    try contents.write(to: try validatedFileURL(coordinatedURL), options: .atomic)
                }
            }
        }
    }

    func apply(writing files: [String: Data], trashing names: Set<String>) throws(RepositoryError) {
        for (name, contents) in files { try write(fileName: name, contents: contents) }
        for name in names { try trash(fileName: name) }
    }

    /// Deleted on another Mac, so it goes to the Trash here rather than vanishing.
    func trash(fileName: String) throws(RepositoryError) {
        try directoryLock.withLock { () throws(RepositoryError) in
            let fileURL = snippetsDirectory.appendingPathComponent(fileName)
            try mappedError(at: fileURL) {
                let fileURL = try validatedFileURL(fileURL)
                guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
                try coordinatedMutation(at: fileURL, options: .forDeleting) { coordinatedURL in
                    try FileManager.default.trashItem(
                        at: try validatedFileURL(coordinatedURL), resultingItemURL: nil)
                }
            }
        }
    }

    /// Moves a file to the next free name beside it, so a different one can take its name.
    func setAside(fileName: String) throws(RepositoryError) {
        try directoryLock.withLock { () throws(RepositoryError) in
            let fileURL = snippetsDirectory.appendingPathComponent(fileName)
            try mappedError(at: fileURL) {
                let fileURL = try validatedFileURL(fileURL)
                let base = fileURL.deletingPathExtension().lastPathComponent
                var suffix = 2
                var destination = snippetsDirectory.appendingPathComponent("\(base)-\(suffix).md")
                while FileManager.default.fileExists(atPath: destination.path) {
                    suffix += 1
                    destination = snippetsDirectory.appendingPathComponent("\(base)-\(suffix).md")
                }
                try coordinatedMutation(at: fileURL, options: .forMoving) { coordinatedURL in
                    try FileManager.default.moveItem(
                        at: try validatedFileURL(coordinatedURL), to: destination)
                }
            }
        }
    }

    /// Only has to guarantee the folder exists; intermediates cover the channel directory too.
    private func ensureSnippetsDirectory() throws {
        try FileManager.default.createDirectory(
            at: snippetsDirectory, withIntermediateDirectories: true)
    }

    private func markdownFiles(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        .filter { $0.pathExtension.lowercased() == "md" }
        .filter(Self.isLoadableFile)
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // Keeps a directory or device node named `*.md` out; only non-files pay for resolving.
    private static func isLoadableFile(_ url: URL) -> Bool {
        if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { return true }
        return
            (try? url.resolvingSymlinksInPath()
            .resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private func createUnlocked(_ snippet: Snippet) throws -> StoredSnippet {
        let content = SnippetMarkdownSerializer.serialize(snippet)
        var suffix = 1

        while true {
            let fileURL = uniqueFileURL(
                for: snippet.name,
                suffix: suffix,
                in: snippetsDirectory)
            do {
                try writeNewFileAtomically(Data(content.utf8), to: fileURL)
                return StoredSnippet(
                    fileURL: fileURL,
                    snippet: snippet,
                    sourceRevision: SnippetSourceRevision(content: content))
            } catch {
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    suffix += 1
                    continue
                }
                throw error
            }
        }
    }

    private func writeNewFileAtomically(_ data: Data, to fileURL: URL) throws {
        let temporaryURL = fileURL.deletingLastPathComponent().appendingPathComponent(
            ".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporaryURL, options: .atomic)
            try FileManager.default.moveItem(at: temporaryURL, to: fileURL)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    private func uniqueFileURL(for name: String, suffix: Int, in directory: URL) -> URL {
        let base = SnippetMarkdownSerializer.slug(for: name)
        let filename = suffix == 1 ? "\(base).md" : "\(base)-\(suffix).md"
        return directory.appendingPathComponent(filename)
    }

    private func validatedFileURL(_ fileURL: URL) throws -> URL {
        let standardized = fileURL.standardizedFileURL
        guard owns(standardized), standardized.pathExtension.lowercased() == "md" else {
            throw RepositoryError.invalidFileLocation(fileURL)
        }
        return standardized
    }

    private func revision(at fileURL: URL) throws -> SnippetSourceRevision {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw RepositoryError.fileNotFound(fileURL)
        }
        let content = try String(contentsOf: fileURL, encoding: .utf8)
        return SnippetSourceRevision(content: content)
    }

    static func recordOrder(_ lhs: StoredSnippet, _ rhs: StoredSnippet) -> Bool {
        let comparison = lhs.snippet.name.localizedCaseInsensitiveCompare(rhs.snippet.name)
        if comparison != .orderedSame { return comparison == .orderedAscending }
        return lhs.id < rhs.id
    }

    private func coordinatedMutation<Value>(
        at fileURL: URL,
        options: NSFileCoordinator.WritingOptions,
        _ mutation: (URL) throws -> Value
    ) throws -> Value {
        let fileCoordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var result: Result<Value, Error>?
        fileCoordinator.coordinate(
            writingItemAt: fileURL,
            options: options,
            error: &coordinationError
        ) { coordinatedURL in
            result = Result { try mutation(coordinatedURL) }
        }
        if let result { return try result.get() }
        if let coordinationError { throw coordinationError }
        throw CocoaError(.fileWriteUnknown)
    }

    private func mappedError<Value>(
        at fileURL: URL,
        _ operation: () throws -> Value
    ) throws(RepositoryError) -> Value {
        do {
            return try operation()
        } catch let error as RepositoryError {
            throw error
        } catch {
            throw .io(fileURL: fileURL, message: error.localizedDescription)
        }
    }

}

/// The main snippets folder with the extra ones behind it, where an earlier folder wins.
struct SnippetLibrary: Sendable {
    /// What the folders ahead of one already hold, which a later snippet cannot take over.
    private struct Claims {
        private var fileNames: Set<String> = []
        private var names: Set<String> = []
        private var keywords: Set<String> = []

        func cover(_ record: StoredSnippet) -> Bool {
            fileNames.contains(Self.fileName(of: record)) || names.contains(Self.name(of: record))
                || Self.keyword(of: record).map(keywords.contains) == true
        }

        mutating func insert(_ records: [StoredSnippet]) {
            for record in records {
                fileNames.insert(Self.fileName(of: record))
                names.insert(Self.name(of: record))
                if let keyword = Self.keyword(of: record) { keywords.insert(keyword) }
            }
        }

        private static func fileName(of record: StoredSnippet) -> String {
            record.fileURL.lastPathComponent.lowercased()
        }

        private static func name(of record: StoredSnippet) -> String {
            record.snippet.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        private static func keyword(of record: StoredSnippet) -> String? {
            guard let keyword = record.snippet.keyword else { return nil }
            let value = SnippetKeywordPolicy.Keyword(snippetID: record.id, value: keyword).value
            return value.isEmpty ? nil : value
        }
    }

    let primary: SnippetRepository
    let extras: [SnippetRepository]

    init(primary: SnippetRepository = SnippetRepository(), extraDirectories: [URL] = []) {
        self.primary = primary
        var seen: Set<String> = [primary.directoryIdentity]
        extras = extraDirectories.map(primary.reading)
            .filter { seen.insert($0.directoryIdentity).inserted }
    }

    var extraDirectories: [URL] { extras.map(\.snippetsDirectory) }
    var directories: [URL] { [primary.snippetsDirectory] + extraDirectories }

    /// An extra folder that cannot be listed is reported and skipped; only the main one throws.
    func load() throws(SnippetRepository.RepositoryError) -> SnippetRepository.Snapshot {
        let main = try primary.load()
        var records = main.records
        var issues = main.issues
        var shadowedFiles: [URL] = []
        var claims = Claims()
        claims.insert(records)

        for extra in extras {
            do {
                let loaded = try extra.load()
                let kept = loaded.records.filter { !claims.cover($0) }
                shadowedFiles += loaded.records.filter(claims.cover).map(\.fileURL)
                records += kept
                issues += loaded.issues
                claims.insert(kept)
            } catch {
                issues.append(.init(fileURL: extra.snippetsDirectory, message: error.localizedDescription))
            }
        }

        records.sort(by: SnippetRepository.recordOrder)
        issues.sort { $0.fileURL.path < $1.fileURL.path }
        return .init(records: records, issues: issues, shadowedFiles: shadowedFiles)
    }

    /// The folder a file sits in; an unknown one falls to the main folder, which refuses it.
    func repository(owning fileURL: URL) -> SnippetRepository {
        extras.first { $0.owns(fileURL) } ?? primary
    }
}

import Foundation
import Synchronization
import Testing

@testable import Tinycast

extension SnippetsTests {
    private typealias Repository = SnippetRepository

    @Test func channelLibrariesStartEmptyAndInitializeIndependently() throws {
        let scratch = try ScratchDirectory("snippet-channels")
        let stable = Repository(
            bundleIdentifier: "com.abueammar.tinycast", applicationSupportRoot: scratch.url)
        let beta = Repository(
            bundleIdentifier: "com.abueammar.tinycast.beta", applicationSupportRoot: scratch.url)
        let dev = Repository(
            bundleIdentifier: "com.abueammar.tinycast.dev", applicationSupportRoot: scratch.url)
        let first = try stable.load()

        #expect(Set([stable.snippetsDirectory, beta.snippetsDirectory, dev.snippetsDirectory]).count == 3)
        #expect(first.records.isEmpty)
        #expect(first.issues.isEmpty)
        #expect(FileManager.default.fileExists(atPath: stable.snippetsDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: dev.snippetsDirectory.path))
        #expect(try stable.load().records.isEmpty)
    }

    @Test func chosenFolderKeepsRecordsOutsideTheDefaultLibrary() throws {
        let scratch = try ScratchDirectory("snippet-chosen-folder")
        let standard = Repository(
            bundleIdentifier: "com.abueammar.tinycast", applicationSupportRoot: scratch.url)
        let folder = scratch.url.appending(path: "dotfiles/snippets", directoryHint: .isDirectory)
        let chosen = Repository(
            bundleIdentifier: standard.bundleIdentifier, applicationSupportRoot: scratch.url,
            snippetsDirectory: folder)
        let signOff = try chosen.create(Snippet(name: "Sign-off", text: "Thanks"))

        #expect(
            signOff.fileURL.deletingLastPathComponent().standardizedFileURL.path
                == folder.standardizedFileURL.path)
        #expect(try standard.load().records.isEmpty)
        #expect(try chosen.load().records.count == 1)
    }

    @Test func malformedFilesAreReportedAndStillCountAsPresent() throws {
        let scratch = try ScratchDirectory("snippet-partial-load")
        let repository = Repository(
            bundleIdentifier: "com.example.partial", applicationSupportRoot: scratch.url)
        let valid = try repository.create(Snippet(name: "Valid", text: "Body"))
        let invalid = repository.snippetsDirectory.appending(path: "invalid.md")
        try "---\nname: unquoted\n---\nBody".write(to: invalid, atomically: true, encoding: .utf8)

        let snapshot = try repository.load()
        #expect(snapshot.records.map(\.snippet.name) == ["Valid"])
        #expect(snapshot.issues.map(\.id) == [invalid.standardizedFileURL.path])
        #expect(snapshot.fileIDs == [valid.id, invalid.standardizedFileURL.path])
    }

    @Test func markdownSymlinksLoadAndMarkdownDirectoriesAreIgnored() throws {
        let scratch = try ScratchDirectory("snippet-nonregular")
        let repository = Repository(
            bundleIdentifier: "com.example.partial", applicationSupportRoot: scratch.url)
        let valid = try repository.create(Snippet(name: "Valid", text: "Body"))
        let directory = repository.snippetsDirectory.appending(path: "folder.md", directoryHint: .isDirectory)
        let link = repository.snippetsDirectory.appending(path: "linked.md")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: valid.fileURL)

        let snapshot = try repository.load()
        #expect(!snapshot.fileIDs.contains(directory.standardizedFileURL.path))
        #expect(snapshot.records.contains { $0.id == link.standardizedFileURL.path })
    }

    @Test func importingDuplicateNamesKeepsBothMarkdownFiles() throws {
        let scratch = try ScratchDirectory("snippet-batch")
        let repository = Repository(bundleIdentifier: "com.example.crud", applicationSupportRoot: scratch.url)
        let imported = try repository.create([
            Snippet(name: "Imported", text: "One"), Snippet(name: "Imported", text: "Two", keyword: "!two")
        ])

        #expect(imported.map(\.fileURL.lastPathComponent) == ["imported.md", "imported-2.md"])
        #expect(try repository.load().records.filter { $0.snippet.name == "Imported" }.count == 2)
    }

    @Test func creatingAnExistingSlugAllocatesAnotherFilename() throws {
        let scratch = try ScratchDirectory("snippet-slugs")
        let repository = Repository(bundleIdentifier: "com.example.crud", applicationSupportRoot: scratch.url)
        let first = try repository.create(Snippet(name: "Same", text: "One"))
        let second = try repository.create(Snippet(name: "Same", text: "Two"))

        #expect(first.fileURL.lastPathComponent == "same.md")
        #expect(second.fileURL.lastPathComponent == "same-2.md")
    }

    @Test func changingAFrontmatterNameDoesNotChangePathIdentity() throws {
        let scratch = try ScratchDirectory("snippet-save")
        let repository = Repository(bundleIdentifier: "com.example.crud", applicationSupportRoot: scratch.url)
        let first = try repository.create(Snippet(name: "Same", text: "One"))
        let odd = repository.snippetsDirectory.appending(path: "unrelated-filename.md")
        try SnippetMarkdownSerializer.serialize(Snippet(name: "Frontmatter Name", text: "Odd"))
            .write(to: odd, atomically: true, encoding: .utf8)
        #expect(
            try repository.load().records.contains {
                $0.id == odd.path && $0.snippet.name == "Frontmatter Name"
            })

        let saved = try repository.save(
            Snippet(name: "Renamed in Frontmatter", text: "Saved"),
            fileURL: first.fileURL, expectedRevision: first.sourceRevision)

        #expect(saved.id == first.id)
        #expect(try repository.load().records.filter { $0.id == first.id }.count == 1)
        let renamed = repository.snippetsDirectory.appending(path: "renamed-in-frontmatter.md")
        #expect(!FileManager.default.fileExists(atPath: renamed.path))
    }

    @Test func anExternalRenameReplacesPathIdentityAndDeleteKeepsTheRenamedFile() throws {
        let scratch = try ScratchDirectory("snippet-external-rename")
        let repository = Repository(bundleIdentifier: "com.example.crud", applicationSupportRoot: scratch.url)
        let first = try repository.create(Snippet(name: "Same", text: "One"))
        let second = try repository.create(Snippet(name: "Same", text: "Two"))
        let renamed = repository.snippetsDirectory.appending(path: "external-rename.md")
        try FileManager.default.moveItem(at: second.fileURL, to: renamed)

        let snapshot = try repository.load()
        #expect(!snapshot.records.contains { $0.id == second.id })
        #expect(snapshot.records.contains { $0.id == renamed.path })

        try repository.delete(fileURL: first.fileURL, expectedRevision: first.sourceRevision)
        #expect(!FileManager.default.fileExists(atPath: first.fileURL.path))
        #expect(FileManager.default.fileExists(atPath: renamed.path))
        #expect(throws: Repository.RepositoryError.fileNotFound(first.fileURL)) {
            try repository.delete(fileURL: first.fileURL, expectedRevision: first.sourceRevision)
        }
    }

    @Test func savingOutsideTheLibraryIsRejected() throws {
        let scratch = try ScratchDirectory("snippet-outside")
        let repository = Repository(bundleIdentifier: "com.example.crud", applicationSupportRoot: scratch.url)
        let saved = try repository.create(Snippet(name: "Renamed in Frontmatter", text: "Saved"))
        let outside = scratch.url.appending(path: "outside.md")

        #expect(throws: Repository.RepositoryError.invalidFileLocation(outside.standardizedFileURL)) {
            try repository.save(saved.snippet, fileURL: outside, expectedRevision: saved.sourceRevision)
        }
    }

    enum FileMutation: Sendable { case save, delete }

    @Test(arguments: [FileMutation.save, .delete])
    func anExternalEditRejectsStaleRevisions(_ mutation: FileMutation) throws {
        let scratch = try ScratchDirectory("snippet-stale")
        let repository = Repository(bundleIdentifier: "com.example.crud", applicationSupportRoot: scratch.url)
        let original = try repository.create(Snippet(name: "Same", text: "One"))
        let saved = try repository.save(
            Snippet(name: "Renamed in Frontmatter", text: "Saved"),
            fileURL: original.fileURL, expectedRevision: original.sourceRevision)
        try "External change".write(to: saved.fileURL, atomically: true, encoding: .utf8)

        #expect(
            throws: Repository.RepositoryError.conflict(
                fileURL: saved.fileURL, expected: saved.sourceRevision,
                actual: .init(content: "External change"))
        ) {
            switch mutation {
            case .save:
                _ = try repository.save(
                    saved.snippet, fileURL: saved.fileURL, expectedRevision: saved.sourceRevision)
            case .delete:
                try repository.delete(fileURL: saved.fileURL, expectedRevision: saved.sourceRevision)
            }
        }
    }

    @Test(arguments: 0..<25)
    func concurrentInitializationKeepsBothCommittedFiles(_ index: Int) async throws {
        let scratch = try ScratchDirectory("snippet-init-\(index)")
        let repository = Repository(
            bundleIdentifier: "com.example.concurrent-init", applicationSupportRoot: scratch.url)
        async let first = Self.create(Snippet(name: "First", text: "One"), in: repository)
        async let second = Self.create(Snippet(name: "Second", text: "Two"), in: repository)
        let records = try await [first, second]

        #expect(records.count == 2)
        #expect(records.allSatisfy { FileManager.default.fileExists(atPath: $0.fileURL.path) })
    }

    @Test func concurrentOwnersPermitOneSaveAtTheSameRevision() async throws {
        let scratch = try ScratchDirectory("snippet-owner-race")
        let first = Repository(
            bundleIdentifier: "com.example.concurrent-save", applicationSupportRoot: scratch.url)
        let second = Repository(
            bundleIdentifier: "com.example.concurrent-save", applicationSupportRoot: scratch.url)
        let saved = try first.create(Snippet(name: "Race", text: "Original"))
        async let winner = Self.save("First", editing: saved, in: first)
        async let competitor = Self.save("Second", editing: saved, in: second)
        let results = await [winner, competitor]
        #expect(results.filter(\.succeeded).count == 1)
        #expect(results.filter(\.conflicted).count == 1)
    }

    @Test(arguments: 0..<20)
    func directAndSymlinkedLibrariesShareRevisionCoordination(_ index: Int) async throws {
        let scratch = try ScratchDirectory("snippet-alias-\(index)")
        let target = scratch.url.appending(path: "physical-support", directoryHint: .isDirectory)
        let link = scratch.url.appending(path: "symlinked-support", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let direct = Repository(
            bundleIdentifier: "com.example.symlink-save-\(index)", applicationSupportRoot: target)
        let aliased = Repository(bundleIdentifier: direct.bundleIdentifier, applicationSupportRoot: link)
        let aliasedRecord = try aliased.create(Snippet(name: "Alias Race", text: "Original"))
        let directRecord = try #require(
            direct.load().records.first {
                $0.fileURL.lastPathComponent == aliasedRecord.fileURL.lastPathComponent
            })

        async let directSave = Self.save("Direct \(index)", editing: directRecord, in: direct)
        async let aliasedSave = Self.save("Symlinked \(index)", editing: aliasedRecord, in: aliased)
        let results = await [directSave, aliasedSave]
        #expect(results.filter(\.succeeded).count == 1)
        #expect(results.filter(\.conflicted).count == 1)
    }

    @Test func coordinatedSaveAndDeleteRevalidateAtTheMutationBoundary() throws {
        let scratch = try ScratchDirectory("snippet-boundary")
        let name = "com.example.mutation-boundary"
        let repository = Repository(bundleIdentifier: name, applicationSupportRoot: scratch.url)
        let original = try repository.create(Snippet(name: "Boundary", text: "Original"))
        let writes = Mutex<[String]>([])
        let competing = Repository(
            bundleIdentifier: name, applicationSupportRoot: scratch.url,
            mutationHooks: .init(beforeRevalidation: { mutation, file in
                let text =
                    switch mutation {
                    case .save: "External before save"
                    case .delete: "External before delete"
                    }
                if (try? Data(text.utf8).write(to: file, options: .atomic)) != nil {
                    writes.withLock { $0.append(text) }
                }
            }))
        #expect(
            throws: Repository.RepositoryError.conflict(
                fileURL: original.fileURL, expected: original.sourceRevision,
                actual: .init(content: "External before save"))
        ) {
            try competing.save(
                Snippet(name: "Boundary", text: "Tinycast edit"), fileURL: original.fileURL,
                expectedRevision: original.sourceRevision)
        }
        #expect(try String(contentsOf: original.fileURL, encoding: .utf8) == "External before save")

        let reloaded = try #require(repository.load().records.first { $0.id == original.id })
        #expect(
            throws: Repository.RepositoryError.conflict(
                fileURL: reloaded.fileURL.standardizedFileURL, expected: reloaded.sourceRevision,
                actual: .init(content: "External before delete"))
        ) {
            try competing.delete(fileURL: reloaded.fileURL, expectedRevision: reloaded.sourceRevision)
        }
        #expect(FileManager.default.fileExists(atPath: reloaded.fileURL.path))
        #expect(try String(contentsOf: reloaded.fileURL, encoding: .utf8) == "External before delete")
        #expect(writes.withLock { $0 } == ["External before save", "External before delete"])
    }

    @Test func extraFoldersLoadBehindTheMainFolderWhichIsNeverReadTwice() throws {
        let scratch = try ScratchDirectory("snippet-extra")
        let main = Repository(bundleIdentifier: "com.example.extra", applicationSupportRoot: scratch.url)
        let extra = scratch.url.appending(path: "team", directoryHint: .isDirectory)
        let library = SnippetLibrary(primary: main, extraDirectories: [main.snippetsDirectory, extra, extra])
        let own = try library.primary.create(Snippet(name: "Own", text: "Mine"))
        let shared = try Self.write(Snippet(name: "Shared", text: "Theirs"), as: "shared.md", in: extra)

        let snapshot = try library.load()
        #expect(library.extraDirectories == [extra])
        #expect(snapshot.records.map(\.id) == [own.id, shared.path])
        #expect(snapshot.shadowedFiles.isEmpty)
    }

    @Test func mainFolderWinsAFileNameNameOrKeywordCollision() throws {
        let scratch = try ScratchDirectory("snippet-extra-collisions")
        let main = Repository(bundleIdentifier: "com.example.extra", applicationSupportRoot: scratch.url)
        let extra = scratch.url.appending(path: "team", directoryHint: .isDirectory)
        let library = SnippetLibrary(primary: main, extraDirectories: [extra])
        let alpha = try main.create(Snippet(name: "Alpha", text: "Main", keyword: "!a"))
        let hidden = [
            try Self.write(Snippet(name: "Other", text: "File name"), as: "alpha.md", in: extra),
            try Self.write(Snippet(name: "ALPHA", text: "Name"), as: "name.md", in: extra),
            try Self.write(Snippet(name: "Gamma", text: "Keyword", keyword: "!A"), as: "keyword.md", in: extra)
        ]
        let delta = try Self.write(
            Snippet(name: "Delta", text: "Kept", keyword: "!d"), as: "delta.md", in: extra)

        let snapshot = try library.load()
        #expect(snapshot.records.map(\.id) == [alpha.id, delta.path])
        let hiddenIDs = Set(hidden.map(\.standardizedFileURL.path))
        #expect(Set(snapshot.shadowedFiles.map(\.standardizedFileURL.path)) == hiddenIDs)
        #expect(snapshot.fileIDs.isSuperset(of: hiddenIDs))
    }

    @Test func anEarlierExtraFolderWinsAndAHiddenSnippetClaimsNothing() throws {
        let scratch = try ScratchDirectory("snippet-extra-order")
        let main = Repository(bundleIdentifier: "com.example.extra", applicationSupportRoot: scratch.url)
        let first = scratch.url.appending(path: "first", directoryHint: .isDirectory)
        let second = scratch.url.appending(path: "second", directoryHint: .isDirectory)
        let library = SnippetLibrary(primary: main, extraDirectories: [first, second])
        let alpha = try main.create(Snippet(name: "Alpha", text: "Main"))
        _ = try Self.write(Snippet(name: "Alpha", text: "Hidden", keyword: "!x"), as: "hidden.md", in: first)
        let kilo = try Self.write(Snippet(name: "Kilo", text: "First"), as: "kilo.md", in: first)
        _ = try Self.write(Snippet(name: "Kilo Two", text: "Second"), as: "kilo.md", in: second)
        let xray = try Self.write(Snippet(name: "Xray", text: "Second", keyword: "!x"), as: "xray.md", in: second)

        #expect(try library.load().records.map(\.id) == [alpha.id, kilo.path, xray.path])
    }

    @Test func anExtraFolderThatCannotBeListedIsReportedAndTheRestStillLoads() throws {
        let scratch = try ScratchDirectory("snippet-extra-blocked")
        let main = Repository(bundleIdentifier: "com.example.extra", applicationSupportRoot: scratch.url)
        let blocked = scratch.url.appending(path: "blocked", directoryHint: .isDirectory)
        try Data().write(to: scratch.url.appending(path: "blocked", directoryHint: .notDirectory))
        let library = SnippetLibrary(primary: main, extraDirectories: [blocked])
        _ = try main.create(Snippet(name: "Own", text: "Mine"))

        let snapshot = try library.load()
        #expect(snapshot.records.map(\.snippet.name) == ["Own"])
        #expect(snapshot.issues.map(\.id) == [blocked.standardizedFileURL.path])
    }

    @Test func savingAndDeletingAnExtraSnippetGoesThroughItsOwnFolder() throws {
        let scratch = try ScratchDirectory("snippet-extra-edit")
        let main = Repository(bundleIdentifier: "com.example.extra", applicationSupportRoot: scratch.url)
        let extra = scratch.url.appending(path: "team", directoryHint: .isDirectory)
        let library = SnippetLibrary(primary: main, extraDirectories: [extra])
        let shared = try Self.write(Snippet(name: "Shared", text: "One"), as: "shared.md", in: extra)
        let record = try #require(try library.load().records.first)

        #expect(throws: Repository.RepositoryError.invalidFileLocation(record.fileURL)) {
            try main.delete(fileURL: record.fileURL, expectedRevision: record.sourceRevision)
        }
        let saved = try library.repository(owning: record.fileURL).save(
            Snippet(name: "Shared", text: "Two"),
            fileURL: record.fileURL, expectedRevision: record.sourceRevision)
        #expect(try String(contentsOf: shared, encoding: .utf8).contains("Two"))

        try library.repository(owning: saved.fileURL).delete(
            fileURL: saved.fileURL, expectedRevision: saved.sourceRevision)
        #expect(!FileManager.default.fileExists(atPath: shared.path))
        #expect(try main.load().records.isEmpty)
    }

    private static func write(_ snippet: Snippet, as file: String, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: file)
        try SnippetMarkdownSerializer.serialize(snippet).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private enum WriteResult: Sendable {
        case saved, conflict, failed(Repository.RepositoryError)

        var succeeded: Bool { if case .saved = self { true } else { false } }
        var conflicted: Bool { if case .conflict = self { true } else { false } }
    }

    @concurrent private static func create(
        _ snippet: Snippet, in repository: Repository
    ) async throws -> StoredSnippet {
        try repository.create(snippet)
    }

    @concurrent private static func save(
        _ text: String, editing saved: StoredSnippet, in repository: Repository
    ) async -> WriteResult {
        var draft = saved.snippet
        draft.text = text
        do {
            _ = try repository.save(draft, fileURL: saved.fileURL, expectedRevision: saved.sourceRevision)
            return .saved
        } catch {
            if case .conflict = error { return .conflict }
            return .failed(error)
        }
    }
}

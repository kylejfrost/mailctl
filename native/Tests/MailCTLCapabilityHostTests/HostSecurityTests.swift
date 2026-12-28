import CryptoKit
import Darwin
import Foundation
import Testing

@testable import MailCTLCapabilityHost

/// A fresh folder under the temporary directory, by its real path: the
/// attachment copier refuses any symlink, and `/var` is one.
private func scratchFolder() throws -> URL {
    let temporary = try #require(canonicalPath(URL(fileURLWithPath: NSTemporaryDirectory())))
    let folder = URL(fileURLWithPath: temporary).appendingPathComponent("mailctl-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// The engine's code reaches Python only as bytes the host checked.
@Suite struct EngineArchiveTests {
    @Test func htmlVerbRequiresAnExplicitBodyBeforeTouchingMail() throws {
        do {
            _ = try MailBridge.handle(["verb": "html-draft-create", "draft": ["body": "not HTML"]])
            Issue.record("the HTML draft should be refused")
        } catch let failure as MailBridge.Failure {
            #expect(failure.code == "invalid_argument")
            #expect(failure.message.contains("htmlContent"))
            #expect(!failure.mayHaveActed)
        }
    }

    @Test(arguments: [nil, -1, 0, 32 * 1024 * 1024 + 1] as [Int?])
    func savedHTMLWithUnknownOrUnsafeSizeDoesNotRequestSource(size: Int?) {
        var requested = false
        let source = MailBridge.boundedDraftSource(size: size) {
            requested = true
            return "source"
        }
        #expect(source == nil)
        #expect(!requested)
    }

    @Test func savedHTMLWithBoundedSizeStillChecksTheActualSource() {
        #expect(MailBridge.boundedDraftSource(size: 32 * 1024 * 1024) { "source" } == "source")
        #expect(MailBridge.boundedDraftSource(size: 1) { nil } == nil)
        #expect(MailBridge.boundedDraftSource(size: 1) { "" } == nil)
        let oversized = String(repeating: "é", count: 16 * 1024 * 1024 + 1)
        #expect(MailBridge.boundedDraftSource(size: 1) { oversized } == nil)
    }

    @Test func onlyTheArchiveThisBuildPinnedIsAccepted() throws {
        let archive = Data("engine".utf8)
        #expect(try EngineArchive.verified(archive, expected: sha256(archive)) == archive)
        #expect(throws: HostError.self) { try EngineArchive.verified(archive, expected: sha256(Data("other".utf8))) }
        // A plain `swift build` carries no digest and runs no reads.
        #expect(throws: HostError.self) { try EngineArchive.verified(archive, expected: "") }
    }

    /// The draft commands send `--json` first, and got no signature settings.
    @Test func mailsSettingsAreReadWhereverTheOptionsStand() {
        #expect(PythonRunner.readsMailSettings(["signatures", "--json"]))
        #expect(PythonRunner.readsMailSettings(["--json", "signatures"]))
        #expect(!PythonRunner.readsMailSettings(["--json", "search", "signatures"]))
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
    func sealedHTMLWorkerVerifiesDecodedMIMEWithoutExposingIt() throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let package = folder.appendingPathComponent("mailctl")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: package.appendingPathComponent("__init__.py"))
        let repository = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        try FileManager.default.copyItem(
            at: repository.appendingPathComponent("mailctl/html_drafts.py"),
            to: package.appendingPathComponent("html_drafts.py")
        )
        let archive = folder.appendingPathComponent("engine.zip")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = folder
        zip.arguments = ["-q", "-r", archive.path, "mailctl"]
        try zip.run()
        zip.waitUntilExit()
        try #require(zip.terminationStatus == 0)
        let engine = try Data(contentsOf: archive)

        func worker(_ input: [String: String]) throws -> [String: Any] {
            let result = try PythonRunner.launch(
                python: URL(fileURLWithPath: "/usr/bin/python3"), engine: engine, argv: [],
                environment: ["PATH": "/usr/bin:/bin", "TMPDIR": folder.path], workingDirectory: folder,
                timeout: 10, hungUp: { false }, draftHTMLInput: JSONEncoder().encode(input)
            )
            try #require(result.exitCode == 0)
            #expect(result.stderr.isEmpty, "\(String(decoding: result.stderr, as: UTF8.self))")
            return try #require(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        }

        let html = "<p><strong>Résumé</strong></p>"
        #expect(try worker(["html": html])["html"] as? String == html)
        #expect(try worker(["html": #"<img src="file:///fixture">"#])["invalid"] is String)
        let body = "MIME-Version: 1.0\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Content-Transfer-Encoding: quoted-printable\r\n\r\n<p><strong>R=C3=A9sum=C3=A9</strong></p>\r\n"
        let exact = try worker(["html": html, "source": body])
        #expect(exact.count == 1 && exact["verified"] as? Bool == true)
        let plain = try worker(["html": html, "source": body.replacingOccurrences(of: "text/html", with: "text/plain")])
        #expect(plain.count == 1 && plain["verified"] as? Bool == false)
    }

    /// The bootstrap imports `mailctl` from the bytes on its standard input,
    /// and never from a `mailctl` folder on disk beside it.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
    func pythonRunsTheEngineFromTheBytesItIsHanded() throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let packed = folder.appendingPathComponent("packed/mailctl")
        try FileManager.default.createDirectory(at: packed, withIntermediateDirectories: true)
        try "".write(to: packed.appendingPathComponent("__init__.py"), atomically: true, encoding: .utf8)
        try "word = 'engine'\n".write(to: packed.appendingPathComponent("helper.py"), atomically: true, encoding: .utf8)
        try "import sys\nfrom .helper import word\nprint(word, *sys.argv[1:])\n"
            .write(to: packed.appendingPathComponent("host_runtime.py"), atomically: true, encoding: .utf8)
        // What a swap in the app's folder would plant: it must never run.
        let planted = folder.appendingPathComponent("mailctl")
        try FileManager.default.createDirectory(at: planted, withIntermediateDirectories: true)
        try "".write(to: planted.appendingPathComponent("__init__.py"), atomically: true, encoding: .utf8)
        try "print('planted')\n".write(to: planted.appendingPathComponent("host_runtime.py"), atomically: true, encoding: .utf8)

        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = folder.appendingPathComponent("packed")
        zip.arguments = ["-q", "-r", folder.appendingPathComponent("engine.zip").path, "mailctl"]
        try zip.run()
        zip.waitUntilExit()
        try #require(zip.terminationStatus == 0)
        let engine = try Data(contentsOf: folder.appendingPathComponent("engine.zip"))

        let result = try PythonRunner.launch(
            python: URL(fileURLWithPath: "/usr/bin/python3"),
            engine: engine,
            argv: ["inbox", "--json"],
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectory: folder,
            timeout: 30,
            hungUp: { false }
        )
        #expect(result.exitCode == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self) == "engine inbox --json\n")
    }

    @Test func aReadMayNotHoldTheHostLongerThanAnyClientWaits() {
        let now = 1_000_000.0
        #expect(PythonRunner.timeout(deadlineEpoch: now + 60, now: now) == 60)
        #expect(PythonRunner.timeout(deadlineEpoch: now + 1e9, now: now) == PythonRunner.longestRead)
        #expect(PythonRunner.timeout(deadlineEpoch: .infinity, now: now) == 180)
        #expect(PythonRunner.timeout(deadlineEpoch: now - 5, now: now) == 0.1)
        #expect(PythonRunner.timeout(deadlineEpoch: nil, now: now) == 180)
    }
}

@Suite struct InlineDraftImageTests {
    private static let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGNgAAAAAgABSK+kcQAAAABJRU5ErkJggg=="
    private static let gif = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAkQBADs="

    @Test func validStaticImagesPass() {
        let adam7 = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAAAAAEg2mJuAAAAC0lEQVR42mNgAAMAAAcAASEi2xMAAAAASUVORK5CYII="
        #expect(InlineDraftImages.accepts(["data:image/png;base64,\(Self.png)", "data:image/gif;base64,\(Self.gif)",
                                           "data:image/png;base64,\(adam7)"]))
    }

    @Test func acceptsACompleteJPEGButRejectsTrailingImages() throws {
        // 1×1 gray pixel encoded by cjpeg, with no optional metadata.
        let encoded = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAAAP/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AP//Z"
        #expect(InlineDraftImages.accepts(["data:image/jpeg;base64,\(encoded)"]))
        let jpeg = try #require(Data(base64Encoded: encoded))
        let doubled = (jpeg + jpeg).base64EncodedString()
        #expect(!InlineDraftImages.accepts(["data:image/jpeg;base64,\(doubled)"]))
    }

    @Test(arguments: [
        "data:image/png;base64,iVBORw0KGgo=", // signature only
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACElEQVRub25zZW5zZa0gec4AAAAASUVORK5CYII=", // invalid IDAT with a correct chunk CRC
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAAC0lEQVR4nGNggAAAAAgAAbdYc5UAAAAASUVORK5CYII=", // more inflated bytes than the image dimensions allow
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACUlEQVR4nGMAAAABAAFe/335AAAAAElFTkSuQmCC", // truncated pixels with complete container
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAACAEAAAABCAAAAACAvXoQAAAAF0lEQVR4nGNgGAWjYBSMglEwCkbByAMACAIAAQqhQioAAAAASUVORK5CYII=", // 2049 × 1
        "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACGFjVEwAAAACAAAAAPONk3AAAAAaZmNUTAAAAAAAAAABAAAAAQAAAAAAAAAAAAEAAgAAVGxhaAAAAApJREFUeJxjYAAAAAIAAUivpHEAAAAaZmNUTAAAAAEAAAABAAAAAQAAAAAAAAAAAAEAAgAAzx+LvAAAAA5mZEFUAAAAAnicY/gPAAEBAQDDJ73EAAAAAElFTkSuQmCC", // APNG
        "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAkQBACwAAAAAAQABAAACAkQBADs=", // two frames
        "data:image/jpeg;base64,\(png)", // wrong declared type
    ])
    func rejectsInvalidOrUnboundedImages(uri: String) {
        #expect(!InlineDraftImages.accepts([uri]))
    }

    @Test func capsImageCount() {
        #expect(!InlineDraftImages.accepts(Array(repeating: "data:image/png;base64,\(Self.png)", count: 17)))
    }
}

/// The root install step never changes anything through a symlink.
@Suite struct StagedRuntimeTests {
    @Test func aSymlinkWhereTheManifestSaysFileStopsTheStepAndLeavesItsTargetAlone() throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("victim")
        try Data("keep".utf8).write(to: target)
        chmod(target.path, 0o600)
        let staging = folder.appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: staging.appendingPathComponent("bin/python3.13"), withDestinationURL: target
        )
        let entries: [String: [String: Any]] = [
            "bin": ["type": "directory"],
            "bin/python3.13": ["type": "file", "executable": true],
        ]
        #expect(throws: NSError.self) {
            try sealStagedRuntime(staging, entries: entries, owner: getuid(), group: getgid())
        }
        var info = stat()
        #expect(stat(target.path, &info) == 0 && info.st_mode & 0o777 == 0o600)
    }

    @Test func aStagedTreeGetsTheManifestsModes() throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("bin/python3.13"))
        try Data("x".utf8).write(to: folder.appendingPathComponent("bin/notes"))
        chmod(folder.appendingPathComponent("bin/python3.13").path, 0o600)
        chmod(folder.appendingPathComponent("bin/notes").path, 0o666)
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("bin/python3").path, withDestinationPath: "python3.13"
        )
        // As macOS's administrator dialog leaves it. Nobody but root could then read the link.
        lchmod(folder.appendingPathComponent("bin/python3").path, 0o700)
        try sealStagedRuntime(folder, entries: [
            "bin": ["type": "directory"],
            "bin/python3": ["type": "symlink", "target": "python3.13"],
            "bin/python3.13": ["type": "file", "executable": true],
            "bin/notes": ["type": "file", "executable": false],
        ], owner: getuid(), group: getgid())
        func mode(_ name: String) -> mode_t {
            var info = stat()
            lstat(folder.appendingPathComponent(name).path, &info)
            return info.st_mode & 0o777
        }
        #expect(mode("bin/python3.13") == 0o755)
        #expect(mode("bin/python3") == 0o755)
        #expect(mode("bin/notes") == 0o644)
        #expect(mode("bin") == 0o755)
    }
}

/// Mail is handed a copy no other process can change, of a file the host
/// opened without following a link.
@Suite struct AttachmentCopiesTests {
    private struct Places {
        let folder: URL
        let staging: URL
        let mail: URL
    }

    private func places() throws -> Places {
        let folder = try scratchFolder()
        let staging = folder.appendingPathComponent("staging")
        let mail = folder.appendingPathComponent("mail-tmp")
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("one"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mail, withIntermediateDirectories: true)
        return Places(folder: folder, staging: staging, mail: mail)
    }

    @Test func aStagedFileIsCopiedIntoMailsFolderAndRemovedAfterwards() throws {
        let place = try places()
        defer { try? FileManager.default.removeItem(at: place.folder) }
        let staged = place.staging.appendingPathComponent("one/report.pdf")
        try Data("report".utf8).write(to: staged)
        // A forward stages the original's attachments in a folder of their
        // own, so the caller's file can share a name with one of them.
        let forwarded = place.staging.appendingPathComponent("one/forwarded/report.pdf")
        try FileManager.default.createDirectory(at: forwarded.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("original".utf8).write(to: forwarded)

        let copies = try AttachmentCopies.make([forwarded, staged], stagingRoot: place.staging, mailTemporary: place.mail)
        #expect(copies.files.map(\.lastPathComponent) == ["report.pdf", "report.pdf"])
        #expect(copies.files.allSatisfy { $0.path.hasPrefix(place.mail.appendingPathComponent("MailCTL").path + "/") })
        #expect(try copies.files.map { try Data(contentsOf: $0) } == [Data("original".utf8), Data("report".utf8)])
        copies.remove()
        let folder = try #require(copies.folder)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    /// Mail autosaves an open message five seconds after its last change and
    /// forgets its files. A pause between two files used to lose the first.
    @Test func filesMailForgotWhileOthersWereAttachedAreAttachedAgain() {
        let files = (1...5).map { URL(fileURLWithPath: "/staged/\($0).txt") }
        var inMessage: [URL] = []
        var calls = 0
        AttachmentCopies.attach(files, one: { file in
            calls += 1
            if calls == 4 { inMessage = [] }
            inMessage.append(file)
        }, listed: { inMessage.count })
        #expect(inMessage.map(\.lastPathComponent).sorted() == files.map(\.lastPathComponent))

        // Mail that does not say how many it has gets each file once.
        calls = 0
        AttachmentCopies.attach(files, one: { _ in calls += 1 }, listed: { nil })
        #expect(calls == 5)
    }

    @Test func aLinkAnywhereInTheStagedPathIsRefused() throws {
        let place = try places()
        defer { try? FileManager.default.removeItem(at: place.folder) }
        let elsewhere = place.folder.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: elsewhere.appendingPathComponent("chat.db"))
        // A swapped folder, and a swapped file.
        try FileManager.default.createSymbolicLink(at: place.staging.appendingPathComponent("two"), withDestinationURL: elsewhere)
        try FileManager.default.createSymbolicLink(
            at: place.staging.appendingPathComponent("one/chat.db"),
            withDestinationURL: elsewhere.appendingPathComponent("chat.db")
        )
        for path in ["two/chat.db", "one/chat.db"] {
            #expect(throws: AttachmentCopies.Refusal.self) {
                try AttachmentCopies.make(
                    [place.staging.appendingPathComponent(path)], stagingRoot: place.staging, mailTemporary: place.mail
                )
            }
        }
        // A refused draft leaves no copy behind.
        let left = try FileManager.default.contentsOfDirectory(atPath: place.mail.appendingPathComponent("MailCTL").path)
        #expect(left.isEmpty)
    }

    @Test func aHardLinkedFileOrOneOutsideStagingIsRefused() throws {
        let place = try places()
        defer { try? FileManager.default.removeItem(at: place.folder) }
        let original = place.folder.appendingPathComponent("original")
        try Data("x".utf8).write(to: original)
        let linked = place.staging.appendingPathComponent("one/linked")
        try FileManager.default.linkItem(at: original, to: linked)
        #expect(throws: AttachmentCopies.Refusal.self) {
            try AttachmentCopies.make([linked], stagingRoot: place.staging, mailTemporary: place.mail)
        }
        #expect(throws: AttachmentCopies.Refusal.self) {
            try AttachmentCopies.make([original], stagingRoot: place.staging, mailTemporary: place.mail)
        }
    }

    @Test func withoutMailsTemporaryFolderTheDraftIsRefused() throws {
        let place = try places()
        defer { try? FileManager.default.removeItem(at: place.folder) }
        let staged = place.staging.appendingPathComponent("one/report.pdf")
        try Data("report".utf8).write(to: staged)
        #expect(throws: AttachmentCopies.Refusal.self) {
            try AttachmentCopies.make(
                [staged], stagingRoot: place.staging, mailTemporary: place.folder.appendingPathComponent("missing")
            )
        }
    }
}

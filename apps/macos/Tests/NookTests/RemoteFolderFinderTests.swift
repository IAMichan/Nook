import XCTest

final class RemoteFolderFinderTests: XCTestCase {
    private let nook = RemoteFolderFinder.Project(name: "Nook", relativePath: "IMDigital/Code/Nook", repository: "github.com/iamichan/nook")

    private func candidate(_ path: String, _ repository: String? = nil) -> RemoteFolderFinder.Candidate {
        RemoteFolderFinder.Candidate(path: path, repository: repository)
    }

    func testTheProjectOnThisMacIsDescribedByNamePlaceAndRepository() {
        let project = RemoteFolderFinder.project(at: "/Users/me/IMDigital/Code/Nook/", home: "/Users/me",
                                                 remoteURL: "git@github.com:IAMichan/nook.git")
        XCTAssertEqual(project, RemoteFolderFinder.Project(name: "Nook", relativePath: "IMDigital/Code/Nook", repository: "github.com/iamichan/nook",
                                                           remoteURL: "git@github.com:IAMichan/nook.git"))
        XCTAssertNil(RemoteFolderFinder.project(at: "/Users/me/IMDigital/Code/Nook", home: "/Users/me", remoteURL: nil)?.repository)
        XCTAssertNil(RemoteFolderFinder.project(at: "/Volumes/Work/app", home: "/Users/me", remoteURL: nil)?.relativePath)
        XCTAssertNil(RemoteFolderFinder.project(at: "/Users/me", home: "/Users/me", remoteURL: nil))
        XCTAssertNil(RemoteFolderFinder.project(at: "/", home: "/Users/me", remoteURL: nil))
    }

    func testHttpsAndSshClonesOfOneRepositoryMatch() {
        XCTAssertEqual(RemoteFolderFinder.repositoryKey("https://github.com/IAMichan/nook.git"),
                       RemoteFolderFinder.repositoryKey("git@github.com:iamichan/nook"))
        XCTAssertNil(RemoteFolderFinder.repositoryKey(""))
    }

    func testAMachineWithAnotherHomeFindsTheCloneElsewhere() {
        let output = "H\t/home/michan\nD\t/home/michan/src/nook\thttps://github.com/IAMichan/nook.git\nD\t/home/michan/old/Nook\t\n"
        let parsed = RemoteFolderFinder.parse(output)
        XCTAssertEqual(parsed.home, "/home/michan")
        XCTAssertEqual(RemoteFolderFinder.pick(parsed.candidates, for: nook, home: parsed.home), "~/src/nook")
    }

    func testTheClonesAtTheSamePlaceWinsThenTheShortest() {
        let home = "/Users/michan"
        let clones = [candidate("/Users/michan/a/b/nook", "github.com/iamichan/nook"),
                      candidate("/Users/michan/x/nook", "github.com/iamichan/nook")]
        XCTAssertEqual(RemoteFolderFinder.pick(clones, for: nook, home: home), "~/x/nook")
        let withSamePlace = clones + [candidate("/Users/michan/IMDigital/Code/Nook", "github.com/iamichan/nook")]
        XCTAssertEqual(RemoteFolderFinder.pick(withSamePlace, for: nook, home: home), "~/IMDigital/Code/Nook")
    }

    func testWithoutACloneTheSamePlaceOrTheOnlyFolderWithTheName() {
        let home = "/Users/michan"
        XCTAssertEqual(RemoteFolderFinder.pick([candidate("/Users/michan/IMDigital/Code/Nook"), candidate("/Users/michan/nook")],
                                               for: nook, home: home), "~/IMDigital/Code/Nook")
        XCTAssertEqual(RemoteFolderFinder.pick([candidate("/Users/michan/work/nook")], for: nook, home: home), "~/work/nook")
        // Two folders with the name and no way to tell: none, so you type it.
        XCTAssertNil(RemoteFolderFinder.pick([candidate("/Users/michan/a/nook"), candidate("/Users/michan/b/Nook")], for: nook, home: home))
    }

    func testAFolderThatClonesAnotherRepositoryIsNeverTheProject() {
        let home = "/Users/michan"
        XCTAssertNil(RemoteFolderFinder.pick([candidate("/Users/michan/IMDigital/Code/Nook", "github.com/someone/nook")], for: nook, home: home))
        XCTAssertEqual(RemoteFolderFinder.pick([candidate("/Users/michan/fork/nook", "github.com/someone/nook"),
                                                candidate("/Users/michan/plain/nook")], for: nook, home: home), "~/plain/nook")
    }

    func testAProjectWithoutARemoteNeverTakesAClone() {
        var local = nook
        local.repository = nil
        local.remoteURL = nil
        let home = "/Users/michan"
        XCTAssertNil(RemoteFolderFinder.pick([candidate("/Users/michan/IMDigital/Code/Nook", "github.com/someone/nook")], for: local, home: home))
        XCTAssertEqual(RemoteFolderFinder.pick([candidate("/Users/michan/a/nook", "github.com/someone/nook"), candidate("/Users/michan/b/nook")],
                                               for: local, home: home), "~/b/nook")
    }

    func testFoldersOutsideTheHomeKeepTheirFullPath() {
        XCTAssertEqual(RemoteFolderFinder.shortened("/srv/nook", home: "/home/me"), "/srv/nook")
        XCTAssertEqual(RemoteFolderFinder.shortened("/home/me", home: "/home/me"), "~")
        XCTAssertEqual(RemoteFolderFinder.shortened("/home/menot/x", home: "/home/me"), "/home/menot/x")
    }

    func testTheNameIsMatchedLiterally() {
        let project = RemoteFolderFinder.Project(name: "app[1]*", relativePath: nil, repository: nil)
        XCTAssertEqual(RemoteFolderFinder.arguments(for: project), [#"app\[1\]\*"#, ""])
    }

    func testTheScriptFindsTheFolderInARealShell() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("nook-finder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        for folder in ["code/Nook", ".hidden/nook", "Library/nook"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", RemoteFolderFinder.script, "nook-find", "nook", "IMDigital/Code/Nook"]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let parsed = RemoteFolderFinder.parse(output)
        XCTAssertEqual(parsed.candidates.map { ($0.path as NSString).lastPathComponent }, ["Nook"])
        XCTAssertEqual(RemoteFolderFinder.pick(parsed.candidates, for: nook, home: parsed.home), "~/code/Nook")
    }

    func testAMissingProjectIsClonedAtTheSamePlaceUnderThatHome() {
        XCTAssertEqual(RemoteFolderFinder.cloneDestination(for: nook, home: "/home/michan"), "/home/michan/IMDigital/Code/Nook")
        let outside = RemoteFolderFinder.Project(name: "app", relativePath: nil, repository: nil)
        XCTAssertEqual(RemoteFolderFinder.cloneDestination(for: outside, home: "/home/michan"), "/home/michan/app")
    }

    func testAnSshRemoteAlsoTriesHttps() {
        XCTAssertEqual(RemoteFolderFinder.cloneURLs("git@github.com:IAMichan/nook.git"),
                       ["git@github.com:IAMichan/nook.git", "https://github.com/IAMichan/nook.git"])
        XCTAssertEqual(RemoteFolderFinder.cloneURLs("https://github.com/IAMichan/nook.git"), ["https://github.com/IAMichan/nook.git"])
    }

    func testTheProjectKeepsItsRemoteURLToCloneFrom() {
        let project = RemoteFolderFinder.project(at: "/Users/me/nook", home: "/Users/me", remoteURL: " git@github.com:IAMichan/nook.git\n")
        XCTAssertEqual(project?.remoteURL, "git@github.com:IAMichan/nook.git")
        XCTAssertNil(RemoteFolderFinder.project(at: "/Users/me/nook", home: "/Users/me", remoteURL: "")?.remoteURL)
    }
}

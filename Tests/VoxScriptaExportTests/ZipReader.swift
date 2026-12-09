import Foundation

/// An archive reader that is not ours, for checking the .docx we write.
///
/// The point of reading a .docx with somebody else's code is that reading it
/// back with `DOCXExporter`'s own logic would only prove the writer agrees with
/// itself. A corrupt central directory, a wrong compressed size, a part Word
/// insists on — none of that shows up when the reader shares the writer's
/// assumptions. So these tests shell out.
///
/// What they must not do is shell out to a fixed path. Three tests named
/// `/usr/bin/unzip` outright, which is:
///
///   * right on macOS,
///   * usually right on Linux and absent on a minimal container,
///   * and nonexistent on Windows, where `Process.run` throws and takes the
///     test with it.
///
/// This project builds and tests on all three, so a hardcoded `/usr/bin`
/// anything is a test that cannot run on two of its platforms — which is the
/// same shape of defect as the suites that assumed a recogniser was present.
///
/// So the reader is *resolved*: `unzip` from `PATH` if the machine has one,
/// otherwise Python's `zipfile`, which is still an independent implementation
/// and ships with every CPython. If neither is there, `isAvailable` is false
/// and the tests that need one skip themselves rather than fail — CONVENTIONS
/// rule 22 permits reading the host to skip, and only to skip.
enum ZipReader {

    /// Which tool answered, so a failure message can say who rejected the file.
    enum Tool {
        case unzip(URL)
        case python(URL)

        var name: String {
            switch self {
            case .unzip(let url):  return url.path
            case .python(let url): return "\(url.path) -c '… zipfile …'"
            }
        }
    }

    /// The reader this machine has, found once.
    ///
    /// `unzip` first: it is the stricter of the two, because `-t` verifies
    /// every entry's CRC rather than only parsing the directory.
    static let tool: Tool? = {
        if let unzip = locate("unzip") { return .unzip(unzip) }
        for python in ["python3", "python"] {
            if let found = locate(python) { return .python(found) }
        }
        return nil
    }()

    static var isAvailable: Bool { tool != nil }

    /// Searches `PATH` rather than guessing a directory.
    ///
    /// Windows executables carry an extension, and `PATHEXT` is the list of
    /// them, so a bare name is tried with each.
    private static func locate(_ name: String) -> URL? {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["PATH"] else { return nil }
        #if os(Windows)
        let separator: Character = ";"
        let suffixes = (environment["PATHEXT"] ?? ".COM;.EXE;.BAT;.CMD")
            .split(separator: ";").map(String.init)
        #else
        let separator: Character = ":"
        let suffixes = [""]
        #endif

        for directory in path.split(separator: separator) where !directory.isEmpty {
            for suffix in suffixes {
                let candidate = URL(filePath: String(directory))
                    .appending(path: name + suffix)
                if FileManager.default.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }

    // MARK: - Reading

    private struct Run {
        let status: Int32
        let output: String
    }

    private static func run(_ executable: URL, _ arguments: [String]) throws -> Run {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        // Read before waiting: a part big enough to fill the pipe buffer would
        // block the child forever if we waited for it to exit first.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Run(status: process.terminationStatus,
                   output: String(decoding: data, as: UTF8.self))
    }

    /// True when the archive's structure and checksums hold up.
    static func isIntact(_ url: URL) throws -> Bool {
        guard let tool else { return false }
        switch tool {
        case .unzip(let unzip):
            return try run(unzip, ["-t", url.path]).status == 0
        case .python(let python):
            // `testzip` returns the first bad entry's name, or None. Checking
            // the CRCs matters: a plausible directory over corrupt data is
            // exactly what a hand-written writer gets wrong.
            let script = """
                import sys, zipfile
                with zipfile.ZipFile(sys.argv[1]) as z:
                    sys.exit(1 if z.testzip() is not None else 0)
                """
            return try run(python, ["-c", script, url.path]).status == 0
        }
    }

    /// The names of the entries in the archive.
    static func entries(of url: URL) throws -> [String] {
        guard let tool else { return [] }
        switch tool {
        case .unzip(let unzip):
            // `-Z1` is the one-name-per-line listing; plain `-l` wraps the
            // names in a table with sizes and a header to parse around.
            let listing = try run(unzip, ["-Z1", url.path]).output
            return listing.split(whereSeparator: \.isNewline).map(String.init)
        case .python(let python):
            let script = """
                import sys, zipfile
                with zipfile.ZipFile(sys.argv[1]) as z:
                    print("\\n".join(z.namelist()))
                """
            return try run(python, ["-c", script, url.path]).output
                .split(whereSeparator: \.isNewline).map(String.init)
        }
    }

    /// The contents of one entry, as text.
    static func contents(of entry: String, in url: URL) throws -> String {
        guard let tool else { return "" }
        switch tool {
        case .unzip(let unzip):
            return try run(unzip, ["-p", url.path, entry]).output
        case .python(let python):
            let script = """
                import sys, zipfile
                with zipfile.ZipFile(sys.argv[1]) as z:
                    sys.stdout.write(z.read(sys.argv[2]).decode("utf-8"))
                """
            return try run(python, ["-c", script, url.path, entry]).output
        }
    }
}

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Real HTTP server on 127.0.0.1 (scripts/range_server.py) so tests exercise real sockets,
/// real Range handling and real connection drops.
final class TestServer: @unchecked Sendable {
    static let shared = TestServer()

    let root: URL
    let port: Int
    private let process: Process

    private init() {
        root = tempDir()
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/range_server.py")
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-I", script.path, root.path, "0"]
        let out = Pipe()
        process.standardOutput = out
        // Never inherit the runner's stdin/stderr: an orphaned server would keep pipes open.
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try! process.run()
        var line = Data()
        while !line.contains(UInt8(ascii: "\n")) {
            let d = out.fileHandleForReading.availableData
            precondition(!d.isEmpty, "range_server.py failed to start")
            line.append(d)
        }
        port = Int(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))!
        atexit { TestServer.shared.process.terminate() }
    }

    func put(_ name: String, _ data: Data) {
        try! data.write(to: root.appendingPathComponent(name))
    }

    func url(_ pathAndQuery: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(pathAndQuery)")!
    }

    /// Highest number of simultaneous body transfers since the last call.
    func maxConcurrent() -> Int {
        let data = try! Data(contentsOf: url("/_stats"))
        let obj = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        return (obj["max"] as? Int) ?? 0
    }
}

func testConfiguration() -> URLSessionConfiguration {
    let c = DownloadTaskTestsSupport.base()
    c.connectionProxyDictionary = [:]
    return c
}

enum DownloadTaskTestsSupport {
    static func base() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = 64
        c.timeoutIntervalForRequest = 20
        return c
    }
}

func randomData(_ count: Int, seed: UInt64 = 42) -> Data {
    var state = seed
    var bytes = [UInt8](repeating: 0, count: count)
    for i in 0..<count {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        bytes[i] = UInt8(truncatingIfNeeded: state >> 33)
    }
    return Data(bytes)
}

func tempDir() -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("reydl-tests-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

// VibeUpdater.swift
// VibePAD V4 — Zero-Background-Cost GitHub Self-Updater
//
// Strictly on-demand (zero timers, zero sockets, zero CPU until the user clicks the refresh circle):
// - Queries https://api.github.com/repos/swaypeak/VibePAD/releases/latest
// - Strict semantic version comparison (never downgrades or overwrites current/newer builds)
// - Streaming CryptoKit SHA-256 verification against release SHA256SUMS.txt
// - Unpacks via ditto, checks bundle ID ("com.vibepad.app"), strips quarantine (xattr -cr),
//   verifies codesign (--verify --deep --strict), atomically swaps VibePAD.app, and relaunches.

import AppKit
import CryptoKit
import Foundation

// MARK: - Updater State & Semantic Version

enum UpdateStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    case downloading(String)
    case verifying
    case installing(String)
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing:
            return true
        case .idle, .upToDate, .failed:
            return false
        }
    }

    var shortText: String? {
        switch self {
        case .idle:                return nil
        case .checking:            return "Checking..."
        case .upToDate:            return "Up to date ✓"
        case .downloading(let v):  return "Getting \(v)..."
        case .verifying:           return "Verifying..."
        case .installing(let v):   return "Installing \(v)..."
        case .failed(let msg):     return msg
        }
    }
}

struct SemVer: Comparable, Equatable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

// MARK: - GitHub Release JSON Models

private struct GitHubReleasePayload: Decodable, Sendable {
    let tag_name: String
    let html_url: String?
    let assets: [GitHubAssetPayload]
}

private struct GitHubAssetPayload: Decodable, Sendable {
    let name: String
    let browser_download_url: String
}

// MARK: - VibeUpdater

final class VibeUpdater: @unchecked Sendable {

    static let latestReleaseURL = URL(string: "https://api.github.com/repos/swaypeak/VibePAD/releases/latest")!
    static let expectedBundleID = "com.vibepad.app"

    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 120
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - Pure Testable Helpers

    static func currentBundleVersion() -> String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "4.0.0"
    }

    static func parseSemVer(_ raw: String) -> SemVer? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        // Drop any pre-release/build suffix (e.g. "4.1.0-beta.1")
        if let dashIdx = cleaned.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            cleaned = String(cleaned[..<dashIdx])
        }
        let parts = cleaned.split(separator: ".").compactMap { Int($0) }
        guard !parts.isEmpty else { return nil }
        let maj = parts[0]
        let min = parts.count > 1 ? parts[1] : 0
        let pat = parts.count > 2 ? parts[2] : 0
        guard maj >= 0, min >= 0, pat >= 0 else { return nil }
        return SemVer(major: maj, minor: min, patch: pat)
    }

    static func isNewerVersion(_ remoteTag: String, than localVersion: String) -> Bool {
        guard let r = parseSemVer(remoteTag), let l = parseSemVer(localVersion) else { return false }
        return r > l
    }

    static func parseSHA256(from sumsText: String, forFile filename: String) -> String? {
        for rawLine in sumsText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard tokens.count >= 2 else { continue }
            let hash = String(tokens[0]).lowercased()
            var name = String(tokens[1])
            if name.hasPrefix("*") { name.removeFirst() }
            if name == filename && hash.count == 64 && hash.allSatisfy({ $0.isHexDigit }) {
                return hash
            }
        }
        return nil
    }

    static func sha256Hex(ofFile url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return host == "github.com"
            || host.hasSuffix(".github.com")
            || host == "githubusercontent.com"
            || host.hasSuffix(".githubusercontent.com")
    }

    // MARK: - Live One-Click Check & Self-Update Pipeline

    func checkAndUpdate(
        currentVersion: String = VibeUpdater.currentBundleVersion(),
        onStatus: @escaping @Sendable (UpdateStatus) -> Void,
        onPrepareForRelaunch: @escaping @MainActor @Sendable () -> Void
    ) {
        onStatus(.checking)

        Task.detached(priority: .userInitiated) { [session] in
            do {
                var req = URLRequest(url: Self.latestReleaseURL)
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                req.setValue("VibePAD/\(currentVersion)", forHTTPHeaderField: "User-Agent")

                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    onStatus(.failed("Network error"))
                    return
                }
                guard (200...299).contains(http.statusCode) else {
                    if http.statusCode == 403 || http.statusCode == 429 {
                        onStatus(.failed("Rate limited"))
                    } else if http.statusCode == 404 {
                        onStatus(.upToDate)
                    } else {
                        onStatus(.failed("HTTP \(http.statusCode)"))
                    }
                    return
                }

                let release = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
                guard Self.isNewerVersion(release.tag_name, than: currentVersion) else {
                    onStatus(.upToDate)
                    return
                }

                guard let zipAsset = release.assets.first(where: {
                          $0.name.lowercased().hasPrefix("vibepad") && $0.name.lowercased().hasSuffix(".zip")
                      }),
                      let sumsAsset = release.assets.first(where: {
                          $0.name == "SHA256SUMS.txt"
                      }),
                      let zipURL = URL(string: zipAsset.browser_download_url),
                      let sumsURL = URL(string: sumsAsset.browser_download_url),
                      Self.isAllowedDownloadURL(zipURL),
                      Self.isAllowedDownloadURL(sumsURL) else {
                    onStatus(.failed("No zip asset"))
                    return
                }

                onStatus(.downloading(release.tag_name))

                let tempDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("VibePAD-Update-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

                var cleanupTemp = true
                defer {
                    if cleanupTemp {
                        try? FileManager.default.removeItem(at: tempDir)
                    }
                }

                // 1. Download SHA256SUMS.txt & VibePAD-*.zip
                let (sumsData, sumsResp) = try await session.data(from: sumsURL)
                guard let sHttp = sumsResp as? HTTPURLResponse, (200...299).contains(sHttp.statusCode),
                      let sumsText = String(data: sumsData, encoding: .utf8),
                      let expectedHash = Self.parseSHA256(from: sumsText, forFile: zipAsset.name) else {
                    onStatus(.failed("No checksum"))
                    return
                }

                let (downloadedTmpURL, zipResp) = try await session.download(from: zipURL)
                guard let zHttp = zipResp as? HTTPURLResponse, (200...299).contains(zHttp.statusCode) else {
                    onStatus(.failed("Download failed"))
                    return
                }
                let localZipURL = tempDir.appendingPathComponent(zipAsset.name)
                try FileManager.default.moveItem(at: downloadedTmpURL, to: localZipURL)

                // 2. Strict CryptoKit SHA-256 verification
                onStatus(.verifying)
                let actualHash = try Self.sha256Hex(ofFile: localZipURL)
                guard actualHash == expectedHash else {
                    onStatus(.failed("Checksum error"))
                    return
                }

                // 3. Unpack via ditto & validate bundle ID + codesign
                let extractDir = tempDir.appendingPathComponent("extracted", isDirectory: true)
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

                guard Self.runTool("/usr/bin/ditto", args: ["-x", "-k", localZipURL.path, extractDir.path]) == 0 else {
                    onStatus(.failed("Unpack failed"))
                    return
                }

                let newAppURL = extractDir.appendingPathComponent("VibePAD.app", isDirectory: true)
                guard FileManager.default.fileExists(atPath: newAppURL.path),
                      let newBundle = Bundle(url: newAppURL),
                      newBundle.bundleIdentifier == Self.expectedBundleID else {
                    onStatus(.failed("Invalid bundle"))
                    return
                }

                _ = Self.runTool("/usr/bin/xattr", args: ["-cr", newAppURL.path])
                guard Self.runTool("/usr/bin/codesign", args: ["--verify", "--deep", "--strict", newAppURL.path]) == 0 else {
                    onStatus(.failed("Sign verify err"))
                    return
                }

                // 4. Verify current running target is a writable .app bundle
                let targetAppURL = Bundle.main.bundleURL
                let parentDir = targetAppURL.deletingLastPathComponent()
                guard targetAppURL.pathExtension == "app",
                      FileManager.default.isWritableFile(atPath: parentDir.path) else {
                    onStatus(.failed("App read-only"))
                    return
                }

                onStatus(.installing(release.tag_name))

                // 5. Stage atomic swap + relaunch script AFTER cleanly shutting down engines
                let pid = ProcessInfo.processInfo.processIdentifier
                let backupURL = tempDir.appendingPathComponent("VibePAD.prev.app", isDirectory: true)
                let scriptURL = tempDir.appendingPathComponent("swap_relaunch.sh")

                let script = """
                #!/bin/sh
                PID="\(pid)"
                SRC="\(Self.shellEscape(newAppURL.path))"
                DST="\(Self.shellEscape(targetAppURL.path))"
                BAK="\(Self.shellEscape(backupURL.path))"
                TMP="\(Self.shellEscape(tempDir.path))"

                i=0
                while kill -0 "$PID" 2>/dev/null && [ $i -lt 50 ]; do
                    sleep 0.1
                    i=$((i + 1))
                done

                rm -rf "$BAK"
                if mv "$DST" "$BAK" 2>/dev/null; then
                    if mv "$SRC" "$DST" 2>/dev/null; then
                        rm -rf "$BAK"
                    else
                        mv "$BAK" "$DST" 2>/dev/null
                    fi
                fi

                /usr/bin/open -n "$DST" >/dev/null 2>&1 &
                sleep 0.5
                rm -rf "$TMP"
                """
                try script.write(to: scriptURL, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

                // Keep tempDir alive for the detached swap script to finish & self-delete
                cleanupTemp = false

                await MainActor.run {
                    onPrepareForRelaunch()
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                    proc.arguments = [scriptURL.path]
                    try? proc.run()
                    NSApp.terminate(nil)
                }
            } catch let urlErr as URLError {
                if urlErr.code == .notConnectedToInternet || urlErr.code == .networkConnectionLost || urlErr.code == .timedOut {
                    onStatus(.failed("Offline"))
                } else {
                    onStatus(.failed("Network error"))
                }
            } catch {
                onStatus(.failed("Update failed"))
            }
        }
    }

    private static func runTool(_ path: String, args: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -1
        }
    }

    private static func shellEscape(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`")
    }
}

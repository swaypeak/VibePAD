// VibeUpdater.swift
// VibePAD V5 — Zero-Background-Cost GitHub Self-Updater (#114 Single-Flight Atomic Lock)
//
// Strictly on-demand (zero timers, zero sockets, zero CPU until the user clicks the refresh circle):
// - #114 Atomic single-flight lock prevents duplicate concurrent update checks/swaps
// - Queries https://api.github.com/repos/swaypeak/VibePAD/releases/latest
// - Strict semantic version comparison (never downgrades or overwrites current/newer builds)
// - Streaming CryptoKit SHA-256 verification against release SHA256SUMS.txt
// - Unpacks via ditto, checks bundle ID ("com.vibepad.app"), strips quarantine (xattr -cr),
//   verifies codesign (--verify --deep --strict), invokes clean ALS/Taptic pre-relaunch teardown,
//   atomically swaps VibePAD.app, and relaunches.

import AppKit
import CryptoKit
import Foundation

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
    static let checkRequestTimeoutSeconds: TimeInterval = 4.5
    static let checkResourceTimeoutSeconds: TimeInterval = 5.5
    static let checkHardDeadlineSeconds: Double = 5.0

    private let checkSession: URLSession
    private let downloadSession: URLSession
    private var flightLock = os_unfair_lock()
    private var _isInFlight: Bool = false

    init() {
        let checkCfg = URLSessionConfiguration.ephemeral
        checkCfg.timeoutIntervalForRequest = Self.checkRequestTimeoutSeconds
        checkCfg.timeoutIntervalForResource = Self.checkResourceTimeoutSeconds
        checkCfg.waitsForConnectivity = false
        checkCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.checkSession = URLSession(configuration: checkCfg)

        let dlCfg = URLSessionConfiguration.ephemeral
        dlCfg.timeoutIntervalForRequest = 15
        dlCfg.timeoutIntervalForResource = 60
        dlCfg.waitsForConnectivity = false
        dlCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.downloadSession = URLSession(configuration: dlCfg)
    }

    // MARK: - #114 Single-Flight Lock Helpers

    var isInFlight: Bool {
        os_unfair_lock_lock(&flightLock)
        defer { os_unfair_lock_unlock(&flightLock) }
        return _isInFlight
    }

    func tryBeginFlight() -> Bool {
        os_unfair_lock_lock(&flightLock)
        defer { os_unfair_lock_unlock(&flightLock) }
        if _isInFlight { return false }
        _isInFlight = true
        return true
    }

    func endFlight() {
        os_unfair_lock_lock(&flightLock)
        _isInFlight = false
        os_unfair_lock_unlock(&flightLock)
    }

    // MARK: - Pure Testable Helpers

    static func currentBundleVersion() -> String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "5.0.0"
    }

    static func parseSemVer(_ raw: String) -> SemVer? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        // Drop any pre-release/build suffix (e.g. "5.1.0-beta.1")
        if let dashIdx = cleaned.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            cleaned = String(cleaned[..<dashIdx])
        }
        let segments = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard !segments.isEmpty, segments.count <= 3 else { return nil }
        var parts: [Int] = []
        parts.reserveCapacity(segments.count)
        for seg in segments {
            guard !seg.isEmpty, seg.allSatisfy({ $0.isASCII && $0.isNumber }), let val = Int(seg), val >= 0 else {
                return nil
            }
            parts.append(val)
        }
        let maj = parts[0]
        let min = parts.count > 1 ? parts[1] : 0
        let pat = parts.count > 2 ? parts[2] : 0
        return SemVer(major: maj, minor: min, patch: pat)
    }

    static func isNewerVersion(_ remoteTag: String, than localVersion: String) -> Bool {
        guard let r = parseSemVer(remoteTag), let l = parseSemVer(localVersion) else { return false }
        return r > l
    }

    static func parseSHA256(from sumsText: String, forFile filename: String) -> String? {
        guard !filename.isEmpty else { return nil }
        for rawLine in sumsText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard tokens.count >= 2 else { continue }
            let hash = String(tokens[0]).lowercased()
            var name = String(tokens[1])
            if name.hasPrefix("*") { name.removeFirst() }
            if name == filename && hash.count == 64 && hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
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
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              url.user == nil,
              url.password == nil else { return false }
        return host == "github.com"
            || host.hasSuffix(".github.com")
            || host == "githubusercontent.com"
            || host.hasSuffix(".githubusercontent.com")
    }

    // MARK: - Live One-Click Check & Self-Update Pipeline

    /// Returns `false` immediately if an update check/install is already in flight (#114).
    @discardableResult
    func checkAndUpdate(
        currentVersion: String = VibeUpdater.currentBundleVersion(),
        onStatus: @escaping @Sendable (UpdateStatus) -> Void,
        onPrepareForRelaunch: @escaping @MainActor @Sendable () -> Void
    ) -> Bool {
        guard tryBeginFlight() else { return false }
        onStatus(.checking)

        Task.detached(priority: .userInitiated) { [weak self, checkSession, downloadSession] in
            defer { self?.endFlight() }
            func finish(_ status: UpdateStatus) {
                self?.endFlight()
                onStatus(status)
            }
            do {
                var req = URLRequest(url: Self.latestReleaseURL)
                req.timeoutInterval = Self.checkRequestTimeoutSeconds
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                req.setValue("VibePAD/\(currentVersion)", forHTTPHeaderField: "User-Agent")

                // Hard deadline race ensures the spinner never hangs on slow DNS/TLS/captive portals.
                let (data, response) = try await Self.fetchWithHardDeadline(
                    request: req,
                    session: checkSession,
                    deadlineSeconds: Self.checkHardDeadlineSeconds
                )
                guard let http = response as? HTTPURLResponse else {
                    finish(.failed("Network error"))
                    return
                }
                guard (200...299).contains(http.statusCode) else {
                    if http.statusCode == 403 || http.statusCode == 429 {
                        finish(.failed("Rate limited"))
                    } else if http.statusCode == 404 {
                        finish(.upToDate)
                    } else {
                        finish(.failed("HTTP \(http.statusCode)"))
                    }
                    return
                }

                let release = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
                guard Self.isNewerVersion(release.tag_name, than: currentVersion) else {
                    finish(.upToDate)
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
                    finish(.failed("No zip asset"))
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
                let (sumsData, sumsResp) = try await downloadSession.data(from: sumsURL)
                guard let sHttp = sumsResp as? HTTPURLResponse, (200...299).contains(sHttp.statusCode),
                      let sumsText = String(data: sumsData, encoding: .utf8),
                      let expectedHash = Self.parseSHA256(from: sumsText, forFile: zipAsset.name) else {
                    finish(.failed("No checksum"))
                    return
                }

                let (downloadedTmpURL, zipResp) = try await downloadSession.download(from: zipURL)
                guard let zHttp = zipResp as? HTTPURLResponse, (200...299).contains(zHttp.statusCode) else {
                    finish(.failed("Download failed"))
                    return
                }
                let localZipURL = tempDir.appendingPathComponent(zipAsset.name)
                try FileManager.default.moveItem(at: downloadedTmpURL, to: localZipURL)

                // 2. Strict CryptoKit SHA-256 verification
                onStatus(.verifying)
                let actualHash = try Self.sha256Hex(ofFile: localZipURL)
                guard actualHash == expectedHash else {
                    finish(.failed("Checksum error"))
                    return
                }

                // 3. Unpack via ditto & validate bundle ID + codesign
                let extractDir = tempDir.appendingPathComponent("extracted", isDirectory: true)
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

                guard Self.runTool("/usr/bin/ditto", args: ["-x", "-k", localZipURL.path, extractDir.path]) == 0 else {
                    finish(.failed("Unpack failed"))
                    return
                }

                let newAppURL = extractDir.appendingPathComponent("VibePAD.app", isDirectory: true)
                guard FileManager.default.fileExists(atPath: newAppURL.path),
                      let newBundle = Bundle(url: newAppURL),
                      newBundle.bundleIdentifier == Self.expectedBundleID else {
                    finish(.failed("Invalid bundle"))
                    return
                }

                _ = Self.runTool("/usr/bin/xattr", args: ["-cr", newAppURL.path])
                guard Self.runTool("/usr/bin/codesign", args: ["--verify", "--deep", "--strict", newAppURL.path]) == 0 else {
                    finish(.failed("Sign verify err"))
                    return
                }

                // 4. Verify current running target is a writable .app bundle
                let targetAppURL = Bundle.main.bundleURL
                let parentDir = targetAppURL.deletingLastPathComponent()
                guard targetAppURL.pathExtension == "app",
                      FileManager.default.isWritableFile(atPath: parentDir.path) else {
                    finish(.failed("App read-only"))
                    return
                }

                onStatus(.installing(release.tag_name))

                // 5. Stage atomic swap + relaunch script AFTER cleanly releasing ALS & Taptic hardware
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
                if urlErr.code == .timedOut {
                    finish(.failed("Timed out"))
                } else if urlErr.code == .notConnectedToInternet || urlErr.code == .networkConnectionLost {
                    finish(.failed("Offline"))
                } else {
                    finish(.failed("Network error"))
                }
            } catch {
                finish(.failed("Update failed"))
            }
        }
        return true
    }

    private static func fetchWithHardDeadline(
        request: URLRequest,
        session: URLSession,
        deadlineSeconds: Double
    ) async throws -> (Data, URLResponse) {
        try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask {
                try await session.data(for: request)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0.5, deadlineSeconds) * 1_000_000_000))
                throw URLError(.timedOut)
            }
            guard let first = try await group.next() else {
                throw URLError(.unknown)
            }
            group.cancelAll()
            return first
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

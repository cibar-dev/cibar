import AppKit
import Foundation
import Observation
import Security
import UserNotifications

/// Checks GitHub for a newer CIBar release (once a day when automatic checks are on, and on demand)
/// and installs it: downloads the notarised disk image attached to the release, checks that the app
/// inside is signed by the same developer as this copy and accepted by Gatekeeper, swaps it in place
/// of this copy and relaunches. Anything it can't do safely falls back to opening the download.
@MainActor
@Observable
final class Updater {
    static let shared = Updater()
    static let repo = "cibar-dev/cibar"

    struct Release: Equatable {
        let version: String
        let page: URL
        let download: URL
        let dmg: URL?
    }

    enum Phase: Equatable {
        case idle, downloading, installing
        case failed(String)
    }

    private(set) var available: Release?
    private(set) var checking = false
    private(set) var lastChecked: Date?
    private(set) var lastError: String?
    private(set) var phase: Phase = .idle

    private let defaults = UserDefaults.standard
    private var timer: Timer?

    var automatic: Bool {
        get { defaults.object(forKey: "checkUpdates") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "checkUpdates"); schedule() }
    }

    /// Install new versions as soon as they're found (needs `automatic` for the daily check).
    var autoInstall: Bool {
        get { defaults.object(forKey: "installUpdates") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "installUpdates") }
    }

    /// The running app's version ("0" when run outside a bundle, e.g. `swift run`).
    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    var busy: Bool { phase == .downloading || phase == .installing }

    func start() {
        announceIfUpdated()
        schedule()
        if automatic { Task { await check() } }
    }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard automatic else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { _ in
            Task { @MainActor in await Updater.shared.check() }
        }
    }

    func check() async {
        guard !checking, !busy else { return }
        checking = true
        defer { checking = false; lastChecked = Date() }
        struct Asset: Decodable { let name: String; let browser_download_url: String }
        struct Latest: Decodable { let tag_name: String; let html_url: String; let assets: [Asset]; let draft: Bool?; let prerelease: Bool? }

        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("CIBar/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await Providers.session.data(for: req)
            switch (resp as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200: break
            case 404: lastError = nil; available = nil; return   // no release published yet
            case let code: throw ProviderError("GitHub returned HTTP \(code)")
            }
            let latest = try JSONDecoder().decode(Latest.self, from: data)
            let version = latest.tag_name.hasPrefix("v") ? String(latest.tag_name.dropFirst()) : latest.tag_name
            lastError = nil
            guard Self.isNewer(version, than: currentVersion), latest.draft != true, latest.prerelease != true,
                  let page = URL(string: latest.html_url) else { available = nil; return }
            let dmg = latest.assets.first { $0.name.hasSuffix(".dmg") }.flatMap { URL(string: $0.browser_download_url) }
            let release = Release(version: version, page: page, download: dmg ?? page, dmg: dmg)
            available = release
            if autoInstall, installBlocker(release) == nil {
                await install()
            } else {
                notifyOnce(release)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Opens the release download in the browser (the manual way).
    func download() {
        if let r = available { NSWorkspace.shared.open(r.download) }
    }

    // MARK: Installing

    /// Why this copy can't update itself, or nil when it can.
    func installBlocker(_ release: Release? = nil) -> String? {
        guard let release = release ?? available else { return "No update found" }
        guard release.dmg != nil else { return "The release has no disk image" }
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app" else { return "Not running from an app bundle" }
        if app.path.contains("/AppTranslocation/") { return "Move CIBar to your Applications folder first" }
        guard FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
            return "CIBar's folder isn't writable"
        }
        guard Self.teamID(of: app) != nil else { return "This copy isn't signed by a developer" }
        return nil
    }

    /// Download, verify, replace this copy and relaunch. On failure, leaves the current copy untouched.
    func install() async {
        guard let release = available, !busy else { return }
        if let reason = installBlocker(release) { phase = .failed(reason); return }
        let app = Bundle.main.bundleURL
        let fm = FileManager.default
        var work: URL?
        do {
            phase = .downloading
            let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
            work = staging
            var req = URLRequest(url: release.dmg!)
            req.setValue("CIBar/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            let (tmp, resp) = try await URLSession.shared.download(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw ProviderError("Download failed") }
            let dmg = staging.appendingPathComponent("CIBar.dmg")
            try fm.moveItem(at: tmp, to: dmg)

            phase = .installing
            let mount = staging.appendingPathComponent("mnt")
            try fm.createDirectory(at: mount, withIntermediateDirectories: true)
            try await Self.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-noautoopen", "-readonly", "-quiet",
                                                    "-mountpoint", mount.path, dmg.path])
            let staged = staging.appendingPathComponent("CIBar.app")
            do {
                try await Self.run("/usr/bin/ditto", [mount.appendingPathComponent("CIBar.app").path, staged.path])
            } catch {
                try? await Self.run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path])
                throw ProviderError("The disk image has no CIBar.app")
            }
            try? await Self.run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path])

            try await verify(staged, version: release.version)
            _ = try fm.replaceItemAt(app, withItemAt: staged)
            try? fm.removeItem(at: staging)
            relaunch(app)
        } catch {
            if let work { try? fm.removeItem(at: work) }
            phase = .failed(error.localizedDescription)
        }
    }

    /// The new copy must be CIBar, the advertised version, signed by this copy's developer, and pass Gatekeeper.
    private func verify(_ staged: URL, version: String) async throws {
        guard let team = Self.teamID(of: Bundle.main.bundleURL) else { throw ProviderError("This copy isn't signed") }
        let id = Bundle.main.bundleIdentifier ?? "dev.cibar.app"
        let info = Bundle(url: staged)?.infoDictionary
        guard info?["CFBundleIdentifier"] as? String == id else { throw ProviderError("The download isn't CIBar") }
        guard info?["CFBundleShortVersionString"] as? String == version else {
            throw ProviderError("The download is not version \(version)")
        }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let text = "anchor apple generic and identifier \"\(id)\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecStaticCodeCreateWithPath(staged as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else {
            throw ProviderError("Couldn't read the download's signature")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw ProviderError("The download's signature doesn't match this copy's developer")
        }
        do {
            try await Self.run("/usr/sbin/spctl", ["--assess", "--type", "execute", staged.path])
        } catch {
            throw ProviderError("Gatekeeper rejected the download")
        }
    }

    /// Opens the new copy once this one has quit.
    private func relaunch(_ app: URL) {
        defaults.set(currentVersion, forKey: "updatedFrom")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while /bin/kill -0 \"$0\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$1\"",
                       String(ProcessInfo.processInfo.processIdentifier), app.path]
        do {
            try p.run()
            NSApp.terminate(nil)
        } catch {
            phase = .failed("Installed, but couldn't relaunch: quit and open CIBar again")
        }
    }

    /// After an update, say so once.
    private func announceIfUpdated() {
        guard let from = defaults.string(forKey: "updatedFrom") else { return }
        defaults.removeObject(forKey: "updatedFrom")
        guard Self.isNewer(currentVersion, than: from) else { return }
        let content = UNMutableNotificationContent()
        content.title = "CIBar updated to \(currentVersion)"
        content.body = "Click to see what's new."
        content.userInfo = ["url": "https://github.com/\(Self.repo)/releases/tag/v\(currentVersion)"]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "updated-\(currentVersion)", content: content, trigger: nil))
    }

    /// One notification per new version, however many times it's seen.
    private func notifyOnce(_ release: Release) {
        guard defaults.string(forKey: "notifiedVersion") != release.version else { return }
        defaults.set(release.version, forKey: "notifiedVersion")
        let content = UNMutableNotificationContent()
        content.title = "CIBar \(release.version) is available"
        content.body = "You have \(currentVersion). Click to download the update."
        content.userInfo = ["url": release.download.absoluteString]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "update-\(release.version)", content: content, trigger: nil))
    }

    // MARK: Helpers

    static func teamID(of url: URL) -> String? {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }

    nonisolated static func run(_ tool: String, _ args: [String]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.terminationHandler = { p in
                if p.terminationStatus == 0 { cont.resume() }
                else { cont.resume(throwing: ProviderError("\((tool as NSString).lastPathComponent) failed (\(p.terminationStatus))")) }
            }
            do { try p.run() } catch { cont.resume(throwing: error) }
        }
    }

    /// Numeric comparison of dotted versions: 1.10.0 > 1.9.2.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }
}

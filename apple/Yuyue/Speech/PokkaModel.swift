import AVFoundation
import Foundation
import Observation
import SwiftUI
import Synchronization
import YuyueCore

/// 跨端多语种离线神经朗读与本地克隆模型（`Pokka 1.1`，Apache-2.0，纯 Rust `pokka-core` 引擎）。
///
/// 双档可选：
/// - 精简版（Mini，`pokka-mini-q8`，约 162 MB）：15 语 30 音色，全端默认推荐；
/// - 标准版（Standard，`pokka-q8`，约 497 MB）：25 语 40 音色（含粤语），音质与克隆相似度更高。
///
/// 下载链路优先尝试魔搭（ModelScope）国内源 / GitHub Releases 合并压缩包，若尚未同步则自动无感回退至
/// `hf-mirror.com` / `huggingface.co`（`bgub/pokka`）逐文件断点续传，全链路核对 SHA-256 摘要。
nonisolated enum PokkaModel {
    static let ready = Notification.Name("yuyue.pokkaReady")

    static let miniFolderName = "pokka-mini-1_1"
    static let standardFolderName = "pokka-standard-1_1"

    static let miniArchiveName = "pokka-mini-1_1.zip"
    static let standardArchiveName = "pokka-standard-1_1.zip"

    static let miniHfDir = "pokka-mini-q8"
    static let standardHfDir = "pokka-q8"

    static let miniMegabytes = 162
    static let standardMegabytes = 497

    static let preferredTierKey = "pokka.preferredTier"

    #if os(iOS)
    static let deviceUnsupported = ProcessInfo.processInfo.physicalMemory < 3_000_000_000
    static let standardSupported = ProcessInfo.processInfo.physicalMemory >= 5_500_000_000
    #else
    static let deviceUnsupported = false
    static let standardSupported = true
    #endif

    static func tierSupported(_ tier: PokkaTier) -> Bool {
        guard !deviceUnsupported else { return false }
        return tier == .mini || standardSupported
    }

    static func folderName(for tier: PokkaTier) -> String {
        switch tier {
        case .mini: miniFolderName
        case .standard: standardFolderName
        }
    }

    static func archiveName(for tier: PokkaTier) -> String {
        switch tier {
        case .mini: miniArchiveName
        case .standard: standardArchiveName
        }
    }

    static func hfDir(for tier: PokkaTier) -> String {
        switch tier {
        case .mini: miniHfDir
        case .standard: standardHfDir
        }
    }

    static func megabytes(for tier: PokkaTier) -> Int {
        switch tier {
        case .mini: miniMegabytes
        case .standard: standardMegabytes
        }
    }

    static func folder(_ dataDir: URL, tier: PokkaTier) -> URL {
        Aligner.folder(dataDir).appending(path: folderName(for: tier), directoryHint: .isDirectory)
    }

    static var preferredTier: PokkaTier {
        let raw = UserDefaults.standard.string(forKey: preferredTierKey) ?? "mini"
        if raw == "standard", standardSupported {
            return .standard
        }
        return .mini
    }

    static func setPreferredTier(_ tier: PokkaTier) {
        let effective: PokkaTier = (tier == .standard && !standardSupported) ? .mini : tier
        UserDefaults.standard.set(effective == .standard ? "standard" : "mini", forKey: preferredTierKey)
    }

    static func installed(_ dataDir: URL, tier: PokkaTier) -> Bool {
        guard tierSupported(tier) else { return false }
        return pokkaTierInstalled(dir: folder(dataDir, tier: tier).path(percentEncoded: false), tier: tier)
    }

    static func activeTier(in dataDir: URL) -> PokkaTier? {
        guard !deviceUnsupported else { return nil }
        let pref = preferredTier
        if installed(dataDir, tier: pref) { return pref }
        let other: PokkaTier = (pref == .mini) ? .standard : .mini
        if installed(dataDir, tier: other) { return other }
        return nil
    }

    static var isAnyInstalled: Bool {
        guard let ctx = LiveVoiceModel.context else { return false }
        return activeTier(in: ctx.dataDir) != nil
    }

    static func isInstalled(_ tier: PokkaTier) -> Bool {
        guard let ctx = LiveVoiceModel.context else { return false }
        return installed(ctx.dataDir, tier: tier)
    }

    static var activeTier: PokkaTier? {
        guard let ctx = LiveVoiceModel.context else { return nil }
        return activeTier(in: ctx.dataDir)
    }

    static var isReadyToSpeak: Bool {
        isAnyInstalled
    }

    static let miniLanguages: Set<String> = Set(pokkaSupportedLanguages(tier: .mini))
    static let standardLanguages: Set<String> = Set(pokkaSupportedLanguages(tier: .standard))

    static func supportedLanguages(for tier: PokkaTier) -> Set<String> {
        tier == .standard ? standardLanguages : miniLanguages
    }

    static func supportsLanguage(_ tag: String, tier: PokkaTier? = nil) -> Bool {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let norm = pokkaNormalizeLanguage(raw: trimmed)
        let primary = norm.split(separator: "-").first.map(String.init)?.lowercased() ?? norm.lowercased()
        let allowed = tier ?? (standardSupported ? .standard : .mini)
        return supportedLanguages(for: allowed).contains(primary)
    }

    static func allSpeakers(tier: PokkaTier? = nil) -> [PokkaVoiceSpec] {
        let resolved: PokkaTier = tier ?? (standardSupported ? .standard : .mini)
        return pokkaBuiltinVoices(tier: resolved)
    }

    static func builtinVoices(for language: String, tier: PokkaTier? = nil) -> [PokkaVoice] {
        guard !deviceUnsupported else { return [] }
        let catalogTier = tier ?? activeTier ?? (standardSupported ? .standard : .mini)
        guard supportsLanguage(language, tier: catalogTier) else { return [] }
        let want = pokkaNormalizeLanguage(raw: language).split(separator: "-").first.map(String.init)?.lowercased() ?? "zh"
        return allSpeakers(tier: catalogTier)
            .filter { $0.lang.lowercased() == want }
            .map(PokkaVoice.init(spec:))
    }

    static func defaultNarrator(for language: String) -> PokkaVoice? {
        guard let active = activeTier, supportsLanguage(language, tier: active) else { return nil }
        let list = builtinVoices(for: language, tier: active)
        return list.first(where: { $0.spec.narrator }) ?? list.first
    }

    static func find(_ id: String) -> PokkaVoice? {
        guard id.hasPrefix("pokka.") else { return nil }
        return allSpeakers(tier: .standard).first(where: { $0.id == id }).map(PokkaVoice.init(spec:))
    }

    static func requiredTier(for spec: PokkaVoiceSpec) -> PokkaTier {
        if !spec.mini { return .standard }
        if let active = activeTier { return active }
        return preferredTier
    }

    static func isVoiceInstalled(_ spec: PokkaVoiceSpec, in dataDir: URL) -> Bool {
        if !spec.mini {
            return installed(dataDir, tier: .standard)
        }
        return activeTier(in: dataDir) != nil
    }

    /// Ensures the requested Pokka tier is installed locally: tries fast single-zip archive first,
    /// then falls back cleanly to per-file SHA-256 verified downloads from Hugging Face / hf-mirror.
    @concurrent
    static func ensureInstalled(
        tier: PokkaTier,
        into dataDir: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard tierSupported(tier) else { throw PokkaModelError.unsupported }
        let target = folder(dataDir, tier: tier)
        if installed(dataDir, tier: tier) {
            progress(1.0)
            return
        }

        let files = pokkaTierFiles(tier: tier)
        let totalBytes = files.reduce(Int64(0)) { $0 + Int64($1.sizeBytes) }
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: true)

        let free = (try? target.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        if let free, free < totalBytes + 64 * 1024 * 1024 {
            throw CocoaError(.fileWriteOutOfSpace)
        }

        // 1. Optional fast path: single archive from ModelScope / GitHub Releases `models-1`.
        let archive = archiveName(for: tier)
        let partZip = Aligner.folder(dataDir).appending(path: ".\(folderName(for: tier)).zip.part")
        let archiveURLs = ModelDownload.candidateURLs(for: archive)
        var archiveSucceeded = false
        do {
            try await ModelDownload.downloadWithResume(
                urls: archiveURLs,
                to: partZip,
                expectedBytes: nil,
                expectedBlake3: nil
            ) { done, total in
                let denom = max(total, totalBytes, 1)
                progress(min(0.95, max(0, Double(done) / Double(denom) * 0.95)))
            }
            let stage = Aligner.folder(dataDir).appending(path: ".\(folderName(for: tier))-unpack-\(UUID().uuidString)", directoryHint: .isDirectory)
            defer { try? fm.removeItem(at: stage) }
            try unpackModel(zip: partZip.path(percentEncoded: false), to: stage.path(percentEncoded: false))
            if pokkaTierInstalled(dir: stage.path(percentEncoded: false), tier: tier) {
                try? fm.removeItem(at: target)
                try fm.moveItem(at: stage, to: target)
                try? fm.removeItem(at: partZip)
                archiveSucceeded = true
            } else {
                try? fm.removeItem(at: partZip)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Archive may not be mirrored yet; remove empty/HTML error temp and fall back to HF per-file download.
            try? fm.removeItem(at: partZip)
        }

        if archiveSucceeded {
            progress(1.0)
            return
        }

        // 2. Direct per-file fallback from `bgub/pokka` (hf-mirror.com in China / huggingface.co globally) with SHA-256 verification.
        let hfPrefix = "https://huggingface.co/bgub/pokka/resolve/main/\(hfDir(for: tier))/"
        var completedBytes: Int64 = 0
        for file in files {
            let dst = target.appending(path: file.relPath)
            if let existingSize = ModelDownload.fileSize(dst), existingSize == Int64(file.sizeBytes) {
                completedBytes += Int64(file.sizeBytes)
            }
        }
        let denom = max(totalBytes, 1)
        if completedBytes > 0 {
            progress(min(0.99, Double(completedBytes) / Double(denom)))
        }

        for file in files {
            try Task.checkCancellation()
            let dst = target.appending(path: file.relPath)
            if let existingSize = ModelDownload.fileSize(dst), existingSize == Int64(file.sizeBytes) {
                continue
            }
            let parent = dst.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let part = parent.appending(path: ".\(dst.lastPathComponent).part")
            guard let hfURL = URL(string: hfPrefix + file.relPath) else {
                throw URLError(.badURL)
            }
            let urls = ModelDownload.huggingFaceFallbackURLs(for: hfURL)
            let baseDone = completedBytes
            let fileBytes = Int64(file.sizeBytes)
            try await ModelDownload.downloadWithResume(
                urls: urls,
                to: part,
                expectedBytes: fileBytes,
                expectedBlake3: "sha256:\(file.sha256)"
            ) { done, _ in
                let overall = min(denom, baseDone + min(done, fileBytes))
                progress(min(0.99, max(0, Double(overall) / Double(denom))))
            }
            try? fm.removeItem(at: dst)
            try fm.moveItem(at: part, to: dst)
            completedBytes += fileBytes
            progress(min(0.99, Double(completedBytes) / Double(denom)))
        }

        guard installed(dataDir, tier: tier) else {
            throw PokkaModelError.incompleteDownload
        }
        progress(1.0)
    }
}

nonisolated enum PokkaModelError: LocalizedError {
    case unsupported
    case notInstalled
    case standardRequired
    case incompleteDownload
    case voiceFileMissing

    var errorDescription: String? {
        switch self {
        case .unsupported:
            String(localized: "当前设备内存不足，无法运行 Pokka 离线语音")
        case .notInstalled:
            String(localized: "Pokka 离线语音包尚未下载")
        case .standardRequired:
            String(localized: "该语种需要下载 Pokka 标准版（约 497 MB）")
        case .incompleteDownload:
            String(localized: "Pokka 离线语音包校验未通过，请重新下载")
        case .voiceFileMissing:
            String(localized: "未找到对应的本地克隆音频文件")
        }
    }
}

/// 持有单个 `PokkaEngine` 实例，串行执行合成与本地克隆编码，并支持随时取消或切换档位。
actor PokkaEngineHost {
    static let shared = PokkaEngineHost()

    private var held: (bundleDir: URL, tier: PokkaTier, engine: PokkaEngine)?

    private func openIfNeeded(dataDir: URL, tier: PokkaTier) throws -> PokkaEngine {
        let dir = PokkaModel.folder(dataDir, tier: tier)
        if let held, held.bundleDir == dir {
            return held.engine
        }
        guard PokkaModel.installed(dataDir, tier: tier) else {
            throw tier == .standard ? PokkaModelError.standardRequired : PokkaModelError.notInstalled
        }
        held?.engine.cancel()
        held = nil
        let engine = try PokkaEngine.open(bundleDir: dir.path(percentEncoded: false))
        held = (dir, tier, engine)
        return engine
    }

    func computeBackend() -> PokkaCompute? {
        held?.engine.computeBackend()
    }

    func synthesize(
        dataDir: URL,
        tier: PokkaTier,
        voiceRef: String,
        text: String,
        textLang: String,
        seed: UInt64 = 0
    ) throws -> PokkaAudio {
        let engine = try openIfNeeded(dataDir: dataDir, tier: tier)
        return try engine.synthesize(
            voiceRef: voiceRef,
            text: text,
            textLang: textLang,
            seed: seed
        )
    }

    func createVoice(
        dataDir: URL,
        samples: [Float],
        sampleRate: UInt32,
        outPath: String
    ) throws -> UInt32 {
        guard let tier = PokkaModel.activeTier(in: dataDir) else {
            throw PokkaModelError.notInstalled
        }
        let engine = try openIfNeeded(dataDir: dataDir, tier: tier)
        return try engine.createVoice(
            samples: samples,
            sampleRate: sampleRate,
            outPath: outPath
        )
    }

    func cancel() {
        held?.engine.cancel()
    }

    func close() {
        held?.engine.cancel()
        held = nil
    }
}

/// Pokka 1.1 双档离线模型的下载与状态管理器。
@MainActor @Observable
final class PokkaDownload {
    static let shared = PokkaDownload()

    enum Phase: Equatable {
        case unsupported
        case idle
        case downloading(Double)
        case paused(Double)
        case ready
        case failed

        enum Kind: Equatable { case unsupported, idle, downloading, paused, ready, failed }

        var kind: Kind {
            switch self {
            case .unsupported: .unsupported
            case .idle: .idle
            case .downloading: .downloading
            case .paused: .paused
            case .ready: .ready
            case .failed: .failed
            }
        }
    }

    private static let pendingVoiceKey = "pokka.pendingVoice"

    private(set) var preferredTier: PokkaTier = PokkaModel.preferredTier
    private(set) var miniPhase: Phase = PokkaModel.deviceUnsupported ? .unsupported : .idle
    private(set) var standardPhase: Phase = PokkaModel.standardSupported ? .idle : .unsupported
    private(set) var pendingVoice: [String: String] = [:]

    var phase: Phase {
        phase(for: preferredTier)
    }

    func phase(for tier: PokkaTier) -> Phase {
        tier == .standard ? standardPhase : miniPhase
    }

    private func setPhase(_ next: Phase, for tier: PokkaTier) {
        if tier == .standard {
            standardPhase = next
        } else {
            miniPhase = next
        }
    }

    var isDownloadingAny: Bool {
        miniPhase.kind == .downloading || standardPhase.kind == .downloading
    }

    @ObservationIgnored private var miniRunID: UInt64 = 0
    @ObservationIgnored private var standardRunID: UInt64 = 0
    @ObservationIgnored private var miniTask: Task<Void, Never>?
    @ObservationIgnored private var standardTask: Task<Void, Never>?

    private init() {
        if let saved = UserDefaults.standard.dictionary(forKey: Self.pendingVoiceKey) as? [String: String] {
            pendingVoice = saved
        }
        refresh()
    }

    func selectTier(_ tier: PokkaTier) {
        guard PokkaModel.tierSupported(tier) else { return }
        PokkaModel.setPreferredTier(tier)
        preferredTier = PokkaModel.preferredTier
        refresh()
    }

    func queueSelection(_ voiceID: String, for bookKey: String, tier: PokkaTier? = nil) {
        let targetTier: PokkaTier = {
            if let tier { return tier }
            if let spec = PokkaModel.find(voiceID)?.spec, !spec.mini { return .standard }
            return preferredTier
        }()
        guard PokkaModel.tierSupported(targetTier) else { return }
        pendingVoice[bookKey] = voiceID
        UserDefaults.standard.set(pendingVoice, forKey: Self.pendingVoiceKey)
        if phase(for: targetTier) == .ready {
            applyPendingVoices()
        } else if phase(for: targetTier) == .idle || phase(for: targetTier) == .failed || phase(for: targetTier).kind == .paused {
            start(tier: targetTier)
        }
    }

    func pendingVoiceName(for bookKey: String) -> String? {
        guard let id = pendingVoice[bookKey] else { return nil }
        return PokkaModel.allSpeakers(tier: .standard).first(where: { $0.id == id })?.name
    }

    /// Snapshots and clears queued voice selections BEFORE posting `Player.voicePreferenceChanged`
    /// to avoid synchronous re-entrancy (`LESSONS.md`).
    func applyPendingVoices() {
        guard !pendingVoice.isEmpty, let dataDir = LiveVoiceModel.context?.dataDir else { return }
        var readyEntries: [(String, String)] = []
        var remaining: [String: String] = [:]
        for (bookKey, voiceID) in pendingVoice {
            if let spec = PokkaModel.find(voiceID)?.spec {
                if PokkaModel.isVoiceInstalled(spec, in: dataDir) {
                    readyEntries.append((bookKey, voiceID))
                } else {
                    remaining[bookKey] = voiceID
                }
            } else if PokkaModel.activeTier(in: dataDir) != nil {
                readyEntries.append((bookKey, voiceID))
            } else {
                remaining[bookKey] = voiceID
            }
        }
        guard !readyEntries.isEmpty else { return }
        pendingVoice = remaining
        if remaining.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.pendingVoiceKey)
        } else {
            UserDefaults.standard.set(remaining, forKey: Self.pendingVoiceKey)
        }
        for (bookKey, voiceID) in readyEntries {
            let lang = bookKey.hasPrefix("player.voice.")
                ? String(bookKey.dropFirst("player.voice.".count))
                : bookKey
            Player.saveVoicePreference(voiceID, for: lang, notify: false)
        }
        NotificationCenter.default.post(name: Player.voicePreferenceChanged, object: nil)
    }

    func refresh() {
        preferredTier = PokkaModel.preferredTier
        guard let dataDir = LiveVoiceModel.context?.dataDir else {
            miniPhase = PokkaModel.deviceUnsupported ? .unsupported : .idle
            standardPhase = PokkaModel.standardSupported ? .idle : .unsupported
            return
        }
        refreshTier(.mini, dataDir: dataDir)
        refreshTier(.standard, dataDir: dataDir)
    }

    private func refreshTier(_ tier: PokkaTier, dataDir: URL) {
        if !PokkaModel.tierSupported(tier) {
            setPhase(.unsupported, for: tier)
            return
        }
        let cur = phase(for: tier)
        if case .downloading = cur { return }
        let installed = PokkaModel.installed(dataDir, tier: tier)
        if case .paused = cur {
            if installed {
                setPhase(.ready, for: tier)
                applyPendingVoices()
            }
            return
        }
        setPhase(installed ? .ready : .idle, for: tier)
        if installed {
            applyPendingVoices()
        }
    }

    func start(tier: PokkaTier? = nil) {
        let target = tier ?? preferredTier
        guard PokkaModel.tierSupported(target), let ctx = LiveVoiceModel.context else { return }
        if target == .mini, miniTask != nil { return }
        if target == .standard, standardTask != nil { return }
        let dataDir = ctx.dataDir
        if PokkaModel.installed(dataDir, tier: target) {
            setPhase(.ready, for: target)
            applyPendingVoices()
            return
        }
        let currentRun: UInt64
        if target == .standard {
            standardRunID &+= 1
            currentRun = standardRunID
        } else {
            miniRunID &+= 1
            currentRun = miniRunID
        }
        let initialFrac: Double = if case .paused(let f) = phase(for: target) { f } else { 0 }
        setPhase(.downloading(initialFrac), for: target)
        let relay = ModelDownload.ProgressRelay { [weak self] frac in
            guard let self else { return }
            let activeRun = (target == .standard) ? self.standardRunID : self.miniRunID
            guard activeRun == currentRun, case .downloading = self.phase(for: target) else { return }
            self.setPhase(.downloading(frac), for: target)
        }
        let task = Task { [weak self] in
            defer {
                if let self {
                    let activeRun = (target == .standard) ? self.standardRunID : self.miniRunID
                    if activeRun == currentRun {
                        if target == .standard { self.standardTask = nil } else { self.miniTask = nil }
                    }
                }
            }
            do {
                try await PokkaModel.ensureInstalled(tier: target, into: dataDir) { frac in
                    relay.send(frac)
                }
                guard let self else { return }
                let activeRun = (target == .standard) ? self.standardRunID : self.miniRunID
                guard activeRun == currentRun else { return }
                let ok = PokkaModel.installed(dataDir, tier: target)
                self.setPhase(ok ? .ready : .failed, for: target)
                if ok {
                    PokkaModel.setPreferredTier(target)
                    self.preferredTier = target
                    self.applyPendingVoices()
                    NotificationCenter.default.post(name: PokkaModel.ready, object: nil)
                }
            } catch is CancellationError {
                guard let self else { return }
                let activeRun = (target == .standard) ? self.standardRunID : self.miniRunID
                if activeRun == currentRun, self.phase(for: target) != .ready, self.phase(for: target).kind != .paused {
                    self.setPhase(.idle, for: target)
                }
            } catch {
                guard let self else { return }
                let activeRun = (target == .standard) ? self.standardRunID : self.miniRunID
                if activeRun == currentRun {
                    self.setPhase(.failed, for: target)
                }
            }
        }
        if target == .standard {
            standardTask = task
        } else {
            miniTask = task
        }
    }

    func pause(tier: PokkaTier? = nil) {
        let target = tier ?? preferredTier
        guard case .downloading(let frac) = phase(for: target) else { return }
        if target == .standard {
            standardRunID &+= 1
            standardTask?.cancel()
            standardTask = nil
        } else {
            miniRunID &+= 1
            miniTask?.cancel()
            miniTask = nil
        }
        setPhase(.paused(frac), for: target)
    }

    func cancel(tier: PokkaTier? = nil) {
        let target = tier ?? preferredTier
        if target == .standard {
            standardRunID &+= 1
            standardTask?.cancel()
            standardTask = nil
        } else {
            miniRunID &+= 1
            miniTask?.cancel()
            miniTask = nil
        }
        if phase(for: target) != .ready {
            setPhase(.idle, for: target)
        }
    }

    func remove(tier: PokkaTier) {
        cancel(tier: tier)
        guard let ctx = LiveVoiceModel.context else { return }
        let dir = ctx.dataDir
        Task {
            await PokkaEngineHost.shared.close()
            let modelsDir = Aligner.folder(dir)
            try? FileManager.default.removeItem(at: PokkaModel.folder(dir, tier: tier))
            try? FileManager.default.removeItem(at: modelsDir.appending(path: ".\(PokkaModel.folderName(for: tier)).zip.part"))
            await MainActor.run { self.refresh() }
        }
    }

    func removeAll() {
        cancel(tier: .mini)
        cancel(tier: .standard)
        guard let ctx = LiveVoiceModel.context else { return }
        let dir = ctx.dataDir
        Task {
            await PokkaEngineHost.shared.close()
            let modelsDir = Aligner.folder(dir)
            for tier in [PokkaTier.mini, PokkaTier.standard] {
                try? FileManager.default.removeItem(at: PokkaModel.folder(dir, tier: tier))
                try? FileManager.default.removeItem(at: modelsDir.appending(path: ".\(PokkaModel.folderName(for: tier)).zip.part"))
            }
            await MainActor.run { self.refresh() }
        }
    }
}

/// Pokka 1.1 内置多语种离线旁白语音。
nonisolated struct PokkaVoice: Voice {
    let spec: PokkaVoiceSpec

    var id: String { spec.id }
    var name: String { spec.name }
    var qualityName: String? { String(localized: "Pokka 离线") }
    var isOffline: Bool { true }
    var summaryLine: String { spec.summary }

    func speaks(_ language: String) -> Bool {
        let targetTier: PokkaTier = spec.mini ? (PokkaModel.activeTier ?? .mini) : .standard
        guard PokkaModel.supportsLanguage(language, tier: targetTier) else { return false }
        let want = pokkaNormalizeLanguage(raw: language).split(separator: "-").first.map(String.init)?.lowercased() ?? ""
        return spec.lang.lowercased() == want
    }

    @concurrent func render(_ text: String, language: String) async throws -> Speech? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let ctx = LiveVoiceModel.context else {
            throw PokkaModelError.notInstalled
        }
        let targetTier: PokkaTier
        if !spec.mini {
            guard PokkaModel.installed(ctx.dataDir, tier: .standard) else {
                throw PokkaModelError.standardRequired
            }
            targetTier = .standard
        } else {
            guard let active = PokkaModel.activeTier(in: ctx.dataDir) else {
                throw PokkaModelError.notInstalled
            }
            targetTier = active
        }
        let rawLang = language.isEmpty ? (spec.variety.isEmpty ? spec.lang : spec.variety) : language
        let targetLang = pokkaNormalizeLanguage(raw: rawLang)
        let audio = try await PokkaEngineHost.shared.synthesize(
            dataDir: ctx.dataDir,
            tier: targetTier,
            voiceRef: spec.voiceKey,
            text: trimmed,
            textLang: targetLang
        )
        guard !audio.samples.isEmpty else { return nil }
        return CardVoice.speech(from: audio.samples, sampleRate: Double(audio.sampleRate))
    }
}

/// Pokka 1.1 本地克隆音色（由用户录制的 `VoiceCard` 编码生成 `.pkv`，无需参考文本，离线跨语种朗读）。
nonisolated struct PokkaClonedVoice: Voice {
    let id: String
    let name: String
    let voiceURL: URL
    let voiceLang: String

    var qualityName: String? { String(localized: "Pokka 本地克隆") }
    var isOffline: Bool { true }

    func speaks(_ language: String) -> Bool {
        let tier = PokkaModel.activeTier ?? .mini
        return PokkaModel.supportsLanguage(language, tier: tier)
    }

    @concurrent func render(_ text: String, language: String) async throws -> Speech? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let ctx = LiveVoiceModel.context, let tier = PokkaModel.activeTier(in: ctx.dataDir) else {
            throw PokkaModelError.notInstalled
        }
        let targetLang = pokkaNormalizeLanguage(raw: language.isEmpty ? voiceLang : language)
        let audio = try await PokkaEngineHost.shared.synthesize(
            dataDir: ctx.dataDir,
            tier: tier,
            voiceRef: voiceURL.path(percentEncoded: false),
            text: trimmed,
            textLang: targetLang
        )
        guard !audio.samples.isEmpty else { return nil }
        return CardVoice.speech(from: audio.samples, sampleRate: Double(audio.sampleRate))
    }
}

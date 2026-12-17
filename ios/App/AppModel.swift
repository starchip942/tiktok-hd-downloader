import SwiftUI
import UIKit

struct Job: Identifiable {
    enum State { case waiting, working, done, failed }
    let id = UUID()
    let link: URL
    let platform: Platform
    var state: State = .waiting
    var detail = "Waiting…"
    var progress: Double? = nil
}

@MainActor
final class AppModel: ObservableObject {
    @Published var jobs: [Job] = []
    private var running = false
    private let defaults = UserDefaults.standard

    init() {
        NotificationCenter.default.addObserver(forName: UIPasteboard.changedNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkClipboard() }
        }
    }

    // MARK: clipboard

    /// Called whenever the app opens. Saves a new supported link from the clipboard by itself.
    func checkClipboard() {
        let pb = UIPasteboard.general
        guard pb.changeCount != defaults.integer(forKey: "lastChangeCount") else { return }
        defaults.set(pb.changeCount, forKey: "lastChangeCount")
        guard pb.hasStrings || pb.hasURLs else { return }
        // Peeks at the kind of content without reading it (no paste prompt for non-links).
        pb.detectPatterns(for: [UIPasteboard.DetectionPattern.probableWebURL]) { result in
            guard case .success(let found) = result, found.contains(.probableWebURL) else { return }
            Task { @MainActor in
                let text = pb.string ?? pb.url?.absoluteString ?? ""
                self.submit(text, automatic: true)
            }
        }
    }

    private var seen: [String] {
        get { defaults.stringArray(forKey: "seenLinks") ?? [] }
        set { defaults.set(Array(newValue.suffix(300)), forKey: "seenLinks") }
    }

    // MARK: queue

    @discardableResult
    func submit(_ text: String, automatic: Bool = false) -> Bool {
        guard let url = findLink(in: text), let platform = Platform.detect(url) else { return false }
        let key = url.absoluteString
        if automatic && (seen.contains(key) || jobs.contains { $0.link == url && $0.state != .failed }) { return false }
        seen.append(key)
        jobs.insert(Job(link: url, platform: platform), at: 0)
        Task { await runQueue() }
        return true
    }

    func clearFinished() { jobs.removeAll { $0.state == .done || $0.state == .failed } }

    func retry(_ job: Job) {
        guard let i = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        jobs[i].state = .waiting
        jobs[i].detail = "Waiting…"
        Task { await runQueue() }
    }

    private func runQueue() async {
        guard !running else { return }
        running = true
        let bg = UIApplication.shared.beginBackgroundTask(withName: "save") {}
        while let i = jobs.lastIndex(where: { $0.state == .waiting }) {
            await process(jobs[i].id)
        }
        UIApplication.shared.endBackgroundTask(bg)
        running = false
    }

    private func update(_ id: UUID, _ change: (inout Job) -> Void) {
        if let i = jobs.firstIndex(where: { $0.id == id }) { change(&jobs[i]) }
    }

    private func process(_ id: UUID) async {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        update(id) { $0.state = .working; $0.detail = "Finding the best quality…"; $0.progress = nil }
        do {
            let found: Extraction
            switch job.platform {
            case .tiktok: found = try await TikTok.extract(job.link)
            case .youtube: found = try await YouTube.extract(job.link)
            case .twitter: found = try await Twitter.extract(job.link)
            case .instagram: found = try await Instagram.extract(job.link)
            }
            try await Saver.ensureAccess()

            let count = found.items.count
            var date = Date()
            for (n, item) in found.items.enumerated() {
                let label = count > 1 ? "\(n + 1) of \(count): " : ""
                try await save(item, id: id, label: label, date: date)
                date = date.addingTimeInterval(1)   // keeps carousels in order
            }
            var what = "Video"
            if count > 1 { what = "\(count) items" } else if case .photo? = found.items.first { what = "Photo" }
            update(id) { $0.state = .done; $0.progress = nil
                $0.detail = "\(what) saved to Photos" + (found.note.map { " · \($0)" } ?? "") }
        } catch {
            update(id) { $0.state = .failed; $0.progress = nil; $0.detail = error.localizedDescription }
        }
    }

    private func save(_ item: MediaItem, id: UUID, label: String, date: Date) async throws {
        let tmp = FileManager.default.temporaryDirectory
        let throttle = Throttle()
        func progress(_ prefix: String) -> (Int64, Int64) -> Void {
            return { done, total in
                Task { @MainActor in
                    guard Date().timeIntervalSince(throttle.last) > 0.25 else { return }
                    throttle.last = Date()
                    let mb = String(format: "%.1f", Double(done) / 1_000_000)
                    let of = total > 0 ? " of " + String(format: "%.1f", Double(total) / 1_000_000) : ""
                    self.update(id) { $0.detail = "\(label)\(prefix)\(mb)\(of) MB"; $0.progress = total > 0 ? Double(done) / Double(total) : nil }
                }
            }
        }

        switch item {
        case .video(let f):
            let raw = tmp.appendingPathComponent(UUID().uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: raw) }
            try await Downloader.fetch(f, to: raw, progress: progress("Downloading "))
            update(id) { $0.detail = "\(label)Cleaning and saving…"; $0.progress = nil }
            let clean = try await Saver.cleanVideo(video: raw, audio: nil)
            try await Saver.add(clean, isVideo: true, date: date)

        case .split(let v, let a):
            let rawV = tmp.appendingPathComponent(UUID().uuidString + ".mp4")
            let rawA = tmp.appendingPathComponent(UUID().uuidString + ".m4a")
            defer { try? FileManager.default.removeItem(at: rawV); try? FileManager.default.removeItem(at: rawA) }
            try await Downloader.fetch(v, to: rawV, progress: progress("Video "))
            try await Downloader.fetch(a, to: rawA, progress: progress("Sound "))
            update(id) { $0.detail = "\(label)Joining and saving…"; $0.progress = nil }
            let clean = try await Saver.cleanVideo(video: rawV, audio: rawA)
            try await Saver.add(clean, isVideo: true, date: date)

        case .photo(let f):
            let raw = tmp.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: raw) }
            try await Downloader.fetch(f, to: raw, progress: progress("Downloading "))
            let clean = try Saver.cleanPhoto(raw)
            try await Saver.add(clean, isVideo: false, date: date)
        }
    }
}

@MainActor final class Throttle { var last = Date.distantPast }

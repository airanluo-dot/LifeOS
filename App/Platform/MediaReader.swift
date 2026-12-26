import AVFoundation
import AVKit
import ImageIO
import LifeCore
import SwiftUI

struct MediaReader: View {
    @Bindable var workspace: Workspace
    let session: OpenLibrary
    let record: Record
    let reference: Reference
    let editable: Bool
    @State private var file: ViewerFile?
    @State private var player: AVPlayer?
    @State private var issue: String?
    @State private var start = 0
    @State private var end = 1
    @State private var current = 0
    @State private var playing = false
    @State private var pendingSeek = UUID()
    @State private var dragging = false
    @State private var playhead: Double = 0

    private var excerpt: Fragment? { record.fragment(reference) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                Button(tr("Export Original…")) { workspace.exportOriginal(record) }
            } else if let player {
                if record.kind == "video" {
                    VideoPlayer(player: player).frame(minHeight: 260)
                }
                HStack(spacing: 12) {
                    Button { toggle(player) } label: {
                        Label(playing ? tr("Pause") : tr("Play"), systemImage: playing ? "pause.fill" : "play.fill")
                    }
                    .labelStyle(.iconOnly).controlSize(.large)
                    .accessibilityIdentifier("media.play")
                    VStack(spacing: 3) {
                        Slider(value: $playhead, in: Double(start)...Double(end)) { editing in
                            dragging = editing
                            if !editing { seek(player, to: Int(playhead), play: playing) }
                        }
                        .accessibilityLabel(tr("Playback position"))
                        .accessibilityValue(timestamp(Int(playhead)))
                        HStack {
                            Text(timestamp(Int(playhead)))
                            Spacer()
                            Text(timestamp(end))
                        }.monospacedDigit().font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let part = excerpt {
                    Label(part.location, systemImage: "waveform")
                        .font(.callout).foregroundStyle(.secondary)
                } else if let active = activeCue {
                    Button {
                        player.pause()
                        workspace.open(record.ref(active.id), reason: active.location)
                    } label: {
                        Label(active.quote, systemImage: "text.quote")
                            .lineLimit(3).multilineTextAlignment(.leading)
                    }.buttonStyle(.link)
                }
            } else {
                ProgressView(tr("Preparing playback…"))
            }
            if editable {
                Button(tr("Edit Transcript…")) {
                    player?.pause()
                    workspace.prompt = Prompt(.transcript(record))
                }
                .controlSize(.small)
            }
        }
        .task(id: reference) { await load() }
        .onDisappear {
            pendingSeek = UUID()
            player?.pause()
            player?.currentItem?.cancelPendingSeeks()
            player = nil
            file = nil
        }
    }

    private var activeCue: Fragment? {
        record.content.fragments.first { part in
            if case let .media(lower, upper, _) = part.anchor { return current >= lower && current < upper }
            return false
        }
    }

    private func toggle(_ player: AVPlayer) {
        if playing { player.pause(); playing = false }
        else { seek(player, to: current >= end || current < start ? start : current, play: true) }
    }

    private func seek(_ player: AVPlayer, to location: Int, play: Bool) {
        let token = UUID()
        pendingSeek = token
        let time = CMTime(value: Int64(min(end, max(start, location))), timescale: 1_000)
        Task { @MainActor in
            let completed = await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            guard token == pendingSeek, self.player === player else { return }
            if completed && play { player.play() }
        }
    }

    private func load() async {
        do {
            let source = try await ViewerFile.make(for: record, in: session.store)
            let asset = AVURLAsset(url: source.url)
            let duration = try await asset.load(.duration)
            try Task.checkCancellation()
            let milliseconds = duration.seconds * 1_000
            guard milliseconds.isFinite, milliseconds >= 1, milliseconds < Double(Int.max) else {
                throw LibraryError.invalidRange
            }
            let length = Int(milliseconds.rounded(.up))
            var lower = 0, upper = length
            if let part = excerpt, case let .media(a, b, track) = part.anchor {
                guard track == "main", a >= 0, a < b, b <= length else { throw LibraryError.invalidAnchor }
                lower = a
                upper = b
            }
            let item = AVPlayerItem(asset: asset)
            item.forwardPlaybackEndTime = CMTime(value: Int64(upper), timescale: 1_000)
            let target = AVPlayer(playerItem: item)
            target.actionAtItemEnd = .pause
            let settled = await target.seek(to: CMTime(value: Int64(lower), timescale: 1_000),
                                            toleranceBefore: .zero, toleranceAfter: .zero)
            try Task.checkCancellation()
            guard settled else { throw LibraryError.invalidAnchor }
            start = lower
            end = upper
            current = lower
            playhead = Double(lower)
            file = source
            player = target
            if workspace.playOnOpen == reference {
                workspace.playOnOpen = nil
                target.play()
            }
            while !Task.isCancelled, self.player === target {
                let stamp = target.currentTime().seconds * 1_000
                if stamp.isFinite, stamp >= 0, stamp < Double(Int.max) {
                    let value = Int(stamp.rounded())
                    if value < lower || value > upper + 50 {
                        target.pause()
                        seek(target, to: lower, play: false)
                    }
                    current = max(lower, min(upper, value))
                    if !dragging { playhead = Double(current) }
                }
                playing = target.timeControlStatus != .paused
                if item.status == .failed { throw LibraryError.offline }
                try await Task.sleep(for: .milliseconds(160))
            }
        } catch is CancellationError { }
        catch { issue = userMessage(error) }
    }
}

struct ImageReader: View {
    let session: OpenLibrary
    let record: Record
    @State private var image: NSImage?
    @State private var issue: String?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 480)
                    .accessibilityLabel(record.content.title)
            } else if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
            } else { ProgressView(tr("Preparing preview…")) }
        }
        .task(id: record.ref) {
            do {
                let data = try await session.store.original(record.ref)
                let decoded = try await Task.detached(priority: .userInitiated) {
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 2_048
                    ]
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                    else { throw LibraryError.malformed }
                    return thumbnail
                }.value
                try Task.checkCancellation()
                image = NSImage(cgImage: decoded, size: .zero)
            } catch is CancellationError { }
            catch { issue = userMessage(error) }
        }
    }
}

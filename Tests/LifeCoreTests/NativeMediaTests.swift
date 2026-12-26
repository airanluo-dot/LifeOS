#if os(macOS)
import AVFoundation
import Foundation
import LifeCore
import PDFKit
import Testing

@Suite("Original media decoded by system frameworks")
struct NativeMediaTests {
    @Test @MainActor
    func sampleRegionMatchesTheSecondPage() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let items = try await SampleLibrary.populate(f.db)
        let pdf = try #require(items.first { $0.kind == "pdf" })
        let fragment = try #require(pdf.content.fragments.first)
        guard case let .pdf(page, x, y, width, height, _) = fragment.anchor else {
            Issue.record("Expected a page region")
            return
        }
        let data = try await f.db.original(pdf.ref)
        let doc = try #require(PDFDocument(data: data))
        #expect(doc.pageCount == 2)
        #expect(page == 2)
        let target = try #require(doc.page(at: page - 1))
        let bounds = target.bounds(for: .cropBox)
        let selection = CGRect(x: bounds.minX + CGFloat(x) * bounds.width, y: bounds.minY + CGFloat(y) * bounds.height,
                               width: CGFloat(width) * bounds.width, height: CGFloat(height) * bounds.height)
        let text = try #require(target.selection(for: selection)?.string)
        #expect(text.filter { !$0.isWhitespace }.contains(fragment.quote))
        #expect(doc.page(at: 0)?.string?.contains(fragment.quote) != true)
    }

    @Test func bothIntervalsContainAudioWithSilenceBetween() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let items = try await SampleLibrary.populate(f.db)
        let audio = try #require(items.first { $0.kind == "audio" })
        let file = f.dir.appendingPathComponent("evidence.m4a")
        try await f.db.original(audio.ref).write(to: file)
        let decoder = try AVAudioFile(forReading: file, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = decoder.processingFormat
        #expect(Double(decoder.length) / format.sampleRate >= 80)
        func peak(from second: Int, to end: Int) throws -> Float {
            decoder.framePosition = AVAudioFramePosition(Double(second) * format.sampleRate)
            let frames = AVAudioFrameCount(Double(end - second) * format.sampleRate)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            try decoder.read(into: buffer, frameCount: frames)
            let samples = try #require(buffer.floatChannelData?[0])
            var peak: Float = 0
            for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(samples[i])) }
            return peak
        }
        #expect(try peak(from: 18, to: 24) > 0.01)
        #expect(try peak(from: 45, to: 48) < 0.002)
        #expect(try peak(from: 75, to: 80) > 0.01)
    }
}
#endif

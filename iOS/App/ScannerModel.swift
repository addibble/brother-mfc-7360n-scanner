import ImageIO
import SwiftUI
import UIKit

func log(_ message: String) { NSLog("%@", message) }

struct Page: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let dpi: Int
    var thumbnail: UIImage
}

@MainActor
final class ScannerModel: ObservableObject {
    enum Status: Equatable { case searching, ready, scanning(String), failed(String) }

    @Published var status = Status.searching
    @Published var pages = [Page]()
    @AppStorage("color") var color = true
    @AppStorage("dpi") var dpi = 200

    private var host: String?
    private var port: UInt16 = 54921
    private var session: BrotherSession?
    private var cancelled = false
    private var discovery: Discovery?
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("scans")

    var isScanning: Bool { if case .scanning = status { return true }; return false }
    var canScan: Bool { host != nil && !isScanning }

    init() {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func start() {
        guard discovery == nil, host == nil else { return }
        #if DEBUG
        let env = ProcessInfo.processInfo.environment          // lets the simulator use Tests/fake_scanner.py
        if let h = env["SCAN_HOST"] {
            host = h
            port = env["SCAN_PORT"].flatMap(UInt16.init) ?? port
            status = .ready
            if env["SCAN_NOW"] != nil { scan() }
            return
        }
        #endif
        let d = Discovery(model: "MFC-7360N") { [weak self] host in
            Task { @MainActor in
                self?.host = host
                if self?.status == .searching { self?.status = .ready }
            }
        }
        d.start()
        discovery = d
    }

    func scan() {
        guard let host, !isScanning else { return }
        cancelled = false
        status = .scanning("Connecting…")
        UIApplication.shared.isIdleTimerDisabled = true
        let address = ScannerAddress(host: host, port: port), color = color, dpi = dpi, folder = folder
        Thread.detachNewThread {
            var problem: String?
            do {
                try Self.run(address, color: color, dpi: dpi, folder: folder,
                             opened: { s in DispatchQueue.main.sync { self.adopt(s) } },
                             progress: { text in DispatchQueue.main.async { if self.isScanning { self.status = .scanning(text) } } },
                             finished: { page in DispatchQueue.main.async { withAnimation { self.pages.append(page) } } })
            } catch ScanError.cancelled {
            } catch let e as ScanError { problem = Self.explain(e) } catch { problem = error.localizedDescription }
            DispatchQueue.main.async { self.finish(problem) }
        }
    }

    private func adopt(_ s: BrotherSession) -> Bool { session = s; return !cancelled }

    private func finish(_ problem: String?) {
        session = nil
        UIApplication.shared.isIdleTimerDisabled = false
        status = problem.map { .failed($0) } ?? .ready
        #if DEBUG
        if ProcessInfo.processInfo.environment["SCAN_EXPORT"] != nil, let first = pages.first {
            rotate(first)
            log("exported \(makePDF()?.path ?? "nothing")")
        }
        #endif
    }

    func cancel() {
        cancelled = true
        status = .scanning("Cancelling…")
        session?.cancel()
    }

    /// The scanner always uses the feeder when it holds paper, so there is no source to choose.
    private nonisolated static func run(_ address: ScannerAddress, color: Bool, dpi: Int, folder: URL,
                                        opened: (BrotherSession) -> Bool, progress: (String) -> Void, finished: (Page) -> Void) throws {
        let session = try BrotherSession(address)
        guard opened(session) else { throw ScanError.cancelled }
        var request = ScanRequest(color: color, dpi: dpi)
        do {
            try session.selectFeeder()
            request.source = .feeder
            request.height = ScannerLimits.feederHeight
        } catch ScanError.feederEmpty {}
        progress(request.source == .feeder ? "Scanning from the feeder…" : "Scanning from the glass…")
        try session.start(request)
        var number = 0
        while try session.nextPage() {
            number += 1
            if request.source == .feeder { progress("Scanning page \(number)…") }
            let url = folder.appendingPathComponent(UUID().uuidString + ".jpg")
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            let file = try FileHandle(forWritingTo: url)
            do {
                try session.readPage { try file.write(contentsOf: Data($0)) }
                try file.close()
            } catch {
                try? file.close()
                try? FileManager.default.removeItem(at: url)     // never keep a partial page
                throw error
            }
            guard let thumbnail = thumbnail(url) else { throw ScanError.protocolError("unreadable image") }
            finished(Page(url: url, dpi: dpi, thumbnail: thumbnail))
        }
    }

    private nonisolated static func explain(_ e: ScanError) -> String {
        switch e {
        case .unreachable: return "Can’t reach the scanner. Check that it’s on and that this iPhone is on the same Wi-Fi."
        case .busy: return "The scanner is busy. Try again in a minute."
        case .jam: return "Paper is jammed in the document feeder."
        case .coverOpen: return "The document feeder cover is open."
        default: return "The scan didn’t finish (\(e)). Wait a minute, then try again."
        }
    }

    // MARK: Pages

    private nonisolated static func thumbnail(_ url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 1200] as [CFString: Any]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }

    func delete(_ page: Page) {
        withAnimation { pages.removeAll { $0.id == page.id } }
        try? FileManager.default.removeItem(at: page.url)
    }

    func clear() { for p in pages { delete(p) } }

    /// Turns the page clockwise by changing its orientation tag, without recompressing it.
    func rotate(_ page: Page) {
        guard let i = pages.firstIndex(where: { $0.id == page.id }), let source = CGImageSourceCreateWithURL(page.url as CFURL, nil) else { return }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let next: [Int: Int] = [1: 6, 6: 3, 3: 8, 8: 1]
        let orientation = next[properties?[kCGImagePropertyOrientation] as? Int ?? 1] ?? 1
        let data = NSMutableData()
        guard let out = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil),
              CGImageDestinationCopyImageSource(out, source, [kCGImageDestinationOrientation: orientation] as CFDictionary, nil),
              (try? data.write(to: page.url, options: .atomic)) != nil, let t = Self.thumbnail(page.url) else { return }
        pages[i].thumbnail = t
    }

    func makePDF() -> URL? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = folder.appendingPathComponent("Scan \(formatter.string(from: Date())).pdf")
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792))
        do {
            try renderer.writePDF(to: url) { context in
                for page in pages {
                    autoreleasepool {
                        guard let image = UIImage(contentsOfFile: page.url.path) else { return }
                        let scale = 72 / CGFloat(page.dpi) * image.scale
                        let bounds = CGRect(x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale)
                        context.beginPage(withBounds: bounds, pageInfo: [:])
                        image.draw(in: bounds)
                    }
                }
            }
            return url
        } catch { status = .failed("Couldn’t create the PDF."); return nil }
    }
}

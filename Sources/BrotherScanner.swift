import Foundation

/// Client for the scan protocol Brother MFCs speak on TCP 54921.
///
///   connect            <- "+OK 200\r\n"  ("-NG 401\r\n" when busy)
///   ESC D ADF          <- 0x80 ready, 0xC2 feeder empty
///   ESC D FB           <- 0x80 (glass; accepted but ignored while the feeder is loaded)
///   ESC I R=,M=        <- 00 len 00 "xdpi,ydpi,source,mmW,pxW,mmH,pxH,"
///                         source is 1 for the feeder (height 0: no limit), 2 for the glass
///   ESC X R=,M=,C=,A=  <- records, then a one-byte status
///
/// Records are `type, u16 headerLen, header`; data records (bit 7 clear) follow
/// that with `u16 dataLen, data`. All integers are little endian.
/// 0x64 = JPEG chunk, 0x40 = one raw gray line, 0x82 = end of page.
///
/// Feeder pages follow each other unprompted. Their length is only known at the end, so the
/// JPEG header holds the requested height and a DNL segment before EOI holds the real one.
/// macOS ignores DNL and keeps the wrong height, so `FeederPage` moves it to the header.
///
/// Quirk: the scanner rounds the width down to a multiple of 16 and fills the rest of each
/// row with junk, so we ask for a rounded-up width and trim the result.
enum ScanError: Error, CustomStringConvertible {
    case unreachable(String), busy, feederEmpty, feederLoaded, jam, coverOpen, cancelled, disconnected
    case protocolError(String)

    var description: String {
        switch self {
        case .unreachable(let why): return "scanner unreachable: \(why)"
        case .busy: return "scanner busy"
        case .feederEmpty: return "document feeder is empty"
        case .feederLoaded: return "cannot use the glass while paper is in the document feeder"
        case .jam: return "document jam"
        case .coverOpen: return "scanner cover open"
        case .cancelled: return "scan cancelled"
        case .disconnected: return "scanner closed the connection"
        case .protocolError(let why): return "protocol error: \(why)"
        }
    }

    static func fromStatus(_ code: UInt8) -> ScanError {
        switch code {
        case 0x83: return .cancelled
        case 0xC2: return .feederEmpty
        case 0xC3: return .jam
        case 0xC4: return .coverOpen
        default: return .protocolError(String(format: "status 0x%02X", code))
        }
    }
}

enum ScanSource { case flatbed, feeder }

struct ScanRequest {
    var source = ScanSource.flatbed
    var color = true
    var dpi = 300
    // Region in 1/300 inch, the unit eSCL uses.
    var x = 0, y = 0, width = ScannerLimits.width, height = ScannerLimits.height
}

enum ScannerLimits {
    static let width = 2480, height = 3437   // 1/300 inch, as reported by the device
    static let feederHeight = 4200           // Legal; the feeder itself reports no limit
    static let minimum = 48
    static let resolutions = [100, 150, 200, 300, 400, 600]
}

struct ScannerAddress { var host: String; var port: UInt16 = 54921 }

final class BrotherSession {
    private var fd: Int32 = -1
    private var buffer = [UInt8](repeating: 0, count: 1 << 17)
    private var head = 0, tail = 0
    private let lock = NSLock()
    private var cancelled = false

    private(set) var pageWidth = 0, pageHeight = 0
    private var request = ScanRequest()
    private var command = [UInt8]()

    /// Connects, retrying while the scanner finishes a previous session.
    /// It can take several seconds to greet us while the carriage returns.
    init(_ address: ScannerAddress, busyRetry: TimeInterval = 20) throws {
        let deadline = Date().addingTimeInterval(busyRetry)
        while true {
            let s = try connectTCP(address)
            fd = s
            setTimeout(s, seconds: 15)
            do {
                let greeting = try readLine()
                if greeting.hasPrefix("+OK") { return }
                throw greeting.hasPrefix("-NG") ? ScanError.busy : ScanError.protocolError(greeting)
            } catch {
                Darwin.close(s)
                fd = -1
                head = 0; tail = 0
                guard Date() < deadline else { throw error }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }

    deinit { if fd >= 0 { Darwin.close(fd) } }

    /// Safe to call from another thread; the blocked reader then throws `.cancelled`.
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { return }
        cancelled = true
        let esc: [UInt8] = [0x1B, 0x52]
        _ = Darwin.send(fd, esc, 2, 0)
        shutdown(fd, SHUT_RDWR)
    }

    func selectFeeder() throws { try select("ADF") }

    private func select(_ name: String) throws {
        try send("D\n\(name)\n")
        let status = try readByte()
        guard status == 0x80 else { throw ScanError.fromStatus(status) }
    }

    /// Selects source, mode and resolution, and returns the scanner's limits. Moves no paper.
    @discardableResult
    func prepare(_ r: ScanRequest) throws -> [Int] {
        try select(r.source == .feeder ? "ADF" : "FB")
        var f = try capabilities(r.dpi, r.color ? "CGRAY" : "GRAY256")
        guard f[2] == (r.source == .feeder ? 1 : 2) else {
            throw r.source == .feeder ? ScanError.feederEmpty : ScanError.feederLoaded
        }
        if f[6] == 0 { f[6] = ScannerLimits.feederHeight * r.dpi / 300 }
        return f
    }

    /// Negotiates resolution and starts the scan. Follow with `nextPage()`.
    func start(_ r: ScanRequest) throws {
        request = r
        let f = try prepare(r)
        let mode = r.color ? "CGRAY" : "GRAY256"
        // Rows past the reported limit come back as garbage, so clamp.
        let x0 = min(max(0, r.x * r.dpi / 300), f[4] - 16), y0 = min(max(0, r.y * r.dpi / 300), f[6] - 16)
        let x1 = min(x0 + max(16, r.width * r.dpi / 300), f[4])
        let y1 = min(y0 + max(16, r.height * r.dpi / 300), f[6])
        pageWidth = x1 - x0
        pageHeight = y1 - y0
        let coding = r.color ? "C=JPEG\nJ=MIN\n" : "C=NONE\n"
        command = Array("X\nR=\(r.dpi),\(r.dpi)\nM=\(mode)\n\(coding)B=50\nN=50\nA=\(x0),\(y0),\(x0 + (pageWidth + 15) / 16 * 16),\(y1)\n".utf8)
        try send(command)
        setTimeout(fd, seconds: 60)   // lamp warm-up and carriage return
    }

    private func capabilities(_ dpi: Int, _ mode: String) throws -> [Int] {
        try send("I\nR=\(dpi),\(dpi)\nM=\(mode)\n")
        let status = try readByte()
        guard status == 0 else { throw ScanError.fromStatus(status) }
        let length = Int(try readU16())
        let reply = String(decoding: try read(length), as: UTF8.self)
        let f = reply.split(separator: ",").compactMap { Int($0) }
        guard f.count >= 7, f[0] == dpi, f[1] == dpi else {
            throw ScanError.protocolError("unexpected capabilities \(reply)")
        }
        return f
    }

    /// Waits for the first byte of a page. False once the scan has finished.
    func nextPage() throws -> Bool {
        let c = try peekByte()
        if c & 0x80 == 0 { return true }
        _ = try readByte()
        if c == 0x80 { return false }
        if c == 0x81 {             // another sheet is waiting; ask for it
            try send(command)
            return try nextPage()
        }
        throw ScanError.fromStatus(c)
    }

    /// Delivers the page as JPEG data: as it arrives from the glass, or once its
    /// length is known from the feeder.
    func readPage(_ sink: (ArraySlice<UInt8>) throws -> Void) throws {
        guard request.source == .feeder else { return try readRawPage(sink) }
        var page = FeederPage()
        try readRawPage { data in
            let ready = page.append(data)
            if !ready.isEmpty { try sink(ready) }
        }
        try sink(page.finish())
    }

    private func readRawPage(_ sink: (ArraySlice<UInt8>) throws -> Void) throws {
        var encoder: GrayJPEGEncoder?
        var firstChunk = true
        if !request.color {
            encoder = GrayJPEGEncoder(width: pageWidth, height: pageHeight, dpi: request.dpi)
        }
        while true {
            let type = try peekByte()
            if type == 0x80 || type == 0x81 { break }
            _ = try readByte()
            if type == 0x83 || type >= 0xC0 { throw ScanError.fromStatus(type) }
            _ = try read(Int(try readU16()))
            if type & 0x80 != 0 { break }      // end of page
            let data = try read(Int(try readU16()))
            switch (type, encoder) {
            case (0x64, nil):
                try sink(firstChunk ? Self.setJPEGWidth(data, pageWidth) : data)
                firstChunk = false
            case (0x40, let e?):
                e.append(line: data)
                if e.output.count > 1 << 15 { try sink(e.drain()) }
            default: throw ScanError.protocolError(String(format: "unexpected record 0x%02X", type))
            }
        }
        if let e = encoder { e.finish(pad: request.source == .flatbed); try sink(e.drain()) }
    }

    /// Trims a JPEG to `width` by editing its header. Lossless, because the
    /// padding we asked for never adds a whole 16-pixel block.
    static func setJPEGWidth(_ data: ArraySlice<UInt8>, _ width: Int) -> ArraySlice<UInt8> {
        var d = Array(data), i = 2
        while i + 9 <= d.count, d[i] == 0xFF {
            if (0xC0...0xC2).contains(d[i + 1]) {
                let old = Int(d[i + 7]) << 8 | Int(d[i + 8])
                if width < old, old - width < 16 { d[i + 7] = UInt8(width >> 8); d[i + 8] = UInt8(width & 255) }
                break
            }
            i += 2 + (Int(d[i + 2]) << 8 | Int(d[i + 3]))
        }
        return d[...]
    }

    // MARK: I/O

    private func send(_ body: String) throws { try send(Array(body.utf8)) }

    private func send(_ body: [UInt8]) throws {
        let packet = [0x1B] + body + [0x80]
        guard sendAll(fd, packet[...]) else { throw failure() }
    }

    private func failure() -> ScanError {
        lock.lock(); defer { lock.unlock() }
        return cancelled ? .cancelled : .disconnected
    }

    private func fill(_ count: Int) throws {
        if tail - head >= count { return }
        if head > 0 {
            buffer.replaceSubrange(0..<(tail - head), with: Array(buffer[head..<tail]))
            tail -= head; head = 0
        }
        while tail < count {
            let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + tail, $0.count - tail, 0) }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno == EAGAIN { throw ScanError.protocolError("scanner stopped responding") }
            guard n > 0 else { throw failure() }
            tail += n
        }
    }

    private func read(_ count: Int) throws -> ArraySlice<UInt8> {
        try fill(count)
        defer { head += count }
        return buffer[head..<(head + count)]
    }
    private func peekByte() throws -> UInt8 { try fill(1); return buffer[head] }
    private func readByte() throws -> UInt8 { try read(1).first! }
    private func readU16() throws -> UInt16 { let b = Array(try read(2)); return UInt16(b[0]) | UInt16(b[1]) << 8 }
    private func readLine() throws -> String {
        var line = [UInt8]()
        while line.count < 100 {
            let c = try readByte()
            if c == 10 { break }
            line.append(c)
        }
        return String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Holds back a JPEG until its DNL segment reveals the height, then writes that into the
/// header. A 600 dpi page can take minutes, so meanwhile it hands out empty comment
/// segments to keep the HTTP client from timing out.
struct FeederPage {
    static let keepAlive: TimeInterval = 5
    private var data = [UInt8](), sent = 0, last = Date()

    mutating func append(_ chunk: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        data += chunk
        if sent == 0 {
            // SOI and APP0 (JFIF must come first) don't depend on the height.
            guard data.count >= 6, data[2] == 0xFF, data[3] == 0xE0 else { return [] }
            let end = 4 + (Int(data[4]) << 8 | Int(data[5]))
            guard data.count >= end else { return [] }
            sent = end
            last = Date()
            return data[..<end]
        }
        guard Date().timeIntervalSince(last) >= Self.keepAlive else { return [] }
        last = Date()
        return [0xFF, 0xFE, 0, 2]
    }

    mutating func finish() -> ArraySlice<UInt8> {
        let n = data.count
        if n > 8, data[n - 8] == 0xFF, data[n - 7] == 0xDC, data[n - 6] == 0, data[n - 5] == 4 {
            var i = 2
            while i + 9 <= n, data[i] == 0xFF {
                if (0xC0...0xC2).contains(data[i + 1]) {
                    data[i + 5] = data[n - 4]
                    data[i + 6] = data[n - 3]
                    data.removeSubrange((n - 8)..<(n - 2))
                    break
                }
                i += 2 + (Int(data[i + 2]) << 8 | Int(data[i + 3]))
            }
        }
        return data[sent...]
    }
}

// MARK: - Socket helpers

func setTimeout(_ fd: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

func sendAll(_ fd: Int32, _ data: ArraySlice<UInt8>) -> Bool {
    data.withUnsafeBytes { p in
        var sent = 0
        while sent < p.count {
            let n = Darwin.send(fd, p.baseAddress! + sent, p.count - sent, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            sent += n
        }
        return true
    }
}

private func connectTCP(_ address: ScannerAddress) throws -> Int32 {
    var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    let rc = getaddrinfo(address.host, String(address.port), &hints, &list)
    guard rc == 0, let info = list else { throw ScanError.unreachable(String(cString: gai_strerror(rc))) }
    defer { freeaddrinfo(list) }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw ScanError.unreachable(String(cString: strerror(errno))) }
    var seconds: Int32 = 5, on: Int32 = 1
    setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &seconds, 4)
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
    guard connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 else {
        let why = String(cString: strerror(errno))
        Darwin.close(fd)
        throw ScanError.unreachable(why)
    }
    return fd
}

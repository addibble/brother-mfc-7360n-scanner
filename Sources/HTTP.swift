import Foundation

/// The small slice of HTTP/1.1 that eSCL needs: one request per connection.
struct HTTPRequest {
    var method = "", path = "", headers = [String: String](), body = Data()

    init?(fd: Int32) {
        var data = Data(), chunk = [UInt8](repeating: 0, count: 8192)
        func more() -> Bool {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n > 0 { data.append(contentsOf: chunk[0..<n]) }
            return n > 0
        }
        let separator = Data("\r\n\r\n".utf8)
        var end = data.range(of: separator)
        while end == nil {
            guard data.count < 65536, more() else { return nil }
            end = data.range(of: separator)
        }
        let lines = String(decoding: data[..<end!.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3 else { return nil }
        method = String(first[0])
        path = String(first[1].split(separator: "?").first ?? "/")
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["expect"]?.lowercased() == "100-continue" { _ = sendAll(fd, Array("HTTP/1.1 100 Continue\r\n\r\n".utf8)[...]) }
        data = Data(data[end!.upperBound...])
        if headers["transfer-encoding"]?.lowercased() == "chunked" {
            let crlf = Data("\r\n".utf8)
            while true {
                var eol = data.range(of: crlf)
                while eol == nil { guard data.count < 1 << 20, more() else { return nil }; eol = data.range(of: crlf) }
                let size = String(decoding: data[..<eol!.lowerBound], as: UTF8.self).split(separator: ";").first ?? ""
                guard let n = Int(size, radix: 16), n >= 0, n + body.count < 1 << 20 else { return nil }
                data = Data(data[eol!.upperBound...])
                while data.count < n + 2 { guard more() else { return nil } }
                body.append(data.prefix(n))
                data = Data(data.dropFirst(n + 2))
                if n == 0 { break }
            }
        } else {
            let length = Int(headers["content-length"] ?? "0") ?? -1
            guard (0..<(1 << 20)).contains(length) else { return nil }
            while data.count < length { guard more() else { return nil } }
            body = Data(data.prefix(length))
        }
    }
}

final class HTTPResponse {
    private let fd: Int32
    private(set) var started = false
    init(fd: Int32) { self.fd = fd }

    private static let reasons = [200: "OK", 201: "Created", 400: "Bad Request", 404: "Not Found", 409: "Conflict", 503: "Service Unavailable"]

    private func head(_ status: Int, _ headers: [String: String]) {
        started = true
        var text = "HTTP/1.1 \(status) \(Self.reasons[status] ?? "Status")\r\nConnection: close\r\nCache-Control: no-store\r\n"
        for (k, v) in headers { text += "\(k): \(v)\r\n" }
        _ = sendAll(fd, Array((text + "\r\n").utf8)[...])
    }

    func send(_ status: Int, headers: [String: String] = [:], xml: String = "") {
        var h = headers
        let body = Array(xml.utf8)
        h["Content-Length"] = String(body.count)
        if !body.isEmpty { h["Content-Type"] = "text/xml; charset=utf-8" }
        head(status, h)
        _ = sendAll(fd, body[...])
    }

    func beginChunked(contentType: String) { head(200, ["Content-Type": contentType, "Transfer-Encoding": "chunked"]) }

    func chunk(_ data: ArraySlice<UInt8>) -> Bool {
        guard !data.isEmpty else { return true }
        return sendAll(fd, Array("\(String(data.count, radix: 16))\r\n".utf8)[...]) && sendAll(fd, data) && sendAll(fd, [13, 10])
    }

    func endChunked() { _ = sendAll(fd, Array("0\r\n\r\n".utf8)[...]) }
}

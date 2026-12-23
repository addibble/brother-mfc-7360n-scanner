import Foundation
import dnssd
import os

private let logger = Logger(subsystem: "local.brother-scanner", category: "driver")
private let verbose = isatty(STDERR_FILENO) == 1 || CommandLine.arguments.contains("--verbose")
func log(_ message: String) {
    logger.notice("\(message, privacy: .public)")
    if verbose { FileHandle.standardError.write(Data((message + "\n").utf8)) }
}

func option(_ name: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}

/// Advertises the eSCL service to this Mac only.
func advertise(port: UInt16, name: String, uuid: String) -> DNSServiceRef? {
    var txt = Data()
    for entry in ["txtvers=1", "vers=2.6", "rs=eSCL", "ty=\(ESCLServer.modelName)", "note=", "pdl=image/jpeg",
                  "cs=color,grayscale", "is=platen,adf", "duplex=F", "UUID=\(uuid)"] {
        txt.append(UInt8(entry.utf8.count)); txt.append(contentsOf: entry.utf8)
    }
    var ref: DNSServiceRef?
    let error = txt.withUnsafeBytes {
        DNSServiceRegister(&ref, 0, kDNSServiceInterfaceIndexLocalOnly, name, "_uscan._tcp", "local.", "localhost.",
                           port.bigEndian, UInt16($0.count), $0.baseAddress, { _, _, error, name, _, _, _ in
            log(error == 0 ? "advertising \"\(name.map { String(cString: $0) } ?? "")\"" : "Bonjour registration failed (\(error))")
        }, nil)
    }
    guard error == 0 else { log("Bonjour registration failed (\(error))"); return nil }
    DNSServiceSetDispatchQueue(ref, .main)
    return ref
}

signal(SIGPIPE, SIG_IGN)
let uuid = option("--uuid") ?? "7360a11e-5ca9-4e0f-9d3c-b207360a0001"
let server: ESCLServer
do { server = try ESCLServer(port: option("--listen").flatMap(UInt16.init) ?? 0, uuid: uuid) } catch { log("\(error)"); exit(1) }
server.run()
log("listening on 127.0.0.1:\(server.port)")

var registration: DNSServiceRef?
func ready(_ host: String) {
    server.setAddress(ScannerAddress(host: host, port: option("--port").flatMap(UInt16.init) ?? 54921))
    log("scanner at \(host)")
    if registration == nil && !CommandLine.arguments.contains("--no-advertise") {
        registration = advertise(port: server.port, name: option("--name") ?? ESCLServer.modelName, uuid: uuid)
    }
}
let discovery = Discovery(model: option("--model") ?? "MFC-7360N", found: ready)
if let host = option("--host") { ready(host) } else { discovery.start() }
dispatchMain()

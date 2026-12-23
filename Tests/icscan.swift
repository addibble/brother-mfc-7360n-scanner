// Scans through ImageCaptureCore, the framework behind Image Capture and Preview.
// UNIT=feeder scans from the document feeder; LIMIT=seconds sets the timeout.
// usage: icscan [name] [dpi] [color|gray] [outdir] [x y w h, inches]     (no arguments: list scanners)
import Foundation
import ImageCaptureCore

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
let feeder = ProcessInfo.processInfo.environment["UNIT"] == "feeder"
let began = Date()
func say(_ s: String) { print(String(format: "%5.1fs  ", Date().timeIntervalSince(began)) + s) }

final class Client: NSObject, ICDeviceBrowserDelegate, ICScannerDeviceDelegate {
    let browser = ICDeviceBrowser()
    var device: ICScannerDevice?
    func start() {
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.scanner.rawValue | ICDeviceLocationTypeMask.local.rawValue
            | ICDeviceLocationTypeMask.bonjour.rawValue | ICDeviceLocationTypeMask.shared.rawValue)!
        browser.start()
    }
    func deviceBrowser(_ b: ICDeviceBrowser, didAdd d: ICDevice, moreComing: Bool) {
        say("found \(d.name ?? "?")  transport=\(d.transportType ?? "?")")
        guard let want = args.first, d.name?.contains(want) == true, device == nil, let s = d as? ICScannerDevice else { return }
        device = s; s.delegate = self; s.requestOpenSession()
    }
    func deviceBrowser(_ b: ICDeviceBrowser, didRemove d: ICDevice, moreGoing: Bool) { say("removed \(d.name ?? "?")") }
    func didRemove(_ d: ICDevice) { say("device removed"); exit(1) }
    func device(_ d: ICDevice, didOpenSessionWithError e: Error?) { say("session open, error=\(String(describing: e))"); if e != nil { exit(1) } }
    func device(_ d: ICDevice, didCloseSessionWithError e: Error?) {}
    func deviceDidBecomeReady(_ d: ICDevice) {
        let s = d as! ICScannerDevice
        say("ready, units=\(s.availableFunctionalUnitTypes) selected=\(s.selectedFunctionalUnit.type.rawValue)")
        s.requestSelect(feeder ? .documentFeeder : .flatbed)
    }
    var configured = false
    func scannerDevice(_ s: ICScannerDevice, didSelect unit: ICScannerFunctionalUnit, error: Error?) {
        say("selected unit \(unit.type.rawValue), error=\(String(describing: error))")
        guard s.hasOpenSession, !configured, (unit.type == .documentFeeder) == feeder, unit.supportedResolutions.count > 0 else { return }
        configured = true
        configure(s)
    }
    func configure(_ s: ICScannerDevice) {
        let u = s.selectedFunctionalUnit
        say("resolutions=\(u.supportedResolutions.map { $0 }) physical=\(u.physicalSize) unit=\(u.measurementUnit.rawValue)")
        u.measurementUnit = .inches
        u.resolution = args.count > 1 ? Int(args[1])! : 100
        let gray = args.count > 2 && args[2] == "gray"
        u.pixelDataType = gray ? .gray : .RGB
        u.bitDepth = .depth8Bits
        if args.count > 7 { u.scanArea = NSRect(x: Double(args[4])!, y: Double(args[5])!, width: Double(args[6])!, height: Double(args[7])!) }
        else { u.scanArea = NSRect(origin: .zero, size: u.physicalSize) }
        s.transferMode = .fileBased
        s.downloadsDirectory = URL(fileURLWithPath: args.count > 3 ? args[3] : NSTemporaryDirectory())
        s.documentName = "icscan-\(u.resolution)-\(gray ? "gray" : "color")"
        s.documentUTI = "public.jpeg"
        say("scanning \(u.scanArea) at \(u.resolution)")
        s.requestScan()
    }
    func scannerDevice(_ s: ICScannerDevice, didScanTo url: URL) { say("file \(url.path)") }
    func scannerDevice(_ s: ICScannerDevice, didCompleteScanWithError e: Error?) {
        say("complete, error=\(String(describing: e))"); s.requestCloseSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(e == nil ? 0 : 1) }
    }
    func device(_ d: ICDevice, didEncounterError e: Error?) { say("device error \(String(describing: e))"); exit(1) }
}
let client = Client(); client.start()
DispatchQueue.main.asyncAfter(deadline: .now() + (args.isEmpty ? 3 : Double(ProcessInfo.processInfo.environment["LIMIT"] ?? "300")!)) { say("done waiting"); exit(args.isEmpty ? 0 : 2) }
RunLoop.main.run()

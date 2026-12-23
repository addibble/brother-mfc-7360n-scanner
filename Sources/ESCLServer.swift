import Foundation

/// Presents the Brother scanner as an eSCL (AirScan) device on loopback, which is
/// what macOS's built-in AirScanScanner driver talks to.
final class ESCLServer {
    static let modelName = "Brother MFC-7360N"

    let port: UInt16
    private let uuid: String
    private let listener: Int32
    private let lock = NSLock()
    private var address: ScannerAddress?
    private var jobs = [Job]()
    private var feeder = (state: "ScannerAdfEmpty", checked: Date.distantPast, answered: Date.distantPast)
    /// The scanner takes one connection at a time. Held while probing or connecting; an
    /// active job keeps probes away for the rest of the scan.
    private let device = DispatchSemaphore(value: 1)

    final class Job {
        enum State: String { case pending = "Pending", processing = "Processing", completed = "Completed", canceled = "Canceled", aborted = "Aborted" }
        let id = UUID().uuidString.lowercased()
        let request: ScanRequest
        let created = Date()
        var state = State.pending
        var pages = 0
        var session: BrotherSession?
        let fetching = NSLock()          // one NextDocument at a time
        var active: Bool { state == .pending || state == .processing }
        init(_ request: ScanRequest) { self.request = request }
    }

    init(port: UInt16, uuid: String) throws {
        self.uuid = uuid
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        listener = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, 16) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw ScanError.unreachable("cannot listen on port \(port): \(String(cString: strerror(errno)))") }
        self.port = UInt16(bigEndian: a.sin_port)
    }

    func setAddress(_ a: ScannerAddress) { lock.withLock { address = a } }

    func run() {
        Thread.detachNewThread { [self] in
            while true {
                let fd = accept(listener, nil, nil)
                guard fd >= 0 else { Thread.sleep(forTimeInterval: 0.1); continue }
                var on: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
                setTimeout(fd, seconds: 60)
                Thread.detachNewThread { [self] in
                    if let request = HTTPRequest(fd: fd) { handle(request, HTTPResponse(fd: fd)) }
                    Darwin.close(fd)
                }
            }
        }
    }

    // MARK: Routing

    private func handle(_ request: HTTPRequest, _ response: HTTPResponse) {
        let parts = request.path.split(separator: "/").map(String.init)
        guard parts.first == "eSCL" else { return response.send(404) }
        log("\(request.method) \(request.path)")
        switch (request.method, parts.count, parts.dropFirst().first) {
        case ("GET", 2, "ScannerCapabilities"): response.send(200, xml: capabilities())
        case ("GET", 2, "ScannerStatus"): response.send(200, xml: status())
        case ("POST", 2, "ScanJobs"): createJob(request, response)
        case ("GET", 4, "ScanJobs") where parts[3] == "NextDocument":
            guard let job = find(parts[2]) else { return response.send(404) }
            nextDocument(job, response)
        case ("DELETE", 3, "ScanJobs"):
            guard let job = find(parts[2]) else { return response.send(404) }
            cancel(job)
            response.send(200)
        default: response.send(404)
        }
    }

    private func find(_ id: String) -> Job? { lock.withLock { jobs.first { $0.id == id } } }

    private func cancel(_ job: Job) {
        let session: BrotherSession? = lock.withLock {
            if job.active { job.state = .canceled }
            defer { job.session = nil }
            return job.session
        }
        session?.cancel()
    }

    private func createJob(_ request: HTTPRequest, _ response: HTTPResponse) {
        guard let scan = Self.parse(request.body) else { return response.send(400) }
        guard let address = lock.withLock({ self.address }) else { return response.send(503) }
        // Refuse up front what cannot work. (macOS still shows a refusal as an empty success.)
        if scan.source == .feeder || lock.withLock({ feeder.state == "ScannerAdfLoaded" }) {
            device.wait(); defer { device.signal() }
            do { try BrotherSession(address).prepare(scan) } catch {
                log("refused: \(error)")
                switch error {
                case ScanError.feederEmpty, ScanError.feederLoaded: return response.send(409)
                default: return response.send(503)
                }
            }
        }
        let job = Job(scan)
        let accepted: Bool = lock.withLock {
            // A job nobody has started collecting must not block the scanner forever.
            for j in jobs where j.state == .pending && Date().timeIntervalSince(j.created) > 30 { j.state = .aborted }
            guard !jobs.contains(where: \.active) else { return false }
            jobs = jobs.suffix(9) + [job]
            return true
        }
        guard accepted else { return response.send(503, headers: ["Retry-After": "5"]) }
        log("job \(job.id): \(scan)")
        let host = request.headers["host"] ?? "localhost:\(port)"
        response.send(201, headers: ["Location": "http://\(host)/eSCL/ScanJobs/\(job.id)"])
    }

    private func nextDocument(_ job: Job, _ response: HTTPResponse) {
        job.fetching.lock(); defer { job.fetching.unlock() }
        do {
            guard let address = lock.withLock({ job.active ? self.address : nil }) else { return response.send(404) }
            let session: BrotherSession
            if let existing = lock.withLock({ job.session }) {
                session = existing
            } else {
                device.wait()
                do { defer { device.signal() }; session = try BrotherSession(address) }
                let proceed: Bool = lock.withLock {
                    guard job.active else { return false }
                    job.session = session
                    job.state = .processing
                    return true
                }
                guard proceed else { return response.send(404) }
                try session.start(job.request)
            }
            guard try session.nextPage() else {
                finish(job, .completed)
                return response.send(404)      // eSCL's "no more pages"
            }
            response.beginChunked(contentType: "image/jpeg")
            try session.readPage { guard response.chunk($0) else { throw ScanError.cancelled } }
            response.endChunked()
            lock.withLock { job.pages += 1 }
            log("job \(job.id): page \(job.pages) done, \(session.pageWidth)x\(session.pageHeight)")
            if job.request.source == .flatbed {
                _ = try? session.nextPage()        // read the final status before hanging up
                finish(job, .completed)
            }
        } catch {
            log("job \(job.id): \(error)")
            let session = lock.withLock { job.session }
            session?.cancel()
            finish(job, .aborted)
            if !response.started { response.send(503) }
            // Otherwise the missing final chunk tells the client the page is incomplete.
        }
    }

    private func finish(_ job: Job, _ state: Job.State) {
        lock.withLock {
            if job.active { job.state = state }
            job.session = nil
            feeder.checked = Date()              // let the carriage return before probing
        }
    }

    // MARK: Documents

    static func parse(_ body: Data) -> ScanRequest? {
        guard let document = try? XMLDocument(data: body), let root = document.rootElement(), root.localName == "ScanSettings" else { return nil }
        func text(_ name: String) -> String? {
            (try? root.nodes(forXPath: ".//*[local-name()='\(name)']"))?.first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func number(_ name: String) -> Int? { text(name).flatMap(Double.init).flatMap { $0.isFinite && abs($0) < 1e6 ? Int($0) : nil } }
        var r = ScanRequest()
        if text("InputSource") == "Feeder" { r.source = .feeder; r.height = ScannerLimits.feederHeight }
        if let m = text("ColorMode") { r.color = m.hasPrefix("RGB") }
        if let d = number("XResolution") {
            r.dpi = ScannerLimits.resolutions.min { abs($0 - d) < abs($1 - d) }!
        }
        r.x = number("XOffset") ?? 0
        r.y = number("YOffset") ?? 0
        r.width = number("Width") ?? r.width
        r.height = number("Height") ?? r.height
        return r
    }

    private static let namespaces = "xmlns:scan=\"http://schemas.hp.com/imaging/escl/2011/05/03\" xmlns:pwg=\"http://www.pwg.org/schemas/2010/12/sm\""

    private func capabilities() -> String {
        let resolutions = ScannerLimits.resolutions.map {
            "<scan:DiscreteResolution><scan:XResolution>\($0)</scan:XResolution><scan:YResolution>\($0)</scan:YResolution></scan:DiscreteResolution>"
        }.joined()
        func input(_ height: Int) -> String { """
        <scan:MinWidth>\(ScannerLimits.minimum)</scan:MinWidth><scan:MaxWidth>\(ScannerLimits.width)</scan:MaxWidth>
        <scan:MinHeight>\(ScannerLimits.minimum)</scan:MinHeight><scan:MaxHeight>\(height)</scan:MaxHeight>
        <scan:MaxScanRegions>1</scan:MaxScanRegions>
        <scan:SettingProfiles><scan:SettingProfile>
        <scan:ColorModes><scan:ColorMode>Grayscale8</scan:ColorMode><scan:ColorMode>RGB24</scan:ColorMode></scan:ColorModes>
        <scan:ContentTypes><pwg:ContentType>Photo</pwg:ContentType><pwg:ContentType>Text</pwg:ContentType><pwg:ContentType>TextAndPhoto</pwg:ContentType></scan:ContentTypes>
        <scan:DocumentFormats><pwg:DocumentFormat>image/jpeg</pwg:DocumentFormat><scan:DocumentFormatExt>image/jpeg</scan:DocumentFormatExt></scan:DocumentFormats>
        <scan:SupportedResolutions><scan:DiscreteResolutions>\(resolutions)</scan:DiscreteResolutions></scan:SupportedResolutions>
        <scan:ColorSpaces><scan:ColorSpace>sRGB</scan:ColorSpace></scan:ColorSpaces>
        </scan:SettingProfile></scan:SettingProfiles>
        <scan:SupportedIntents><scan:Intent>Document</scan:Intent><scan:Intent>Photo</scan:Intent><scan:Intent>Preview</scan:Intent><scan:Intent>TextAndGraphic</scan:Intent></scan:SupportedIntents>
        <scan:MaxOpticalXResolution>600</scan:MaxOpticalXResolution><scan:MaxOpticalYResolution>600</scan:MaxOpticalYResolution>
        """ }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <scan:ScannerCapabilities \(Self.namespaces)>
        <pwg:Version>2.6</pwg:Version><pwg:MakeAndModel>\(Self.modelName)</pwg:MakeAndModel>
        <scan:UUID>\(uuid)</scan:UUID>
        <scan:Platen><scan:PlatenInputCaps>\(input(ScannerLimits.height))</scan:PlatenInputCaps></scan:Platen>
        <scan:Adf><scan:AdfSimplexInputCaps>\(input(ScannerLimits.feederHeight))</scan:AdfSimplexInputCaps><scan:FeederCapacity>35</scan:FeederCapacity>
        <scan:AdfOptions><scan:AdfOption>DetectPaperLoaded</scan:AdfOption></scan:AdfOptions></scan:Adf>
        </scan:ScannerCapabilities>
        """
    }

    /// Asks whether paper is loaded. macOS silently drops a feeder scan if told "empty", so an
    /// old answer is worth a short wait. No more than that, since the scanner can take many
    /// seconds to reply and macOS stalls the whole scan while it waits for us.
    private func refreshFeeder() {
        let (due, old) = lock.withLock { () -> (ScannerAddress?, Bool) in
            guard !jobs.contains(where: \.active), Date().timeIntervalSince(feeder.checked) > 3 else { return (nil, false) }
            feeder.checked = Date()
            return (address, Date().timeIntervalSince(feeder.answered) > 10)
        }
        guard let due, device.wait(timeout: .now()) == .success else { return }
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [self] in
            defer { device.signal(); done.signal() }
            guard lock.withLock({ !jobs.contains(where: \.active) }) else { return }
            let state: String
            do {
                try BrotherSession(due, busyRetry: 0).selectFeeder()
                state = "ScannerAdfLoaded"
            } catch ScanError.feederEmpty { state = "ScannerAdfEmpty"
            } catch ScanError.jam { state = "ScannerAdfJam"
            } catch { return log("feeder check: \(error)") }     // no answer is not "empty"
            lock.withLock { feeder = (state, Date(), Date()) }
        }
        if old { _ = done.wait(timeout: .now() + 3) }
    }

    private func status() -> String {
        refreshFeeder()
        return lock.withLock {
            let list = jobs.reversed().map { j in
                """
                <scan:JobInfo><pwg:JobUri>/eSCL/ScanJobs/\(j.id)</pwg:JobUri><pwg:JobUuid>\(j.id)</pwg:JobUuid>
                <scan:Age>\(Int(Date().timeIntervalSince(j.created)))</scan:Age><pwg:ImagesCompleted>\(j.pages)</pwg:ImagesCompleted>
                <pwg:ImagesToTransfer>\(j.active ? 1 : 0)</pwg:ImagesToTransfer><pwg:JobState>\(j.state.rawValue)</pwg:JobState></scan:JobInfo>
                """
            }.joined()
            return """
            <?xml version="1.0" encoding="UTF-8"?>
            <scan:ScannerStatus \(Self.namespaces)>
            <pwg:Version>2.6</pwg:Version><pwg:State>\(jobs.contains(where: \.active) ? "Processing" : "Idle")</pwg:State>
            <scan:AdfState>\(feeder.state)</scan:AdfState><scan:Jobs>\(list)</scan:Jobs>
            </scan:ScannerStatus>
            """
        }
    }
}

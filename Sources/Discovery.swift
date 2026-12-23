import Foundation
import dnssd

/// Finds the printer's Bonjour record, which gives us its stable .local host name.
final class Discovery {
    private var browser: DNSServiceRef?, resolver: DNSServiceRef?
    private let model: String, found: (String) -> Void
    init(model: String, found: @escaping (String) -> Void) { self.model = model; self.found = found }

    func start() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let error = DNSServiceBrowse(&browser, 0, 0, "_pdl-datastream._tcp", "local.", { _, flags, interface, error, name, type, domain, context in
            guard error == 0, flags & kDNSServiceFlagsAdd != 0, let name, let type, let domain, let context else { return }
            let me = Unmanaged<Discovery>.fromOpaque(context).takeUnretainedValue()
            if String(cString: name).contains(me.model) { me.resolve(interface, name, type, domain) }
        }, context)
        guard error == 0 else { log("Bonjour browse failed (\(error)); retrying"); return retry() }
        DNSServiceSetDispatchQueue(browser, .main)
    }

    private func retry() { DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self.start() } }

    private func resolve(_ interface: UInt32, _ name: UnsafePointer<CChar>, _ type: UnsafePointer<CChar>, _ domain: UnsafePointer<CChar>) {
        if let resolver { DNSServiceRefDeallocate(resolver) }
        resolver = nil
        let error = DNSServiceResolve(&resolver, 0, interface, name, type, domain, { _, _, _, error, _, host, _, _, _, context in
            guard error == 0, let host, let context else { return }
            Unmanaged<Discovery>.fromOpaque(context).takeUnretainedValue().found(String(cString: host))
        }, Unmanaged.passUnretained(self).toOpaque())
        if error == 0 { DNSServiceSetDispatchQueue(resolver, .main) }
    }
}

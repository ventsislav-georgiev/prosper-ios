import Foundation
import Network
@testable import Prosper

/// #661: a started listener on 127.0.0.1 that hands each accepted connection, started
/// on main, to `accept`. The listener holds every connection until it is cancelled and then
/// cancels them with it: a started NWConnection that nothing holds is not closed, it stays
/// open for the life of the test process, so each fake used to leak its server sockets.
/// #1017: bound to 127.0.0.1, not the wildcard: a wildcard listener can be given a port another
/// process holds on 127.0.0.1, and the kernel then hands it our connections, which hang unanswered.
/// #2945: with `tls`, the same inside TLS.
func loopbackServer(tls: NWProtocolTLS.Options? = nil, _ accept: @escaping (NWConnection) -> Void) throws -> NWListener {
    let p = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    p.requiredInterfaceType = .loopback
    p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: p)
    let conns = Box<[NWConnection]>([])
    listener.newConnectionHandler = { c in
        conns.v.append(c)
        c.start(queue: .main)
        accept(c)
    }
    listener.stateUpdateHandler = { state in
        guard case .cancelled = state else { return }
        conns.v.forEach { $0.cancel() }
        conns.v = []
    }
    listener.start(queue: .main)
    return listener
}

/// #2945: no saved Mac behind it, so port 8771 and no key. The app has no such short form.
extension ProsperTransport {
    convenience init(host: String, port: UInt16 = 8771) { self.init(host: host, port: port, mac: .unsaved) }
}

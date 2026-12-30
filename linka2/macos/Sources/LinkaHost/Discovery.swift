import Foundation
import LinkaProtocol
import Network

/// Finds Android clients advertising `_linka._tcp` (the client listens, the host connects).
public final class Discovery {
    public init() {}
    private var browser: NWBrowser?
    public var onEndpoint: ((NWEndpoint) -> Void)?

    public func browse() {
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Proto.serviceType, domain: nil), using: parameters)
        browser.stateUpdateHandler = { state in
            if case .failed(let error) = state { Log.error("browser failed: \(error)") }
            if case .waiting(let error) = state { Log.error("browser waiting: \(error)") }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let first = results.first else { return }
            Log.info("found device at \(first.endpoint)")
            self?.onEndpoint?(first.endpoint)
        }
        self.browser = browser
        browser.start(queue: DispatchQueue(label: "linka.discovery"))
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }

    private static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        tcp.enableKeepalive = true
        return NWParameters(tls: nil, tcp: tcp)
    }

    public static func connection(to endpoint: NWEndpoint) -> NWConnection {
        NWConnection(to: endpoint, using: tcpParameters())
    }

    public static func connection(toHost host: String, port: UInt16 = UInt16(Proto.port)) -> NWConnection {
        let nwPort = NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port(integerLiteral: 37920)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        return NWConnection(to: endpoint, using: tcpParameters())
    }
}

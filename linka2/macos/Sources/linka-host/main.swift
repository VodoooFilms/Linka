import Foundation
import LinkaHost
import LinkaProtocol
import Network

// linka-host — Linka 2 Mac daemon (CLI dev entry; menu-bar app comes later).
// Usage:
//   linka-host                       discover Android devices and connect
//   linka-host --connect 192.168.1.5 connect to a device by IP (port 37920)
//   linka-host --name "Mi Mac"       host name shown on the phone

let args = CommandLine.arguments
func argValue(_ flag: String) -> String? {
    if let i = args.firstIndex(of: flag), i + 1 < args.count { return args[i + 1] }
    return nil
}
if args.contains("--help") || args.contains("-h") {
    print("""
    linka-host [-h] [--connect <ip>[:port]] [--name <nombre>]

    Busca dispositivos Linka en la red local (o se conecta por IP),
    confirma el código SAS en esta terminal y atiende la sesión.
    """)
    exit(0)
}

let store = ProfileStore()
let hostName = argValue("--name") ?? ProcessInfo.processInfo.hostName
var sessions: [HostSession] = []

func confirmSas(_ code: String, completion: @escaping (Bool) -> Void) {
    DispatchQueue.global().async {
        print("\n  Código en el teléfono:  \(code)")
        print("  ¿Coinciden? [s/N] ", terminator: "")
        fflush(stdout)
        let answer = readLine() ?? ""
        completion(answer.lowercased().hasPrefix("s") || answer.lowercased().hasPrefix("y"))
    }
}

func makeSession(_ connection: NWConnection) {
    let session = HostSession(connection: connection, store: store,
                              hostName: hostName, confirmSas: confirmSas)
    sessions.append(session)
    session.onClose = {
        print("[linka] sesión cerrada. Esperando otro dispositivo…")
    }
    session.start()
}

let discovery = Discovery()
var seenEndpoints = Set<String>()
discovery.onEndpoint = { endpoint in
    let key = "\(endpoint)"
    guard seenEndpoints.insert(key).inserted else { return }
    print("[linka] conectando con \(endpoint)…")
    makeSession(Discovery.connection(to: endpoint))
}

if let target = argValue("--connect") {
    let parts = target.split(separator: ":")
    let host = String(parts[0])
    let port = parts.count > 1 ? UInt16(parts[1]) : UInt16(Proto.port)
    let connection = Discovery.connection(toHost: host, port: port ?? UInt16(Proto.port))
    print("[linka] conectando con \(target)…")
    makeSession(connection)
} else {
    print("[linka] Linka host (\(hostName)) — buscando dispositivos…")
    discovery.browse()
}

RunLoop.main.run()

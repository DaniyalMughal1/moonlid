// moonlid-relay [--host 127.0.0.1] [--port 8787] [--revocations FILE] [--quiet]
//               [--apns-key FILE.p8 --apns-key-id ID --apns-team-id ID --apns-topic BUNDLE_ID]
//
// Also reads MOONLID_RELAY_HOST, MOONLID_RELAY_PORT, MOONLID_RELAY_REVOCATIONS,
// and for the optional agent alert push MOONLID_RELAY_APNS_KEY,
// MOONLID_RELAY_APNS_KEY_ID, MOONLID_RELAY_APNS_TEAM_ID, MOONLID_RELAY_APNS_TOPIC
// (all four, or none). Serves plain WebSockets: put TLS (wss on 443) in front
// with a reverse proxy.
import Foundation
import MoonlidRelayServer
#if canImport(Glibc)
import Glibc
#endif

let usage = """
usage: moonlid-relay [--host 127.0.0.1] [--port 8787] [--revocations FILE] [--quiet]
                     [--apns-key FILE.p8 --apns-key-id ID --apns-team-id ID --apns-topic BUNDLE_ID]
"""

var configuration = RelayServerConfiguration()
let environment = ProcessInfo.processInfo.environment
if let host = environment["MOONLID_RELAY_HOST"] { configuration.host = host }
if let port = environment["MOONLID_RELAY_PORT"].flatMap(Int.init) { configuration.port = port }
if let file = environment["MOONLID_RELAY_REVOCATIONS"] { configuration.revocationFile = URL(fileURLWithPath: file) }

// Agent alert push (optional): the APNs key's .p8 file, its key ID, the team
// ID and the iPhone app's bundle ID. Empty values count as unset.
var apnsKeyFile = environment["MOONLID_RELAY_APNS_KEY"]
var apnsKeyID = environment["MOONLID_RELAY_APNS_KEY_ID"]
var apnsTeamID = environment["MOONLID_RELAY_APNS_TEAM_ID"]
var apnsTopic = environment["MOONLID_RELAY_APNS_TOPIC"]

var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--host": configuration.host = arguments.next() ?? configuration.host
    case "--port": configuration.port = arguments.next().flatMap(Int.init) ?? configuration.port
    case "--revocations": configuration.revocationFile = arguments.next().map { URL(fileURLWithPath: $0) }
    case "--quiet": configuration.log = nil
    case "--apns-key": apnsKeyFile = arguments.next()
    case "--apns-key-id": apnsKeyID = arguments.next()
    case "--apns-team-id": apnsTeamID = arguments.next()
    case "--apns-topic": apnsTopic = arguments.next()
    case "--help", "-h":
        print(usage)
        exit(0)
    default:
        FileHandle.standardError.write(Data("unknown argument \(argument)\n".utf8))
        exit(64)
    }
}

func present(_ value: String?) -> String? {
    guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
    return value
}

let apnsSettings: [(name: String, value: String?)] = [
    ("--apns-key", present(apnsKeyFile)), ("--apns-key-id", present(apnsKeyID)),
    ("--apns-team-id", present(apnsTeamID)), ("--apns-topic", present(apnsTopic)),
]
let missingAPNs = apnsSettings.filter { $0.value == nil }.map(\.name)
if missingAPNs.count < apnsSettings.count {
    // Some are set, so all four must be. The messages never include the key.
    do {
        guard missingAPNs.isEmpty, let file = apnsSettings[0].value, let keyID = apnsSettings[1].value,
              let teamID = apnsSettings[2].value, let topic = apnsSettings[3].value else {
            throw RelayAPNsError.incomplete(missing: missingAPNs)
        }
        configuration.apns = try RelayAPNsConfiguration(keyFile: URL(fileURLWithPath: file),
                                                        keyID: keyID, teamID: teamID, topic: topic)
    } catch {
        FileHandle.standardError.write(Data("moonlid-relay: \(error)\n".utf8))
        exit(64)
    }
}

let server = RelayServer(configuration: configuration)
do {
    try server.start()
} catch {
    FileHandle.standardError.write(Data("moonlid-relay: \(error)\n".utf8))
    exit(1)
}

// Stop cleanly on SIGINT/SIGTERM (systemd, docker stop, Ctrl-C).
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let signals = [SIGINT, SIGTERM].map { signo -> DispatchSourceSignal in
    let source = DispatchSource.makeSignalSource(signal: signo, queue: .main)
    source.setEventHandler {
        server.shutdown()
        exit(0)
    }
    source.resume()
    return source
}
withExtendedLifetime(signals) { dispatchMain() }

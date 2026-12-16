// A local MCP test server for the adapter system: job tools that only count,
// never touching the Mac. Usage: skydive-fixture-agent [--variant normal|missing-cancel|changed-schema|unresponsive|ignores-cancel|long-jobs]
import Foundation
import SkydiveAgentFixture

var variant = FixtureAgentServer.Variant.normal
let args = CommandLine.arguments.dropFirst()
if let i = args.firstIndex(of: "--variant"), args.index(after: i) < args.endIndex {
    guard let v = FixtureAgentServer.Variant(rawValue: args[args.index(after: i)]) else {
        FileHandle.standardError.write(Data("unknown variant\n".utf8))
        exit(64)
    }
    variant = v
}
FixtureAgentServer(variant: variant).serveStdio()

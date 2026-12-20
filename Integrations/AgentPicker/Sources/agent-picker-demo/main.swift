// Moonlid · Agent picker demo (GPL-3.0, see LICENSE at the repository root).
//
//   agent-picker-demo                 headless walkthrough with checks (exit 1 on any failure)
//   agent-picker-demo --window        the picker beside a simulated phone
//   agent-picker-demo --render DIR    every preview scenario as PNG, drawn offscreen
//
// Offline and fake throughout: no key, permission, microphone, screen capture
// or network, and no real app is launched.

import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())

if arguments.contains("--window") {
    DemoWindow.run()
} else if let index = arguments.firstIndex(of: "--render") {
    guard arguments.indices.contains(index + 1) else {
        FileHandle.standardError.write(Data("usage: agent-picker-demo --render <folder>\n".utf8))
        exit(2)
    }
    let folder = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    do {
        let files = try Renderer.render(to: folder)
        print("Rendered \(files.count) images into \(folder.path)")
    } catch {
        FileHandle.standardError.write(Data("render failed: \(error)\n".utf8))
        exit(1)
    }
} else {
    let passed = await DemoScript().run()
    exit(passed ? 0 : 1)
}

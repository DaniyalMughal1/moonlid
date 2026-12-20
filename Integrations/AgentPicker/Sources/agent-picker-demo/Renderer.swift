// Moonlid · Agent picker demo (GPL-3.0, see LICENSE at the repository root).
//
// `agent-picker-demo --render <folder>`: draws every preview scenario into
// PNG files, offscreen (an NSHostingView in a window that is never shown).
// Nothing is captured from a display.

import AgentPickerCore
import AgentPickerDemoKit
import AgentPickerUI
import AppKit
import SkydiveCore
import SwiftUI

enum Renderer {
    struct Size {
        let name: String
        let width: CGFloat
        let height: CGFloat
    }

    static let sizes = [Size(name: "small", width: 300, height: 640), Size(name: "regular", width: 560, height: 900)]

    @MainActor
    static func render(to folder: URL) throws -> [URL] {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var written: [URL] = []
        for scenario in PickerScenario.allCases {
            for size in sizes {
                for dark in [false, true] {
                    let name = "\(scenario.rawValue)-\(size.name)-\(dark ? "dark" : "light").png"
                    written.append(try draw(PickerScenarioGallery(scenario), size: size, dark: dark, to: folder.appendingPathComponent(name)))
                }
            }
            let phone = "phone-\(scenario.rawValue).png"
            written.append(try draw(PhonePickerPreview(scenario), size: Size(name: "phone", width: 375, height: 360), dark: false,
                                    to: folder.appendingPathComponent(phone)))
        }
        let setups: [(PickerScenario, AgentID)] = [(.newInstall, .openDive), (.newInstall, .skydive), (.missingModelAndKey, .freefall),
                                                   (.returningUser, .freefall), (.setupBlocked, .openDive)]
        for (scenario, agent) in setups {
            for dark in [false, true] {
                let name = "setup-\(agent.rawValue)-\(scenario.rawValue)-\(dark ? "dark" : "light").png"
                written.append(try draw(PickerScenarioGallery(scenario, screen: .setup(agent)), size: sizes[1], dark: dark,
                                        to: folder.appendingPathComponent(name)))
            }
        }
        return written
    }

    @MainActor
    private static func draw<V: View>(_ view: V, size: Size, dark: Bool, to url: URL) throws -> URL {
        let rect = NSRect(x: 0, y: 0, width: size.width, height: size.height)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.frame = rect
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw CocoaError(.fileWriteUnknown)
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: url)
        return url
    }
}

// Compiled into every app target. Moonlid's external project and support
// links, in one place so every About screen and update fallback agree.
// Moonlid is a personal fork: nothing here may lead to MeowDisplay's website,
// listings, support or donation pages.

import Foundation

enum ProjectLinks {
    /// The product tagline. Shown under About only, never on a home screen.
    static let tagline = String(localized: "A remote for the agent on your Mac.")

    /// Where Moonlid comes from, under About on every app. Historical credit
    /// only: neither project endorses or is affiliated with Moonlid.
    static let credit = String(localized: "Moonlid is an independent fork of MeowDisplay v2.2.0 and builds on OpenDisplay by Philip Poloczek. Free software under the GNU GPL v3, with no warranty.")

    /// The source repository and project page: how to get, update and
    /// report issues for every Moonlid app.
    static let gitHub = URL(string: "https://github.com/DaniyalMughal1/moonlid")!

    /// The privacy policy, linked from Settings > About (normal and Demo Mode
    /// share that page).
    static let privacyPolicy = URL(string: "https://github.com/DaniyalMughal1/moonlid/blob/main/PRIVACY.md")!

    /// The Ko-fi page (e.g. "https://ko-fi.com/<name>"), or nil while there
    /// is none. The one place to configure: set it once the page exists, and
    /// every "Support" action appears. Until then those actions
    /// are hidden — never a placeholder that leads nowhere.
    static let koFiPage: String? = nil

    /// The support link to show, or nil to show none.
    static var support: URL? { supportURL(from: koFiPage) }

    /// Only a real `https://ko-fi.com/<page>` link is ever offered — matched
    /// on the raw text, since newer Foundation percent-encodes what
    /// `URL(string:)` would otherwise reject.
    static func supportURL(from page: String?) -> URL? {
        guard let page,
              page.range(of: #"^https://(www\.)?ko-fi\.com/[A-Za-z0-9_-]+/?$"#,
                         options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return URL(string: page)
    }
}

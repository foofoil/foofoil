import Foundation

enum BackgroundShortcutAction: Codable, Equatable, Sendable {
    case overview
    case clipboard
    case incognitoClipboard
    case history(UUID)

    var url: URL {
        switch self {
        case .overview: URL(string: "foofoil://show-overview")!
        case .clipboard: URL(string: "foofoil://background-shortcut/clipboard")!
        case .incognitoClipboard: URL(string: "foofoil://background-shortcut/incognito-clipboard")!
        case .history(let id): URL(string: "foofoil://background-shortcut/history/\(id.uuidString)")!
        }
    }

    init?(url: URL) {
        guard url.scheme == "foofoil" else { return nil }
        if url == Self.overview.url {
            self = .overview
            return
        }
        guard url.host == "background-shortcut" else { return nil }
        switch url.path {
        case "/clipboard": self = .clipboard
        case "/incognito-clipboard": self = .incognitoClipboard
        default:
            let components = url.pathComponents
            guard components.count == 3, components[1] == "history",
                  let id = UUID(uuidString: components[2]) else { return nil }
            self = .history(id)
        }
    }
}

struct BackgroundShortcutBinding: Codable, Equatable, Sendable {
    let action: BackgroundShortcutAction
    let keyCode: UInt32
    let modifiers: UInt32
}

enum BackgroundShortcutLaunch {
    static let argument = "--background-shortcut"
    static let helperIdentifier = "com.markonce.foofoil.OverviewShortcutHelper"
    static let helperPath = "Contents/Helpers/FoofoilGlobalShortcutHelper.app"
    static let hotKeySignature: UInt32 = 0x464F_494C // 'FOIL'
}

import Carbon.HIToolbox

@MainActor
struct TerminalPasswordInputSource {
    enum Status: Equatable {
        case switched
        case nonEnglish
    }

    struct Source {
        let id: String
        let isASCIICapable: Bool
        let select: @MainActor () -> Bool
    }

    private let current: @MainActor () -> Source?
    private let preferred: @MainActor () -> Source?
    private var isActive = false
    private var hasFocusedPassword = false
    private var restore: (previous: Source, selectedID: String)?
    private(set) var status: Status?

    init(current: @escaping @MainActor () -> Source? = Self.currentSource,
         preferred: @escaping @MainActor () -> Source? = Self.preferredSource) {
        self.current = current
        self.preferred = preferred
    }

    mutating func begin() {
        guard !isActive else { return }
        isActive = true
        let shouldSwitch = !hasFocusedPassword
        hasFocusedPassword = true
        guard let original = current(), !original.isASCIICapable else { return }

        // 复用系统最近使用的 ASCII 键盘布局，保留用户的键位排列。
        status = .nonEnglish
        // 系统输入法菜单可能让窗口短暂失焦，回来时保留用户选择。
        guard shouldSwitch, let ascii = preferred(), ascii.isASCIICapable, ascii.select() else { return }
        restore = (original, ascii.id)
        status = .switched
    }

    mutating func selectionChanged() {
        guard isActive, let selected = current(), selected.id != restore?.selectedID else { return }
        // 输入中途手动切换后不再替用户选择，以免覆盖自己的选择。
        restore = nil
        status = selected.isASCIICapable ? nil : .nonEnglish
    }

    mutating func end() {
        guard isActive else { return }
        isActive = false
        if let restore, current()?.id == restore.selectedID {
            _ = restore.previous.select()
        }
        restore = nil
        status = nil
    }

    private static func currentSource() -> Source? {
        source(from: TISCopyCurrentKeyboardInputSource()?.takeRetainedValue())
    }

    private static func preferredSource() -> Source? {
        source(from: TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue())
    }

    private static func source(from reference: TISInputSource?) -> Source? {
        guard let reference,
              let id = TISGetInputSourceProperty(reference, kTISPropertyInputSourceID),
              let ascii = TISGetInputSourceProperty(reference, kTISPropertyInputSourceIsASCIICapable) else { return nil }
        return Source(id: Unmanaged<CFString>.fromOpaque(id).takeUnretainedValue() as String,
                      isASCIICapable: CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(ascii).takeUnretainedValue()),
                      select: { TISSelectInputSource(reference) == noErr })
    }
}

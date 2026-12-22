// caps.swift: Caps Lock left on by accident. «Привет» typed with it on comes out «пРИВЕТ»: the capital was asked for with
// Shift, so it came small, and the rest came large. It is the same slip as a wrong layout (the keyboard was not in the
// state the hands thought), it is seen in the same place (a word's end) and cured the same way: the word is typed again
// as the keys were meant, and the keyboard is put right, here by switching Caps Lock off.
//
// Only this one shape counts, and only when it gives a word: nobody types «пРИВЕТ» on purpose. A text all in capitals is
// left alone, that is what Caps Lock is for; so is a word of two letters («pH», «кВ»).
import IOKit
import IOKit.hidsystem

extension Detector {
    /// The keys as they were meant (Caps Lock off) when a word was typed with it on by accident; nil when it wasn't.
    /// `target`: the layout the word reads right in, when it was typed in the wrong one too («gHBDTN» → «Привет»).
    public func capsSlip(_ keys: [Key], typed t: Int, _ ctx: Context) -> (keys: [Key], target: Int)? {
        guard keys.count >= 3, keys.allSatisfy({ $0.caps }), keys[0].shift, layouts[t].lang != nil else { return nil }
        let meant = keys.map { Key($0.code, $0.shift) }
        // In the layout typed: a letter with Shift, then at least two without, nothing else but marks after them.
        func slip(_ i: Int) -> Bool {
            let letters = keys.indices.filter { k in layouts[i].read(meant[k]).contains(where: \.isLetter) }
            return letters.count >= 3 && letters[0] == 0 && letters.dropFirst().allSatisfy { !keys[$0].shift }
        }
        let typed = readings(meant, asTyped: t)[t]
        if slip(t), typed.isWord, typed.clean { return (meant, t) }
        var v = decide(meant, typed: t, ctx)
        if case .wrong = v {} else { v = decide(meant, typed: t, ctx, cyrillicPair: true) }
        if case let .wrong(target, _) = v, slip(target), readings(meant, asTyped: t)[target].isWord { return (meant, target) }
        return nil
    }
}

/// Switches Caps Lock off, its light too (IOKit, the way macOS's own Modifier Keys setting reaches it).
func capsLockOff() {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
    guard service != 0 else { return }
    defer { IOObjectRelease(service) }
    var connection: io_connect_t = 0
    guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connection) == KERN_SUCCESS else { return }
    IOHIDSetModifierLockState(connection, Int32(kIOHIDCapsLockState), false)
    IOServiceClose(connection)
}

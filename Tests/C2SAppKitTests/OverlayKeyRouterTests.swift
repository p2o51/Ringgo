import AppKit
import XCTest
@testable import C2SAppKit

final class OverlayKeyRouterTests: XCTestCase {

    private func commandModeContext(canRunCommands: Bool = true,
                                    inTextEditor: Bool = false,
                                    editorHasMarkedText: Bool = false,
                                    editorHasSelection: Bool = false,
                                    inWebView: Bool = false,
                                    imageEditExpanded: Bool = false,
                                    voiceActive: Bool = false,
                                    voiceEntryEnabled: Bool = ResultVoiceInput.isUIEnabled,
                                    hasDetailURL: Bool = false,
                                    canCopySelection: Bool = true) -> OverlayKeyContext {
        OverlayKeyContext(
            mode: .search,
            canRunCommands: canRunCommands,
            imageEditExpanded: imageEditExpanded,
            voiceActive: voiceActive,
            voiceEntryEnabled: voiceEntryEnabled,
            hasDetailURL: hasDetailURL,
            inTextEditor: inTextEditor,
            editorHasMarkedText: editorHasMarkedText,
            editorHasSelection: editorHasSelection,
            inWebView: inWebView,
            canCopySelection: canCopySelection
        )
    }

    func testSpaceIsIgnoredWhenVoiceEntryDisabledByDefault() {
        XCTAssertFalse(ResultVoiceInput.isUIEnabled)
        let space = OverlayKeyInput(keyCode: 49, characters: " ", charactersIgnoringModifiers: " ")
        XCTAssertEqual(OverlayKeyRouter.route(input: space, context: commandModeContext()), .passthrough)
        XCTAssertEqual(OverlayKeyRouter.route(input: space, context: commandModeContext(canCopySelection: false)), .passthrough)
    }

    func testSpaceTogglesVoiceWhenVoiceEntryEnabledAndIgnoresRepeat() {
        let ctx = commandModeContext(voiceEntryEnabled: true)
        XCTAssertEqual(
            OverlayKeyRouter.route(input: .init(keyCode: 49, characters: " ", charactersIgnoringModifiers: " "),
                                   context: ctx),
            .toggleVoice
        )
        XCTAssertEqual(
            OverlayKeyRouter.route(input: .init(keyCode: 49, characters: " ", charactersIgnoringModifiers: " ", isRepeat: true),
                                   context: ctx),
            .consumeSilent
        )
        // Caps Lock on should still trigger voice
        XCTAssertEqual(
            OverlayKeyRouter.route(input: .init(keyCode: 49, characters: " ", charactersIgnoringModifiers: " ", modifiers: [.capsLock]),
                                   context: ctx),
            .toggleVoice
        )
    }

    func testSpacePassesThroughWhenTypingOrBrushing() {
        let space = OverlayKeyInput(keyCode: 49, characters: " ", charactersIgnoringModifiers: " ")
        XCTAssertEqual(OverlayKeyRouter.route(input: space, context: commandModeContext(inTextEditor: true)), .passthrough)
        XCTAssertEqual(OverlayKeyRouter.route(input: space, context: commandModeContext(inWebView: true)), .passthrough)
        XCTAssertEqual(OverlayKeyRouter.route(input: space, context: commandModeContext(imageEditExpanded: true)), .passthrough)
        XCTAssertEqual(OverlayKeyRouter.route(input: space, context: commandModeContext(canRunCommands: false)), .passthrough)
    }

    func testFullScreenNoSelectionSupportsSpaceDigitsTabAndTypeToAsk() {
        // Full-screen command mode: no selection to copy (canCopySelection = false), commands enabled
        let fullScreenCtx = commandModeContext(canRunCommands: true, canCopySelection: false)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 49, characters: " ", charactersIgnoringModifiers: " "), context: fullScreenCtx), .passthrough)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 18, characters: "1", charactersIgnoringModifiers: "1"), context: fullScreenCtx), .triggerTool(0))
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 20, characters: "3", charactersIgnoringModifiers: "3"), context: fullScreenCtx), .triggerTool(2))
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 48, characters: "\t", charactersIgnoringModifiers: "\t"), context: fullScreenCtx), .focusAskBar)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 6, characters: "z", charactersIgnoringModifiers: "z"), context: fullScreenCtx), .focusAskBarAndForward)
        // ⌘C with nothing selected passes through rather than trying to copy
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 8, characters: "c", charactersIgnoringModifiers: "c", modifiers: [.command]), context: fullScreenCtx), .passthrough)
    }

    func testDigits1Through9TriggerPresetToolsInCommandMode() {
        let ctx = commandModeContext()
        for digit in 1...9 {
            let s = String(digit)
            XCTAssertEqual(
                OverlayKeyRouter.route(input: .init(keyCode: 18, characters: s, charactersIgnoringModifiers: s),
                                       context: ctx),
                .triggerTool(digit - 1)
            )
            XCTAssertEqual(
                OverlayKeyRouter.route(input: .init(keyCode: 18, characters: s, charactersIgnoringModifiers: s, isRepeat: true),
                                       context: ctx),
                .consumeSilent
            )
        }
        // Caps Lock on still triggers tool
        XCTAssertEqual(
            OverlayKeyRouter.route(input: .init(keyCode: 18, characters: "2", charactersIgnoringModifiers: "2", modifiers: [.capsLock]),
                                   context: ctx),
            .triggerTool(1)
        )
    }

    func testDigitsPassThroughWhileTypingButCommandDigitsStillWork() {
        let typingCtx = commandModeContext(inTextEditor: true)
        XCTAssertEqual(
            OverlayKeyRouter.route(input: .init(keyCode: 18, characters: "1", charactersIgnoringModifiers: "1"),
                                   context: typingCtx),
            .passthrough
        )
        XCTAssertEqual(
            OverlayKeyRouter.route(input: .init(keyCode: 18, characters: "3", charactersIgnoringModifiers: "3", modifiers: [.command]),
                                   context: typingCtx),
            .triggerTool(2)
        )
    }

    func testShift1EntersAskBarAsExclamationInsteadOfTool1() {
        let ctx = commandModeContext()
        XCTAssertEqual(
            OverlayKeyRouter.route(input: .init(keyCode: 18, characters: "!", charactersIgnoringModifiers: "1", modifiers: [.shift]),
                                   context: ctx),
            .focusAskBarAndForward
        )
    }

    func testTabAndReturnFocusAskBar() {
        let ctx = commandModeContext()
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 48, characters: "\t", charactersIgnoringModifiers: "\t"), context: ctx), .focusAskBar)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 36, characters: "\r", charactersIgnoringModifiers: "\r"), context: ctx), .focusAskBar)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 76, characters: "\u{03}", charactersIgnoringModifiers: "\u{03}"), context: ctx), .focusAskBar)
        // Inside text editor they pass through normally (so Return submits the question)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 36, characters: "\r", charactersIgnoringModifiers: "\r"), context: commandModeContext(inTextEditor: true)), .passthrough)
    }

    func testLettersAndPunctuationFocusAndForwardOriginalEventForIME() {
        let ctx = commandModeContext()
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 6, characters: "z", charactersIgnoringModifiers: "z"), context: ctx), .focusAskBarAndForward)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 0, characters: "A", charactersIgnoringModifiers: "a", modifiers: [.shift]), context: ctx), .focusAskBarAndForward)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 44, characters: "?", charactersIgnoringModifiers: "/", modifiers: [.shift]), context: ctx), .focusAskBarAndForward)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 29, characters: "0", charactersIgnoringModifiers: "0"), context: ctx), .focusAskBarAndForward)
    }

    func testNonPrintableKeysAndModifiedShortcutsDoNotJumpIntoAskBar() {
        let ctx = commandModeContext()
        // Arrow key (NSLeftArrowFunctionKey = 0xF702)
        let leftArrow = String(UnicodeScalar(0xF702)!)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 123, characters: leftArrow, charactersIgnoringModifiers: leftArrow), context: ctx), .passthrough)
        // Backspace / Delete
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 51, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}"), context: ctx), .passthrough)
        // ⌘V / ⌃A / ⌥E
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 9, characters: "v", charactersIgnoringModifiers: "v", modifiers: [.command]), context: ctx), .passthrough)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 0, characters: "a", charactersIgnoringModifiers: "a", modifiers: [.control]), context: ctx), .passthrough)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 14, characters: "", charactersIgnoringModifiers: "e", modifiers: [.option]), context: ctx), .passthrough)
    }

    func testEscapeRespectsActiveIMECompositionAndLayeredDismiss() {
        let esc = OverlayKeyInput(keyCode: 53, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}")
        // IME composing: must pass through to cancel candidate bar without dismissing overlay
        XCTAssertEqual(
            OverlayKeyRouter.route(input: esc, context: commandModeContext(inTextEditor: true, editorHasMarkedText: true)),
            .passthrough
        )
        // Normal layered Esc order
        XCTAssertEqual(
            OverlayKeyRouter.route(input: esc, context: commandModeContext(imageEditExpanded: true, voiceActive: true, hasDetailURL: true)),
            .collapseImageEdit
        )
        XCTAssertEqual(
            OverlayKeyRouter.route(input: esc, context: commandModeContext(voiceActive: true, hasDetailURL: true)),
            .stopVoice
        )
        XCTAssertEqual(
            OverlayKeyRouter.route(input: esc, context: commandModeContext(hasDetailURL: true)),
            .closeDetail
        )
        XCTAssertEqual(
            OverlayKeyRouter.route(input: esc, context: commandModeContext()),
            .dismiss
        )
    }

    func testCommandCCopyRouting() {
        let cmdC = OverlayKeyInput(keyCode: 8, characters: "c", charactersIgnoringModifiers: "c", modifiers: [.command])
        XCTAssertEqual(OverlayKeyRouter.route(input: cmdC, context: commandModeContext()), .copySelection)
        XCTAssertEqual(OverlayKeyRouter.route(input: cmdC, context: commandModeContext(inTextEditor: true, editorHasSelection: false)), .copySelection)
        XCTAssertEqual(OverlayKeyRouter.route(input: cmdC, context: commandModeContext(inTextEditor: true, editorHasSelection: true)), .passthrough)
        XCTAssertEqual(OverlayKeyRouter.route(input: cmdC, context: commandModeContext(inWebView: true)), .passthrough)
    }

    func testShotModeRouting() {
        let shotCtx = OverlayKeyContext(
            mode: .shot,
            canRunCommands: false,
            imageEditExpanded: false,
            voiceActive: false,
            voiceEntryEnabled: false,
            hasDetailURL: false,
            inTextEditor: false,
            editorHasMarkedText: false,
            editorHasSelection: false,
            inWebView: false,
            canCopySelection: false
        )
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 36, characters: "\r", charactersIgnoringModifiers: "\r"), context: shotCtx), .fireShotFullScreen)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 49, characters: " ", charactersIgnoringModifiers: " "), context: shotCtx), .passthrough)
        XCTAssertEqual(OverlayKeyRouter.route(input: .init(keyCode: 53, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}"), context: shotCtx), .dismiss)
    }
}

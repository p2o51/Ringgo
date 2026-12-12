import XCTest
@testable import C2SCore

final class ToolDefinitionTests: XCTestCase {

    func testRenderPromptReplacesSelectionAndTargetLanguage() {
        let tool = ToolDefinition(
            name: "Explain",
            target: .text,
            promptTemplate: "Translate to {target_language} and explain: {selection}"
        )
        let prompt = tool.renderPrompt(selection: "  closure capture list  ", targetLanguage: "中文")
        XCTAssertEqual(prompt, "Translate to 中文 and explain: closure capture list")
    }

    func testTextToolAppendsSelectionWhenPlaceholderOmitted() {
        let tool = ToolDefinition(
            name: "Summarize",
            target: .text,
            promptTemplate: "用三句话总结要点："
        )
        let prompt = tool.renderPrompt(selection: "Hello world", targetLanguage: "中文")
        XCTAssertEqual(prompt, "用三句话总结要点：\n\nHello world")
    }

    func testImageToolDoesNotAppendEmptySelection() {
        let tool = ToolDefinition(
            name: "Diagram",
            target: .image,
            promptTemplate: "把图里的架构转成 {target_language} 说明"
        )
        let prompt = tool.renderPrompt(selection: "", targetLanguage: "中文")
        XCTAssertEqual(prompt, "把图里的架构转成 中文 说明")
    }

    func testDuplicateBuiltInCreatesEditableCustomTool() {
        let builtIn = ToolDefinition(
            id: ToolDefinition.builtInTextTranslateID,
            name: "翻译",
            icon: "translate",
            target: .text,
            promptTemplate: "翻译成{target_language}: {selection}",
            model: .neon,
            isBuiltIn: true,
            isPinned: true
        )
        let copy = builtIn.duplicateAsCustom(id: "custom-1", copySuffix: "（副本）")
        XCTAssertEqual(copy.id, "custom-1")
        XCTAssertFalse(copy.isBuiltIn)
        XCTAssertEqual(copy.name, "翻译（副本）")
        XCTAssertEqual(copy.model, .neon)
        XCTAssertEqual(copy.target, .text)
    }

    func testCodableRoundTrip() throws {
        let tool = ToolDefinition(
            id: "t1",
            name: "解释代码",
            icon: "chevron.left.forwardslash.chevron.right",
            target: .text,
            promptTemplate: "解释代码：{selection}",
            model: .carbon,
            isBuiltIn: false,
            isPinned: false
        )
        let data = try JSONEncoder().encode(tool)
        let decoded = try JSONDecoder().decode(ToolDefinition.self, from: data)
        XCTAssertEqual(decoded, tool)
    }
}

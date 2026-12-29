import AppKit

/// 结果面板里的回答正文:从页面读回来的文字(带标题 / 粗体记号)→ 显示用的富文本 + 复制用的纯文本。
struct EditorAnswerText: Equatable {
    /// 带记号的原文(流式时用来判断是不是「接着往下写」)。
    let marked: String
    /// 复制用。
    let plain: String

    init(marked: String) {
        self.marked = marked
        plain = String(marked.filter { !Self.marks.contains($0) })
    }

    static let empty = EditorAnswerText(marked: "")
    var isEmpty: Bool { plain.isEmpty }

    private static let marks: Set<Character> = [
        AIModeAnswerReader.headingMark, AIModeAnswerReader.boldMark, AIModeAnswerReader.endMark,
    ]

    static let bodySize: CGFloat = 15

    /// 正文 15、行距 24;标题 18 半粗;段落之间半行(原来的空行)。
    func attributed(question: String?, note: String?) -> NSAttributedString {
        let result = NSMutableAttributedString()
        if let question, !question.isEmpty {
            result.append(Self.line(question, font: .systemFont(ofSize: Self.bodySize), color: .secondaryLabelColor,
                                    spacing: isEmpty ? 0 : 10))
        }
        var font = Self.font(.regular)
        var run = ""
        var lineStart = true, lineHasHeading = false
        var paragraphStart = 0
        let body = NSMutableAttributedString()

        func flush() {
            guard !run.isEmpty else { return }
            body.append(NSAttributedString(string: run, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
            run = ""
        }
        func endParagraph(next blank: Bool) {
            flush()
            let range = NSRange(location: paragraphStart, length: body.length - paragraphStart)
            body.addAttribute(.paragraphStyle, value: Self.paragraph(heading: lineHasHeading, spacing: blank ? 10 : 2),
                              range: range)
            paragraphStart = body.length
            lineStart = true
            lineHasHeading = false
        }

        let characters = Array(marked)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            index += 1
            switch character {
            case AIModeAnswerReader.headingMark:
                flush()
                // 只有整行才是标题;行中间的当粗体
                font = lineStart ? Self.font(.heading) : Self.font(.bold)
                lineHasHeading = lineHasHeading || lineStart
            case AIModeAnswerReader.boldMark:
                flush()
                font = Self.font(.bold)
            case AIModeAnswerReader.endMark:
                flush()
                font = Self.font(.regular)
            case "\n":
                var blank = false
                while index < characters.count, characters[index] == "\n" { blank = true; index += 1 }
                run += "\n"
                endParagraph(next: blank)
            default:
                run.append(character)
                lineStart = false
            }
        }
        endParagraph(next: false)
        result.append(body)
        if let note, !note.isEmpty {
            if result.length > 0 { result.append(NSAttributedString(string: "\n")) }
            result.append(Self.line(note, font: .systemFont(ofSize: 12), color: .secondaryLabelColor, spacing: 0, before: 10))
            result.replaceCharacters(in: NSRange(location: result.length - 1, length: 1), with: "")
        }
        return result
    }

    private enum Face { case regular, bold, heading }

    private static func font(_ face: Face) -> NSFont {
        switch face {
        case .regular: return .systemFont(ofSize: bodySize)
        case .bold: return .systemFont(ofSize: bodySize, weight: .semibold)
        case .heading: return .systemFont(ofSize: 18, weight: .semibold)
        }
    }

    private static func paragraph(heading: Bool, spacing: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = heading ? 26 : 23
        style.maximumLineHeight = style.minimumLineHeight
        style.paragraphSpacing = spacing
        style.lineBreakStrategy = [.pushOut, .hangulWordPriority]
        return style
    }

    private static func line(_ text: String, font: NSFont, color: NSColor, spacing: CGFloat,
                             before: CGFloat = 0) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.paragraphSpacing = spacing
        style.paragraphSpacingBefore = before
        return NSAttributedString(string: text + "\n", attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: style,
        ])
    }
}

import Foundation

/// 二维码 payload 的意图分类(纯逻辑,可单测)。
/// 支持 http/https 网址、mailto 邮件、tel 电话、WIFI 配网、vCard/MECARD 名片，其余归纯文本。
public enum BarcodeContent: Equatable, Sendable {
    case url(URL)
    case email(address: String, url: URL)
    case phone(number: String, url: URL)
    case wifi(ssid: String, password: String?, security: String?)
    case contact(name: String?, raw: String)
    case text(String)
}

/// 二维码解码结果:`payload` 保留**完整原文**(截断只在视图层做,复制复制全文),
/// `content` 是分类后的意图。
public struct BarcodeResult: Equatable, Sendable {
    public let payload: String
    public let content: BarcodeContent

    public init(payload: String, content: BarcodeContent) {
        self.payload = payload
        self.content = content
    }
}

public enum BarcodePayload {
    private static let webSchemes: Set<String> = ["http", "https"]

    /// 分类 payload。**必须显式判 scheme/前缀**:macOS 14 起 `URL(string:)` 对垃圾串
    /// 也不返回 nil(宽松解析、按需百分号转义),靠「解析成功」判 URL 会把
    /// `hello world` 也当成链接。裸域(如 `example.com`)保持按文本处理。
    public static func classify(_ raw: String) -> BarcodeResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return BarcodeResult(payload: raw, content: .text(raw))
        }

        // 1. Web URL (http/https + non-empty host)
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           webSchemes.contains(scheme),
           let host = url.host, !host.isEmpty {
            return BarcodeResult(payload: raw, content: .url(url))
        }

        let lower = trimmed.lowercased()

        // 2. Mailto (mailto:user@example.com)
        if lower.hasPrefix("mailto:") {
            let rest = String(trimmed.dropFirst("mailto:".count))
            let address = rest.split(separator: "?", maxSplits: 1).first.map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !address.isEmpty, address.contains("@"), let url = URL(string: trimmed) {
                return BarcodeResult(payload: raw, content: .email(address: address, url: url))
            }
        }

        // 3. Phone (tel:+81...)
        if lower.hasPrefix("tel:") {
            let number = String(trimmed.dropFirst("tel:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !number.isEmpty, let url = URL(string: trimmed) {
                return BarcodeResult(payload: raw, content: .phone(number: number, url: url))
            }
        }

        // 4. Wi-Fi (WIFI:S:<ssid>;T:<type>;P:<password>;;)
        if lower.hasPrefix("wifi:") {
            if let wifi = parseWiFi(String(trimmed.dropFirst("wifi:".count))) {
                return BarcodeResult(payload: raw, content: wifi)
            }
        }

        // 5. Contact (BEGIN:VCARD / MECARD:)
        if lower.hasPrefix("begin:vcard") {
            return BarcodeResult(payload: raw, content: .contact(name: parseVCardName(trimmed), raw: raw))
        }
        if lower.hasPrefix("mecard:") {
            return BarcodeResult(payload: raw, content: .contact(name: parseMeCardName(trimmed), raw: raw))
        }

        return BarcodeResult(payload: raw, content: .text(raw))
    }

    private static func parseWiFi(_ body: String) -> BarcodeContent? {
        var ssid: String?
        var password: String?
        var security: String?
        for field in splitEscaped(body, separator: ";") {
            guard let colon = field.firstIndex(of: ":") else { continue }
            let key = field[..<colon].uppercased()
            let val = unescapeQR(String(field[field.index(after: colon)...]))
            switch key {
            case "S": if !val.isEmpty { ssid = val }
            case "P": if !val.isEmpty { password = val }
            case "T": if !val.isEmpty && val.lowercased() != "nopass" { security = val }
            default: break
            }
        }
        guard let ssid else { return nil }
        return .wifi(ssid: ssid, password: password, security: security)
    }

    private static func parseVCardName(_ raw: String) -> String? {
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.uppercased().hasPrefix("FN:") || trimmed.uppercased().hasPrefix("FN;") {
                if let colon = trimmed.firstIndex(of: ":") {
                    let name = String(trimmed[trimmed.index(after: colon)...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty { return name }
                }
            }
        }
        return nil
    }

    private static func parseMeCardName(_ raw: String) -> String? {
        let body = String(raw.dropFirst("MECARD:".count))
        for field in splitEscaped(body, separator: ";") {
            if field.uppercased().hasPrefix("N:") {
                let name = unescapeQR(String(field.dropFirst(2)))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { return name }
            }
        }
        return nil
    }

    private static func splitEscaped(_ text: String, separator: Character) -> [String] {
        var parts: [String] = []
        var current = ""
        var escaped = false
        for ch in text {
            if escaped {
                current.append("\\")
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == separator {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    private static func unescapeQR(_ s: String) -> String {
        s.replacingOccurrences(of: "\\;", with: ";")
         .replacingOccurrences(of: "\\:", with: ":")
         .replacingOccurrences(of: "\\,", with: ",")
         .replacingOccurrences(of: "\\\\", with: "\\")
    }
}

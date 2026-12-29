import Foundation

/// Zero-dependency CommonMark / GFM block AST adapted from BridgeChat v0.5.0 (`codex/bridgechat-markdown`).
/// - On Apple platforms (`Darwin`: iOS 16–26 / macOS), parses directly via Foundation `AttributedString(markdown:)` + `PresentationIntent`.
/// - On non-Darwin hosts (Linux CI), provides a deterministic pure-Swift CommonMark/GFM block parser producing the identical AST contract.
/// - Enforces strict URL allowlist (`http`/`https` only), image link sanitization, table column padding, and max nesting depth (24).
public struct MarkdownBlock: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case paragraph
        case heading(Int)
        case code(String?)
        case quote
        case unorderedList
        case orderedList
        case item(Int, checked: Bool?)
        case table([ColumnAlignment])
        case row(header: Bool)
        case cell(Int)
        case rule
    }

    public enum ColumnAlignment: Equatable, Sendable { case leading, center, trailing }

    public let id: Int
    public let kind: Kind
    public let content: AttributedString
    public let children: [MarkdownBlock]

    public init(id: Int, kind: Kind, content: AttributedString, children: [MarkdownBlock]) {
        self.id = id
        self.kind = kind
        self.content = content
        self.children = children
    }

    public var attributedText: AttributedString {
        if children.isEmpty { return content }
        var value = content
        for child in children {
            if !value.characters.isEmpty { value.append(AttributedString("\n")) }
            value.append(child.attributedText)
        }
        return value
    }

    public var plainText: String { String(attributedText.characters) }
}

public enum MarkdownDocument {
    public static let maxNestingDepth = 24

    public static func allowedURL(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil
    }

    public static func parse(_ source: String) -> [MarkdownBlock] {
        guard !source.isEmpty else { return [] }
        #if canImport(Darwin)
        return parseWithAppleFoundation(source)
        #else
        return parsePortableCommonMarkGFM(source, depth: 0)
        #endif
    }

    private static func plain(_ text: String) -> MarkdownBlock {
        MarkdownBlock(id: 0, kind: .paragraph, content: AttributedString(text), children: [])
    }

    // MARK: - Apple Foundation PresentationIntent Parser (iOS 16–26 / macOS)

    #if canImport(Darwin)
    private static func parseWithAppleFoundation(_ source: String) -> [MarkdownBlock] {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let parsed = try? AttributedString(markdown: source, options: options) else {
            return [plain(source)]
        }
        var roots: [Builder] = []
        var nodes: [Int: Builder] = [:]

        for run in parsed.runs {
            var parent: Builder?
            for component in (run.presentationIntent?.components ?? []).reversed() {
                let node: Builder
                if let existing = nodes[component.identity] {
                    node = existing
                } else {
                    node = Builder(id: component.identity, kind: kind(component.kind))
                    nodes[component.identity] = node
                    if let parent = parent { parent.children.append(node) }
                    else { roots.append(node) }
                }
                parent = node
            }
            if parent == nil {
                let node = Builder(id: -roots.count - 1, kind: .paragraph)
                roots.append(node)
                parent = node
            }
            var text = AttributedString(parsed[run.range])
            text.presentationIntent = nil
            if let url = run.link, !allowedURL(url) { text.link = nil }
            if let image = run.imageURL {
                let label = String(text.characters)
                text = AttributedString(label.isEmpty ? "图片" : "图片：" + label)
                if allowedURL(image) { text.link = image }
            }
            parent?.content.append(text)
        }
        if roots.isEmpty {
            return source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [plain(source)]
        }
        return roots.map { $0.freeze(depth: 0) }
    }

    private static func kind(_ intent: PresentationIntent.Kind) -> MarkdownBlock.Kind {
        switch intent {
        case .paragraph: return .paragraph
        case .header(let level): return .heading(level)
        case .codeBlock(let language): return .code(language)
        case .blockQuote: return .quote
        case .unorderedList: return .unorderedList
        case .orderedList: return .orderedList
        case .listItem(let ordinal): return .item(ordinal, checked: nil)
        case .table(let columns):
            return .table(columns.map { column in
                switch column.alignment {
                case .center: return .center
                case .right: return .trailing
                case .left: return .leading
                @unknown default: return .leading
                }
            })
        case .tableHeaderRow: return .row(header: true)
        case .tableRow: return .row(header: false)
        case .tableCell(let column): return .cell(column)
        case .thematicBreak: return .rule
        @unknown default: return .paragraph
        }
    }

    private final class Builder {
        let id: Int
        let kind: MarkdownBlock.Kind
        var content = AttributedString()
        var children: [Builder] = []

        init(id: Int, kind: MarkdownBlock.Kind) { self.id = id; self.kind = kind }

        func freeze(depth: Int) -> MarkdownBlock {
            if depth >= MarkdownDocument.maxNestingDepth {
                var text = content
                var pending = Array(children.reversed())
                while let child = pending.popLast() {
                    text.append(AttributedString("\n"))
                    text.append(child.content)
                    pending.append(contentsOf: child.children.reversed())
                }
                return MarkdownBlock(id: id, kind: .paragraph, content: text, children: [])
            }
            var values = children.map { $0.freeze(depth: depth + 1) }
            var finalKind = kind
            if case .table(let columns) = kind {
                values = values.map { row in
                    var cells: [Int: MarkdownBlock] = [:]
                    for cell in row.children {
                        if case .cell(let column) = cell.kind { cells[column] = cell }
                    }
                    let complete = columns.indices.map { column in
                        cells[column] ?? MarkdownBlock(id: -column - 1, kind: .cell(column), content: AttributedString(), children: [])
                    }
                    return MarkdownBlock(id: row.id, kind: row.kind, content: row.content, children: complete)
                }
            }
            if case .item(let ordinal, _) = kind, let first = values.first, first.kind == .paragraph {
                let prefix = String(first.content.characters.prefix(4)).lowercased()
                if prefix == "[x] " || prefix == "[ ] " {
                    var text = first.content
                    let end = text.characters.index(text.startIndex, offsetBy: 4)
                    text.removeSubrange(text.startIndex..<end)
                    values[0] = MarkdownBlock(id: first.id, kind: first.kind, content: text, children: first.children)
                    finalKind = .item(ordinal, checked: prefix == "[x] ")
                }
            }
            return MarkdownBlock(id: id, kind: finalKind, content: content, children: values)
        }
    }
    #endif

    // MARK: - Portable Pure-Swift CommonMark / GFM Block Parser (Linux Host Verification)

    #if !canImport(Darwin)
    private static func parsePortableCommonMarkGFM(_ source: String, depth: Int) -> [MarkdownBlock] {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
        if depth >= maxNestingDepth {
            return [MarkdownBlock(id: 1, kind: .paragraph, content: parseInline(normalized.trimmingCharacters(in: .whitespacesAndNewlines)), children: [])]
        }

        let lines = normalized.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var nextID = 1
        func allocID() -> Int { defer { nextID += 1 }; return nextID }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                i += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let fenceChar = trimmed.first!
                let fenceLen = trimmed.prefix(while: { $0 == fenceChar }).count
                let langRaw = String(trimmed.dropFirst(fenceLen)).trimmingCharacters(in: .whitespaces)
                let lang: String? = langRaw.isEmpty ? nil : langRaw
                i += 1
                var codeLines: [String] = []
                while i < lines.count {
                    let closeTrim = lines[i].trimmingCharacters(in: .whitespaces)
                    if closeTrim.prefix(while: { $0 == fenceChar }).count >= fenceLen &&
                        closeTrim.drop(while: { $0 == fenceChar }).trimmingCharacters(in: .whitespaces).isEmpty {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(MarkdownBlock(id: allocID(), kind: .code(lang), content: AttributedString(codeLines.joined(separator: "\n")), children: []))
                continue
            }

            // 2. Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                blocks.append(MarkdownBlock(id: allocID(), kind: .rule, content: AttributedString(), children: []))
                i += 1
                continue
            }

            // 3. ATX Heading (#..######)
            if let (level, text) = parseHeading(trimmed) {
                blocks.append(MarkdownBlock(id: allocID(), kind: .heading(level), content: parseInline(text), children: []))
                i += 1
                continue
            }

            // 4. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let qt = lines[i].trimmingCharacters(in: .whitespaces)
                    guard qt.hasPrefix(">") else { break }
                    var inner = String(qt.dropFirst())
                    if inner.hasPrefix(" ") { inner = String(inner.dropFirst()) }
                    quoteLines.append(inner)
                    i += 1
                }
                let children = parsePortableCommonMarkGFM(quoteLines.joined(separator: "\n"), depth: depth + 1)
                if depth + 1 >= maxNestingDepth {
                    let flattened = children.map(\.plainText).joined(separator: "\n")
                    blocks.append(MarkdownBlock(id: allocID(), kind: .paragraph, content: AttributedString(flattened), children: []))
                } else {
                    blocks.append(MarkdownBlock(id: allocID(), kind: .quote, content: AttributedString(), children: children))
                }
                continue
            }

            // 5. GFM Table (header row + separator row)
            if i + 1 < lines.count,
               let alignments = parseTableSeparator(lines[i + 1]),
               lines[i].contains("|") {
                let headerCells = splitTableRow(lines[i])
                var rows: [MarkdownBlock] = []
                let headerBlocks = alignments.indices.map { col in
                    let cellText = col < headerCells.count ? headerCells[col] : ""
                    return MarkdownBlock(id: allocID(), kind: .cell(col), content: parseInline(cellText), children: [])
                }
                rows.append(MarkdownBlock(id: allocID(), kind: .row(header: true), content: AttributedString(), children: headerBlocks))
                i += 2
                while i < lines.count {
                    let rowLine = lines[i].trimmingCharacters(in: .whitespaces)
                    if rowLine.isEmpty || !rowLine.contains("|") { break }
                    let rawCells = splitTableRow(lines[i])
                    let cellBlocks = alignments.indices.map { col in
                        let cellText = col < rawCells.count ? rawCells[col] : ""
                        return MarkdownBlock(id: allocID(), kind: .cell(col), content: parseInline(cellText), children: [])
                    }
                    rows.append(MarkdownBlock(id: allocID(), kind: .row(header: false), content: AttributedString(), children: cellBlocks))
                    i += 1
                }
                blocks.append(MarkdownBlock(id: allocID(), kind: .table(alignments), content: AttributedString(), children: rows))
                continue
            }

            // 6. Unordered list (-, *, +)
            if parseUnorderedItem(trimmed) != nil {
                var items: [MarkdownBlock] = []
                var ordinal = 1
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard let rawItem = parseUnorderedItem(t) else { break }
                    var text = rawItem
                    var checked: Bool? = nil
                    let lower4 = String(text.prefix(4)).lowercased()
                    if lower4 == "[x] " || lower4 == "[ ] " {
                        checked = (lower4 == "[x] ")
                        text = String(text.dropFirst(4))
                    }
                    let para = MarkdownBlock(id: allocID(), kind: .paragraph, content: parseInline(text), children: [])
                    items.append(MarkdownBlock(id: allocID(), kind: .item(ordinal, checked: checked), content: AttributedString(), children: [para]))
                    ordinal += 1
                    i += 1
                }
                blocks.append(MarkdownBlock(id: allocID(), kind: .unorderedList, content: AttributedString(), children: items))
                continue
            }

            // 7. Ordered list (1. ...)
            if parseOrderedItem(trimmed) != nil {
                var items: [MarkdownBlock] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard let (ord, rawItem) = parseOrderedItem(t) else { break }
                    var text = rawItem
                    var checked: Bool? = nil
                    let lower4 = String(text.prefix(4)).lowercased()
                    if lower4 == "[x] " || lower4 == "[ ] " {
                        checked = (lower4 == "[x] ")
                        text = String(text.dropFirst(4))
                    }
                    let para = MarkdownBlock(id: allocID(), kind: .paragraph, content: parseInline(text), children: [])
                    items.append(MarkdownBlock(id: allocID(), kind: .item(ord, checked: checked), content: AttributedString(), children: [para]))
                    i += 1
                }
                blocks.append(MarkdownBlock(id: allocID(), kind: .orderedList, content: AttributedString(), children: items))
                continue
            }

            // 8. Paragraph (collect contiguous lines until blank or block starter)
            var paraLines: [String] = []
            while i < lines.count {
                let cur = lines[i]
                let t = cur.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("```") || t.hasPrefix("~~~") || t.hasPrefix(">")
                    || isThematicBreak(t) || parseHeading(t) != nil
                    || parseUnorderedItem(t) != nil || parseOrderedItem(t) != nil {
                    break
                }
                if i + 1 < lines.count && cur.contains("|") && parseTableSeparator(lines[i + 1]) != nil {
                    break
                }
                paraLines.append(t)
                i += 1
            }
            let joined = paraLines.joined(separator: "\n")
            if !joined.isEmpty {
                blocks.append(MarkdownBlock(id: allocID(), kind: .paragraph, content: parseInline(joined), children: []))
            }
        }
        return blocks
    }

    private static func isThematicBreak(_ line: String) -> Bool {
        let stripped = line.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ line: String) -> (Int, String)? {
        let hashes = line.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return nil }
        let rest = line.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        return (hashes, String(rest.dropFirst()).trimmingCharacters(in: .whitespaces))
    }

    private static func parseUnorderedItem(_ line: String) -> String? {
        for prefix in ["- ", "* ", "+ "] {
            if line.hasPrefix(prefix) {
                return String(line.dropFirst(prefix.count))
            }
        }
        return nil
    }

    private static func parseOrderedItem(_ line: String) -> (Int, String)? {
        let digits = line.prefix(while: { $0.isNumber })
        guard !digits.isEmpty, let ord = Int(digits) else { return nil }
        let rest = line.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return (ord, String(rest.dropFirst(2)))
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        return trimmed.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func parseTableSeparator(_ line: String) -> [MarkdownBlock.ColumnAlignment]? {
        guard line.contains("|") else { return nil }
        let cells = splitTableRow(line)
        guard !cells.isEmpty else { return nil }
        var alignments: [MarkdownBlock.ColumnAlignment] = []
        for cell in cells {
            guard cell.count >= 3 else { return nil }
            let startsColon = cell.hasPrefix(":")
            let endsColon = cell.hasSuffix(":")
            let core = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return nil }
            if startsColon && endsColon {
                alignments.append(.center)
            } else if endsColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    /// Parses inline images `![alt](url)`, links `[label](url)`, inline code `` `code` ``, and emphasis,
    /// stripping disallowed URL schemes (`javascript:`, `tel:`, `file:`, etc.) while keeping `http`/`https`.
    private static func parseInline(_ source: String) -> AttributedString {
        var result = AttributedString()
        let chars = Array(source)
        var i = 0
        var plainBuf = ""

        func flushPlain() {
            if !plainBuf.isEmpty {
                result.append(AttributedString(plainBuf))
                plainBuf = ""
            }
        }

        while i < chars.count {
            // Image ![alt](url)
            if chars[i] == "!", i + 1 < chars.count, chars[i + 1] == "[" {
                if let closeBracket = findChar("]", in: chars, from: i + 2),
                   closeBracket + 1 < chars.count, chars[closeBracket + 1] == "(",
                   let closeParen = findClosingParen(in: chars, from: closeBracket + 2) {
                    flushPlain()
                    let alt = String(chars[(i + 2)..<closeBracket])
                    let rawURL = String(chars[(closeBracket + 2)..<closeParen]).trimmingCharacters(in: .whitespaces)
                    var seg = AttributedString(alt.isEmpty ? "图片" : "图片：" + alt)
                    if let url = URL(string: rawURL), allowedURL(url) {
                        seg.link = url
                    }
                    result.append(seg)
                    i = closeParen + 1
                    continue
                }
            }

            // Link [label](url)
            if chars[i] == "[" {
                if let closeBracket = findChar("]", in: chars, from: i + 1),
                   closeBracket + 1 < chars.count, chars[closeBracket + 1] == "(",
                   let closeParen = findClosingParen(in: chars, from: closeBracket + 2) {
                    flushPlain()
                    let label = String(chars[(i + 1)..<closeBracket])
                    let rawURL = String(chars[(closeBracket + 2)..<closeParen]).trimmingCharacters(in: .whitespaces)
                    var seg = AttributedString(label)
                    if let url = URL(string: rawURL), allowedURL(url) {
                        seg.link = url
                    }
                    result.append(seg)
                    i = closeParen + 1
                    continue
                }
            }

            // Inline code `code`
            if chars[i] == "`", let closeTick = findChar("`", in: chars, from: i + 1) {
                flushPlain()
                let code = String(chars[(i + 1)..<closeTick])
                result.append(AttributedString(code))
                i = closeTick + 1
                continue
            }

            // Bold **text** or __text__
            if i + 1 < chars.count && ((chars[i] == "*" && chars[i + 1] == "*") || (chars[i] == "_" && chars[i + 1] == "_")) {
                let marker = chars[i]
                var j = i + 2
                var foundEnd: Int?
                while j + 1 < chars.count {
                    if chars[j] == marker && chars[j + 1] == marker {
                        foundEnd = j
                        break
                    }
                    j += 1
                }
                if let end = foundEnd {
                    flushPlain()
                    let inner = String(chars[(i + 2)..<end])
                    result.append(AttributedString(inner))
                    i = end + 2
                    continue
                }
            }

            plainBuf.append(chars[i])
            i += 1
        }
        flushPlain()
        return result
    }

    private static func findChar(_ target: Character, in chars: [Character], from start: Int) -> Int? {
        var idx = start
        while idx < chars.count {
            if chars[idx] == target { return idx }
            idx += 1
        }
        return nil
    }

    private static func findClosingParen(in chars: [Character], from start: Int) -> Int? {
        var idx = start
        var depth = 0
        while idx < chars.count {
            if chars[idx] == "(" {
                depth += 1
            } else if chars[idx] == ")" {
                if depth == 0 { return idx }
                depth -= 1
            }
            idx += 1
        }
        return nil
    }
    #endif
}

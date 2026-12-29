import Foundation
import XCTest
@testable import PersonalAgentMarkdown

/// 21 CommonMark / GFM parsing & link-safety tests ported from BridgeChat v0.5.0 (`codex/bridgechat-markdown`)
/// verifying `MarkdownDocument` block AST, alignments, ragged tables, task lists, URL allowlist, image fallback, and depth cap.
final class MarkdownDocumentTests: XCTestCase {

    func test01EmptyAndWhitespaceOnlyProduceEmptyBlocks() {
        XCTAssertTrue(MarkdownDocument.parse("").isEmpty)
        XCTAssertTrue(MarkdownDocument.parse("   \n\t\n  ").isEmpty)
    }

    func test02PlainParagraphPreservesText() {
        let blocks = MarkdownDocument.parse("你好，这是普通文本段落。")
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].kind, .paragraph)
        XCTAssertEqual(blocks[0].plainText, "你好，这是普通文本段落。")
    }

    func test03HeadingsLevelsOneThroughSix() {
        let md = "# H1\n## H2\n### H3\n#### H4\n##### H5\n###### H6"
        let blocks = MarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 6)
        for level in 1...6 {
            XCTAssertEqual(blocks[level - 1].kind, .heading(level))
            XCTAssertEqual(blocks[level - 1].plainText, "H\(level)")
        }
    }

    func test04FencedCodeBlockWithLanguage() {
        let md = """
        ```swift
        let x = 42
        print(x)
        ```
        """
        let blocks = MarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].kind, .code("swift"))
        XCTAssertEqual(blocks[0].plainText, "let x = 42\nprint(x)")
    }

    func test05FencedCodeBlockWithoutLanguageAndTildeFence() {
        let md = """
        ~~~
        echo ok
        ~~~
        """
        let blocks = MarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].kind, .code(nil))
        XCTAssertEqual(blocks[0].plainText, "echo ok")
    }

    func test06BlockquoteContainsParagraphChild() {
        let blocks = MarkdownDocument.parse("> 引用内容第一行\n> 引用内容第二行")
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].kind, .quote)
        XCTAssertTrue(blocks[0].plainText.contains("引用内容第一行"))
    }

    func test07UnorderedListItems() {
        let blocks = MarkdownDocument.parse("- 苹果\n- 香蕉\n- 橙子")
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].kind, .unorderedList)
        XCTAssertEqual(blocks[0].children.count, 3)
        XCTAssertEqual(blocks[0].children[0].plainText, "苹果")
        XCTAssertEqual(blocks[0].children[2].plainText, "橙子")
    }

    func test08OrderedListPreservesOrdinals() {
        let blocks = MarkdownDocument.parse("1. 第一步\n2. 第二步\n3. 第三步")
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].kind, .orderedList)
        XCTAssertEqual(blocks[0].children.count, 3)
        XCTAssertEqual(blocks[0].children[0].kind, .item(1, checked: nil))
        XCTAssertEqual(blocks[0].children[2].kind, .item(3, checked: nil))
    }

    func test09TaskListCheckedAndUncheckedStates() {
        let blocks = MarkdownDocument.parse("- [x] 带雨伞\n- [ ] 带充电宝\n- [X] 核对会议室")
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].kind, .unorderedList)
        XCTAssertEqual(blocks[0].children.count, 3)
        XCTAssertEqual(blocks[0].children[0].kind, .item(1, checked: true))
        XCTAssertEqual(blocks[0].children[0].plainText, "带雨伞")
        XCTAssertEqual(blocks[0].children[1].kind, .item(2, checked: false))
        XCTAssertEqual(blocks[0].children[1].plainText, "带充电宝")
        XCTAssertEqual(blocks[0].children[2].kind, .item(3, checked: true))
    }

    func test10ThematicBreaks() {
        let blocks = MarkdownDocument.parse("上一段\n\n---\n\n下一段")
        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(blocks[0].kind, .paragraph)
        XCTAssertEqual(blocks[1].kind, .rule)
        XCTAssertEqual(blocks[2].kind, .paragraph)
    }

    func test11GFMTableWithAlignments() {
        let md = """
        | 能力 | 状态 | 耗时 |
        | :--- | :---: | ---: |
        | device.info | verified | 36ms |
        | settings.set | partial | 120ms |
        """
        let blocks = MarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].kind, .table([.leading, .center, .trailing]))
        XCTAssertEqual(blocks[0].children.count, 3) // 1 header + 2 body rows
        XCTAssertEqual(blocks[0].children[0].kind, .row(header: true))
        XCTAssertEqual(blocks[0].children[1].kind, .row(header: false))
        XCTAssertEqual(blocks[0].children[1].children[0].plainText, "device.info")
        XCTAssertEqual(blocks[0].children[1].children[2].plainText, "36ms")
    }

    func test12GFMRaggedTablePadsMissingCells() {
        let md = """
        | A | B | C |
        | --- | --- | --- |
        | onlyA |
        """
        let blocks = MarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 1)
        guard case .table(let cols) = blocks[0].kind else { XCTFail("Expected table"); return }
        XCTAssertEqual(cols.count, 3)
        let dataRow = blocks[0].children[1]
        XCTAssertEqual(dataRow.children.count, 3)
        XCTAssertEqual(dataRow.children[0].plainText, "onlyA")
        XCTAssertEqual(dataRow.children[1].plainText, "")
        XCTAssertEqual(dataRow.children[2].plainText, "")
    }

    func test13AllowedURLAllowsOnlyHTTPAndHTTPSWithHost() {
        XCTAssertTrue(MarkdownDocument.allowedURL(URL(string: "https://example.com/path")!))
        XCTAssertTrue(MarkdownDocument.allowedURL(URL(string: "http://localhost:8080/ok")!))
        XCTAssertFalse(MarkdownDocument.allowedURL(URL(string: "javascript:alert(1)")!))
        XCTAssertFalse(MarkdownDocument.allowedURL(URL(string: "file:///etc/passwd")!))
        XCTAssertFalse(MarkdownDocument.allowedURL(URL(string: "tel:10086")!))
        XCTAssertFalse(MarkdownDocument.allowedURL(URL(string: "shortcuts://run-shortcut?name=evil")!))
        XCTAssertFalse(MarkdownDocument.allowedURL(URL(string: "data:text/html,<script>")!))
    }

    func test14ValidHTTPSLinkPreservedOnAttributedRun() {
        let blocks = MarkdownDocument.parse("查看 [文档](https://example.com/docs)")
        XCTAssertEqual(blocks.count, 1)
        let links = blocks[0].content.runs.compactMap(\.link)
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links.first?.absoluteString, "https://example.com/docs")
    }

    func test15DangerousLinkSchemesStrippedFromAttributedRun() {
        let blocks = MarkdownDocument.parse("点我 [XSS](javascript:alert(1)) 和 [本地](file:///etc/passwd)")
        XCTAssertEqual(blocks.count, 1)
        let links = blocks[0].content.runs.compactMap(\.link)
        XCTAssertTrue(links.isEmpty, "Disallowed link schemes MUST be stripped: \(links)")
        XCTAssertTrue(blocks[0].plainText.contains("XSS"))
    }

    func test16ImageMarkdownConvertsToSafeTextLinkWithPrefix() {
        let blocks = MarkdownDocument.parse("![架构图](https://example.com/arch.png)")
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].plainText, "图片：架构图")
        let links = blocks[0].content.runs.compactMap(\.link)
        XCTAssertEqual(links.first?.absoluteString, "https://example.com/arch.png")
    }

    func test17ImageWithDangerousSchemeStripsLink() {
        let blocks = MarkdownDocument.parse("![恶意图](javascript:evil())")
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].plainText, "图片：恶意图")
        XCTAssertTrue(blocks[0].content.runs.compactMap(\.link).isEmpty)
    }

    func test18ImageWithoutAltUsesDefaultLabel() {
        let blocks = MarkdownDocument.parse("![](https://example.com/a.png)")
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].plainText, "图片")
    }

    func test19InlineCodeAndBoldTextPreserved() {
        let blocks = MarkdownDocument.parse("请运行 **安全检查** 命令 `iosctl probe`。")
        XCTAssertEqual(blocks.count, 1)
        XCTAssertTrue(blocks[0].plainText.contains("安全检查"))
        XCTAssertTrue(blocks[0].plainText.contains("iosctl probe"))
    }

    func test20DeepNestedQuotesCappedAt24LevelsWithoutStackOverflow() {
        let deepQuote = String(repeating: "> ", count: 40) + "深层嵌套内容"
        let blocks = MarkdownDocument.parse(deepQuote)
        XCTAssertFalse(blocks.isEmpty)
        func maxDepth(_ block: MarkdownBlock) -> Int {
            if block.children.isEmpty { return 1 }
            return 1 + (block.children.map(maxDepth).max() ?? 0)
        }
        let depth = blocks.map(maxDepth).max() ?? 0
        XCTAssertLessThanOrEqual(depth, MarkdownDocument.maxNestingDepth + 1)
        XCTAssertTrue(blocks[0].plainText.contains("深层嵌套内容"))
    }

    func test21MixedRichAssistantReplyProducesOrderedBlockAST() {
        let md = """
        ## 明天出门建议

        - [x] 已核验 09:30 产品评审会
        - [ ] 携带雨伞

        | 项目 | 状态 |
        | --- | --- |
        | 日历 | verified |
        | 天气 | verified |

        ---

        ```json
        {"status":"verified"}
        ```
        """
        let blocks = MarkdownDocument.parse(md)
        XCTAssertEqual(blocks.count, 5)
        XCTAssertEqual(blocks[0].kind, .heading(2))
        XCTAssertEqual(blocks[1].kind, .unorderedList)
        XCTAssertEqual(blocks[2].kind, .table([.leading, .leading]))
        XCTAssertEqual(blocks[3].kind, .rule)
        XCTAssertEqual(blocks[4].kind, .code("json"))
    }
}

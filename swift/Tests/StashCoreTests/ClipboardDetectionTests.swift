import Foundation
import XCTest
import StashCore

final class ClipboardDetectionTests: XCTestCase {
    func testDistinctOverlappingAndMultilineIndicators() {
        let examples: [(String, ContentType)] = [
            ("return the form and return a copy", .text),
            ("import const from pkg", .code),
            ("import\nfrom warehouse", .text),
            ("if (ready)\n{\n}", .code),
            ("{\n}", .json),
            ("only a brace\n}\n", .text),
            ("计数😀; {x}", .code),
            ("README: 这是复制的普通文字。", .text)
        ]
        for (text, expected) in examples {
            XCTAssertEqual(ContentDetector.detect(text).type, expected, text)
        }
    }

    func testDetectorCorpusLatency() {
        let paragraph = "会议记录：产品团队将在周三提供下一轮设计，随后安排体验评审。\n"
        let prose = String(repeating: paragraph, count: 256)
        let source = String(repeating: "function render(value) { return value + 1; }\n", count: 400)
        let corpus: [(String, ContentType)] = [
            (prose, .text), (source, .code), ("https://example.com/notes", .url),
            (#"{"first":"目录","second":12}"#, .json), ("~/Documents/Notes", .filePath)
        ]
        for (text, expected) in corpus {
            XCTAssertEqual(ContentDetector.detect(text).type, expected)
        }
        var samples: [Double] = []
        for _ in 0..<21 {
            let start = DispatchTime.now().uptimeNanoseconds
            let results = corpus.map { ContentDetector.detect($0.0).type }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            samples.append(Double(elapsed) / 1_000_000)
            XCTAssertEqual(results, corpus.map { $0.1 })
        }
        samples.sort()
        print(String(format: "Clipboard detector (5-item corpus, 21 warm samples) p50 %.3f ms, p95 %.3f ms",
                     samples[10], samples[19]))
    }
}

import Foundation
import IOKit.pwr_mgt
import XCTest

@testable import KindleExportKit

/// Capturing a book that is already on disk, and reading it in its own
/// language.
final class RecaptureTests: XCTestCase {
  let asin = "B000TEST01"

  /// A capture that writes `pages` screens and says how it ended.
  static func write(
    _ store: BookStore, id: String, pages: Int, complete: Bool, total: Int = 10,
    language: String = "en", text: (Int) -> String = { "Words on page \($0)" }
  ) throws {
    try FileManager.default.createDirectory(at: store.pagesDir, withIntermediateDirectories: true)
    var entries: [[String: Any]] = []
    for index in 0..<pages {
      let name = "\(index).png"
      try PipelineFixtures.renderPage(
        [text(index + 1)], to: store.pagesDir.appendingPathComponent(name),
        size: CGSize(width: 900, height: 300))
      entries.append(["index": index, "page": index + 1, "screenshot": "pages/\(name)"])
    }
    try store.writeMetadata(
      JSONSerialization.data(withJSONObject: [
        "meta": ["asin": store.asin, "authorList": ["Doe"], "title": "Book", "language": language],
        "nav": ["totalNumPages": total, "totalNumContentPages": total],
        "captureId": id,
        "capture": [
          "complete": complete, "reason": complete ? "end-of-book" : "navigation-failed",
          "lastPage": pages, "totalContentPages": total,
        ] as [String: Any],
        "toc": [["label": "Start", "positionId": 0, "page": 1, "depth": 0]],
        "pages": entries,
      ] as [String: Any]))
  }

  private func recognizer(_ text: String) -> ScriptedRecognizer {
    ScriptedRecognizer { name, _ in
      [OcrLine(text: "\(text) \(name)", left: 0, top: 0, width: 100, height: 20)]
    }
  }

  private func leftovers(_ store: BookStore) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: store.bookDir.path)) ?? [])
      .filter { $0.hasPrefix(".") }
  }

  /// Export `old`, then capture again with `capture`.
  private func recapture(
    old: (pages: Int, complete: Bool), capture: @escaping BookPipeline.Capture,
    log: EventLog = EventLog()
  ) async throws -> (store: BookStore, markdown: () throws -> String, result: Result<BookResult, Error>) {
    _ = try PipelineFixtures.core()
    let outDir = try PipelineFixtures.tempDir("recapture")
    addTeardownBlock { try? FileManager.default.removeItem(at: outDir) }
    let store = BookStore(outDir: outDir, asin: asin)
    try Self.write(store, id: "old", pages: old.pages, complete: old.complete)
    _ = try await BookPipeline(outDir: outDir, recognizer: recognizer("old")).process(asin: asin)

    let pipeline = BookPipeline(outDir: outDir, capture: capture, recognizer: recognizer("new"))
    let result: Result<BookResult, Error>
    do {
      result = .success(
        try await pipeline.process(
          asin: asin, options: .init(forceCapture: true), emit: { log.append($0) }))
    } catch { result = .failure(error) }
    XCTAssertEqual(leftovers(store), [])
    return (
      store, { try String(contentsOf: store.bookDir.appendingPathComponent("book.md"), encoding: .utf8) },
      result
    )
  }

  func testAShorterCaptureDoesNotReplaceALongerOne() async throws {
    let log = EventLog()
    let run = try await recapture(
      old: (8, false),
      capture: { _, store in try Self.write(store, id: "new", pages: 3, complete: false) }, log: log)
    XCTAssertEqual(run.store.readMetadata()?.captureId, "old")
    let text = try run.markdown()
    XCTAssertTrue(text.contains("old 7.png"), text)
    XCTAssertTrue(
      log.events.contains {
        if case .warn(let m) = $0 { return m.contains("kept the earlier copy") }
        return false
      })
    XCTAssertTrue(try run.result.get().fellShort())
  }

  func testAFinishedCopySurvivesAnUnfinishedCapture() async throws {
    let run = try await recapture(
      old: (5, true),
      capture: { _, store in try Self.write(store, id: "new", pages: 9, complete: false) })
    XCTAssertEqual(run.store.readMetadata()?.captureId, "old")
    XCTAssertFalse(try run.result.get().fellShort())
  }

  func testACaptureThatGetsFurtherReplacesTheOldOne() async throws {
    let run = try await recapture(
      old: (3, false),
      capture: { _, store in try Self.write(store, id: "new", pages: 8, complete: false) })
    XCTAssertEqual(run.store.readMetadata()?.captureId, "new")
    let text = try run.markdown()
    XCTAssertTrue(text.contains("new 7.png"), text)
    XCTAssertFalse(text.contains("old "), text)
  }

  func testAFailedOrCancelledCaptureLeavesTheBookAlone() async throws {
    let failed = try await recapture(
      old: (5, false),
      capture: { _, store in
        try Self.write(store, id: "new", pages: 2, complete: false)
        throw CaptureEngine.CaptureError.failed("the reader broke")
      })
    XCTAssertThrowsError(try failed.result.get())
    XCTAssertEqual(failed.store.readMetadata()?.captureId, "old")
    XCTAssertEqual(failed.store.readContent()?.chunks.count, 5)

    let cancelled = try await recapture(
      old: (2, false),
      capture: { _, store in
        try Self.write(store, id: "new", pages: 5, complete: false)
        throw CancellationError()
      })
    XCTAssertThrowsError(try cancelled.result.get())
    XCTAssertEqual(cancelled.store.readMetadata()?.captureId, "old")
  }

  func testAFailedCaptureThatGotFurtherIsKept() async throws {
    let run = try await recapture(
      old: (2, false),
      capture: { _, store in
        try Self.write(store, id: "new", pages: 5, complete: false)
        throw CaptureEngine.CaptureError.failed("the reader broke")
      })
    XCTAssertThrowsError(try run.result.get())
    XCTAssertEqual(run.store.readMetadata()?.captureId, "new")
    XCTAssertEqual(run.store.readMetadata()?.pages.count, 5)
  }

  func testProgressCountsTheNewCaptureOnly() async throws {
    let log = EventLog()
    _ = try await recapture(
      old: (8, true),
      capture: { _, store in
        try await Task.sleep(nanoseconds: 2_500_000_000)
        try Self.write(store, id: "new", pages: 2, complete: false)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        try Self.write(store, id: "new", pages: 10, complete: true)
      }, log: log)
    XCTAssertEqual(
      log.events.filter { if case .captureProgress = $0 { return true } else { return false } }.first,
      .captureProgress(captured: 2, page: 2, total: 10))
  }

  func testTheMacStaysAwakeWhileCapturing() async throws {
    let held = EventLog()
    _ = try await recapture(
      old: (1, false),
      capture: { _, store in
        for type in Self.sleepAssertions() { held.append(.info(type)) }
        try Self.write(store, id: "new", pages: 10, complete: true)
      })
    XCTAssertTrue(held.events.contains(.info(kIOPMAssertPreventUserIdleSystemSleep)), "\(held.events)")
    XCTAssertTrue(held.events.contains(.info(kIOPMAssertPreventUserIdleDisplaySleep)), "\(held.events)")
    XCTAssertFalse(Self.sleepAssertions().contains(kIOPMAssertPreventUserIdleDisplaySleep), "let go of")
  }

  /// What this process is holding off right now, as macOS sees it.
  private static func sleepAssertions() -> [String] {
    var unmanaged: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
      let all = unmanaged?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
    else { return [] }
    return (all[NSNumber(value: getpid())] ?? []).compactMap {
      $0[kIOPMAssertionTypeKey] as? String
    }
  }

  // MARK: languages

  func testAJapaneseBookIsReadInJapanese() async throws {
    _ = try PipelineFixtures.core()
    let outDir = try PipelineFixtures.tempDir("japanese")
    addTeardownBlock { try? FileManager.default.removeItem(at: outDir) }
    let store = BookStore(outDir: outDir, asin: asin)
    try Self.write(store, id: "ja", pages: 3, complete: true, language: "ja") { _ in
      "吾輩は猫である。名前はまだ無い。"
    }
    let result = try await BookPipeline(outDir: outDir).process(asin: asin)
    XCTAssertFalse(result.fellShort())
    for chunk in try XCTUnwrap(store.readContent()).chunks {
      XCTAssertTrue(chunk.text?.contains("猫である") == true, "\(chunk)")
    }
  }

  func testABookThatReadsAsBlankIsNotFinishedAndCanBeRetried() async throws {
    _ = try PipelineFixtures.core()
    let outDir = try PipelineFixtures.tempDir("blank")
    addTeardownBlock { try? FileManager.default.removeItem(at: outDir) }
    let store = BookStore(outDir: outDir, asin: asin)
    try Self.write(store, id: "one", pages: 4, complete: true)
    // Only the title page reads.
    let blank = ScriptedRecognizer { name, _ in
      name == "0.png" ? [OcrLine(text: "Title", left: 0, top: 0, width: 100, height: 20)] : []
    }
    let result = try await BookPipeline(outDir: outDir, recognizer: blank).process(asin: asin)
    XCTAssertTrue(result.fellShort())
    XCTAssertEqual(result.completeness.missingPages.count, 3)
    XCTAssertEqual(result.completeness.remedy, "transcribe-again")
    XCTAssertTrue(FileManager.default.fileExists(atPath: store.pagesDir.path), "images kept")

    // Trying again reads the same images, and then the book is whole.
    let again = try await BookPipeline(outDir: outDir, recognizer: recognizer("now"))
      .process(asin: asin)
    XCTAssertFalse(again.fellShort())
  }

  func testABookWithNoTextAtAllSaysSoAndKeepsItsPages() async throws {
    _ = try PipelineFixtures.core()
    let outDir = try PipelineFixtures.tempDir("no-text")
    addTeardownBlock { try? FileManager.default.removeItem(at: outDir) }
    let store = BookStore(outDir: outDir, asin: asin)
    try Self.write(store, id: "one", pages: 2, complete: true)
    do {
      _ = try await BookPipeline(outDir: outDir, recognizer: ScriptedRecognizer { _, _ in [] })
        .process(asin: asin)
      XCTFail("expected an error")
    } catch { XCTAssertEqual(error as? BookPipeline.PipelineError, .nothingReadable) }
    XCTAssertTrue(FileManager.default.fileExists(atPath: store.pagesDir.path))
  }

  /// Books exported blank by an earlier version have lost their images: trying
  /// again has to capture them afresh.
  func testAnUnreadBookWithoutImagesIsCapturedAgain() async throws {
    let core = try PipelineFixtures.core()
    let outDir = try PipelineFixtures.tempDir("blank-old")
    addTeardownBlock { try? FileManager.default.removeItem(at: outDir) }
    let store = BookStore(outDir: outDir, asin: asin)
    try Self.write(store, id: "old", pages: 4, complete: true)
    try store.writeContent(
      ContentStore(
        captureId: "old",
        chunks: (0..<4).map {
          ContentChunk(index: $0, page: $0 + 1, text: "", screenshot: "pages/\($0).png")
        }))
    try store.cleanPageImages()
    XCTAssertFalse(
      try core.bookCompleteness(metadata: store.readMetadata(), content: store.readContent()).complete)

    let result = try await BookPipeline(
      outDir: outDir,
      capture: { _, store in try Self.write(store, id: "new", pages: 4, complete: true) },
      recognizer: recognizer("new")
    ).process(asin: asin)
    XCTAssertFalse(result.fellShort())
    XCTAssertEqual(store.readMetadata()?.captureId, "new")
  }

  func testChoosesVisionLanguages() {
    let supported = ["en-US", "es-ES", "pt-BR", "zh-Hans", "zh-Hant", "ja-JP"]
    func choose(_ language: String?) -> RecognitionLanguages.Choice {
      RecognitionLanguages.choose(for: language, supported: supported)
    }
    for language in [nil, "", "en", "en_US", "en-GB", "fi"] {
      XCTAssertEqual(choose(language), .visionDefault, language ?? "nil")
    }
    XCTAssertEqual(choose("ja"), .languages(["ja-JP", "en-US"]))
    XCTAssertEqual(choose("pt_PT"), .languages(["pt-BR", "en-US"]))
    XCTAssertEqual(choose("es-MX"), .languages(["es-ES", "en-US"]))
    XCTAssertEqual(choose("zh"), .languages(["zh-Hans", "zh-Hant", "en-US"]))
    XCTAssertEqual(choose("zh-TW"), .languages(["zh-Hant", "zh-Hans", "en-US"]))
    XCTAssertEqual(choose("el"), .unsupported(name: "Greek"))
  }
}

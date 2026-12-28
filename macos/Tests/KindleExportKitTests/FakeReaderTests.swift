import AppKit
import WebKit
import XCTest

@testable import KindleExportKit

/// A stand-in for the Kindle Cloud Reader: a page with the elements the
/// capture looks for, served under the reader's address without touching the
/// network. Everything on this side of it — the web view, the hooks, the
/// synthesized key presses, the capture loop — is the real thing.
@MainActor
final class FakeReader {
  /// What goes wrong, as JavaScript run for every load. `load` counts loads
  /// from 1; `turnDelay(from)` is how long the turn away from a screen takes;
  /// `imageLost(screen)` renders a screen without its image bytes arriving.
  var faults = ""
  /// Loads that find no connection, and loads sent to Amazon's sign-in.
  var offlineLoads: Set<Int> = []
  var signInLoads: Set<Int> = []
  private(set) var loads = 0
  private(set) var signInsAsked = 0
  let session = ReaderSession()
  let outDir: URL
  let screens: Int
  static let asin = "B00FAKE"

  init(screens: Int = 6) throws {
    self.screens = screens
    outDir = try PipelineFixtures.tempDir("fake-reader")
    session.startLoading = { [weak self] webView, url in self?.serve(webView, url) }
    session.hostInBackground()
  }

  private func serve(_ webView: WKWebView, _ url: URL) {
    loads += 1
    if offlineLoads.contains(loads) {
      webView.load(URLRequest(url: URL(string: "https://127.0.0.1:48123/")!))
      return
    }
    if signInLoads.contains(loads) {
      webView.loadHTMLString(
        "<p>Sign in</p>", baseURL: URL(string: "https://www.amazon.com/ap/signin"))
      return
    }
    webView.loadHTMLString(html, baseURL: url)
    let units = (1...screens).map { #"{"startPosition":\#($0 * 10),"page":\#($0),"label":"\#($0)"}"# }
    let tar = TarBuilder.archive([
      .file("location_map.json", Data(#"{"locations":[],"navigationUnit":[\#(units.joined(separator: ","))]}"#.utf8)),
      .file(
        "metadata.json",
        Data(
          #"{"firstPositionId":10,"lastPositionId":\#(screens * 10),"bookTitle":"Fake","authors":["Doe, Jane"],"lang":"en"}"#
            .utf8)),
      .file("toc.json", Data(#"[{"label":"Start","tocPositionId":10}]"#.utf8)),
    ])
    session.handleNetwork(
      url: "https://read.amazon.com/renderer/render?asin=\(Self.asin)", status: 200, body: tar)
  }

  func capture() async throws -> (state: CaptureState, metadata: BookMetadataFile, log: [String]) {
    let engine = CaptureEngine(
      session: session, options: .init(asin: Self.asin, outDir: outDir), core: try JSCore())
    var log: [String] = []
    engine.onEvent = { if case .message(let message) = $0 { log.append(message) } }
    // The person closes the sign-in page every time.
    engine.signInHandler = { [weak self] _ in
      self?.signInsAsked += 1
      throw CaptureEngine.CaptureError.needsSignIn
    }
    let state = try await engine.run()
    let store = BookStore(outDir: outDir, asin: Self.asin)
    return (state, try XCTUnwrap(store.readMetadata()), log)
  }

  func close() { session.hostWindow.orderOut(nil) }

  /// One screen per book page; the number is drawn as that many bars, so every
  /// screen's pixels differ and a reload renders the same ones again.
  private var html: String {
    #"""
    <!DOCTYPE html><meta charset="utf-8">
    <style>
      body { margin: 0; font: 14px sans-serif }
      img { width: 200px; height: 200px; display: block }
      .chev { position: absolute; top: 300px; width: 40px; height: 40px; background: #ccc }
      .kr-chevron-container-left { left: 0 } .kr-chevron-container-right { right: 0 }
      [hidden] { display: none !important }
    </style>
    <div id="reader-header" class="top-chrome">
      <ion-button id="menu" aria-label="Reader menu" style="display:inline-block">Menu</ion-button>
      <button id="settings" aria-label="Reader settings">Aa</button>
      <span id="AmazonEmber">Amazon Ember</span>
      <span role="radiogroup" aria-label="Number of columns"><span>Single Column</span></span>
    </div>
    <ion-item id="goto" role="listitem" style="display:block" hidden>Go to Page</ion-item>
    <ion-modal id="modal" class="go-to-modal show-modal" style="display:block" hidden>
      <input id="number" placeholder="page number">
      <ion-button id="go" item-i-d="go-to-modal-go-button" style="display:inline-block">Go</ion-button>
    </ion-modal>
    <div id="kr-renderer"><div class="kg-full-page-img"><img id="page"></div></div>
    <div id="left" class="chev kr-chevron-container-left"></div>
    <div id="right" class="chev kr-chevron-container-right"></div>
    <ion-footer style="position:absolute;bottom:0"><ion-title id="footer"></ion-title></ion-footer>
    <script>
      const load = \#(loads), total = \#(screens);
      let turnDelay = () => 0, imageLost = () => false;
      \#(faults)
      let screen = 1;
      const $ = (id) => document.getElementById(id);
      const draw = () => {
        const canvas = document.createElement('canvas');
        canvas.width = canvas.height = 200;
        const g = canvas.getContext('2d');
        g.fillStyle = '#fff'; g.fillRect(0, 0, 200, 200);
        g.fillStyle = '#000';
        for (let i = 0; i < screen; i++) g.fillRect(10, 10 + i * 12, 150, 6);
        const shown = screen;
        canvas.toBlob((blob) => {
          // A type the hook ignores: the image shows, its bytes never arrive.
          const lost = imageLost(shown);
          $('page').setAttribute('src', URL.createObjectURL(lost ? new Blob([blob]) : blob));
          $('footer').textContent = 'Page ' + shown + ' of ' + total;
          $('left').hidden = shown === 1;
          $('right').hidden = shown === total;
        }, 'image/png');
      };
      const turn = (by) => {
        const go = () => {
          const next = Math.min(total, Math.max(1, screen + by));
          if (next !== screen) { screen = next; draw(); }
        };
        const delay = by > 0 ? turnDelay(screen) : 0;
        delay ? setTimeout(go, delay) : go();
      };
      addEventListener('keydown', (e) => {
        if (/INPUT/.test(document.activeElement.tagName)) return;
        if (e.key === 'ArrowRight') turn(1);
        if (e.key === 'ArrowLeft') turn(-1);
      });
      $('right').onclick = () => turn(1);
      $('left').onclick = () => turn(-1);
      $('menu').onclick = () => { $('goto').hidden = false; };
      $('goto').onclick = () => { $('goto').hidden = true; $('modal').hidden = false; };
      $('go').onclick = () => {
        $('modal').hidden = true;
        screen = Number($('number').value) || 1;
        draw();
      };
      draw();
    </script>
    """#
  }
}

@MainActor
final class FakeReaderTests: XCTestCase {
  private func makeReader(faults: String = "") throws -> FakeReader {
    guard JSCore.locateScript() != nil else {
      throw XCTSkip("dist-core/kindle-core.js not built — run `pnpm build:core`")
    }
    let reader = try FakeReader()
    reader.faults = faults
    addTeardownBlock { @MainActor in
      reader.close()
      try? FileManager.default.removeItem(at: reader.outDir)
    }
    return reader
  }

  /// One test for all of them, side by side: each waits out the reader's own
  /// ten-second timeouts.
  func testCapturesEveryScreenWhateverTheReaderDoes() async throws {
    let healthy = try makeReader()
    // Lands just after the capture has given up waiting for it, and the
    // next-page button comes back with it.
    let slow = try makeReader(faults: """
      let once = false;
      turnDelay = (from) => {
        if (from !== 3 || once) return 0;
        once = true;
        $('right').hidden = true;
        return 11000;
      };
      """)
    // So slow that a second turn is sent, and then both land at once.
    let twice = try makeReader(faults: """
      let sent = 0;
      turnDelay = (from) => {
        if (from !== 3 || load !== 1 || sent === 2) return 0;
        if (++sent === 1) return 1e8;
        setTimeout(() => turn(1), 1020);
        return 1000;
      };
      """)
    let lost = try makeReader(faults: "imageLost = (screen) => screen === 4 && load === 1;")
    // The same, with the connection down for the first go at reloading.
    let offline = try makeReader(faults: "imageLost = (screen) => screen === 4 && load === 1;")
    offline.offlineLoads = [2]
    let signedOut = try makeReader(faults: "imageLost = (screen) => screen === 4 && load === 1;")
    signedOut.signInLoads = [2, 3, 4]
    let gone = try makeReader(faults: "imageLost = (screen) => screen === 4;")

    async let healthyRun = healthy.capture()
    async let slowRun = slow.capture()
    async let twiceRun = twice.capture()
    async let lostRun = lost.capture()
    async let goneRun = gone.capture()
    async let offlineRun = offline.capture()
    async let signedOutRun = signedOut.capture()

    let every = Array(1...6)
    for (name, run) in [
      ("healthy", try await healthyRun), ("slow", try await slowRun),
      ("twice", try await twiceRun), ("lost", try await lostRun),
      ("offline", try await offlineRun),
    ] {
      let story = run.log.joined(separator: "\n")
      XCTAssertEqual(run.metadata.pages.map(\.page), every, "\(name):\n\(story)")
      XCTAssertTrue(run.state.complete, "\(name):\n\(story)")
    }
    XCTAssertEqual(healthy.loads, 1)
    XCTAssertEqual(slow.loads, 1, "a late turn needs no reload")
    let twiceState = try await twiceRun.state
    XCTAssertEqual(twiceState.recoveries?.map(\.reason), ["navigation-failed"])
    let lostState = try await lostRun.state
    XCTAssertEqual(lostState.recoveries?.map(\.reason), ["no-page-image"])

    let offlineState = try await offlineRun.state
    XCTAssertEqual(offlineState.recoveries?.count, 1, "waiting for a connection is one recovery")

    do {
      _ = try await signedOutRun
      XCTFail("expected needsSignIn")
    } catch CaptureEngine.CaptureError.needsSignIn {}
    XCTAssertEqual(signedOut.signInsAsked, 1, "a declined sign-in is not asked for again")

    // An image that never comes still ends the capture, but in order: marked
    // incomplete, with what came before it kept.
    let end = try await goneRun
    XCTAssertFalse(end.state.complete)
    XCTAssertEqual(end.state.reason, "no-page-image")
    XCTAssertEqual(end.metadata.pages.map(\.page), [1, 2, 3])
  }
}

import Testing
import Foundation
@testable import MultiSessionAIManager

@MainActor
final class TestTerminalFrameClock: TerminalFrameClock {
    private var action: (@MainActor () -> Void)?
    var onStop: (() -> Void)?

    private(set) var isRunning = false
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func start(_ action: @escaping @MainActor () -> Void) {
        guard !isRunning else { return }
        self.action = action
        isRunning = true
        startCount += 1
    }

    func stop() {
        guard isRunning else { return }
        action = nil
        isRunning = false
        stopCount += 1
        onStop?()
    }

    func fire() {
        action?()
    }
}

@MainActor
@Suite struct TerminalEmulatorTests {

    @Test func newlyCreatedTerminalIsIdle() {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)

        #expect(!clock.isRunning)
        #expect(!e.isRenderLoopRunning)
        #expect(clock.startCount == 0)
        #expect(e.coreCursorColumn == 0)
        #expect(e.lines.isEmpty)
        #expect(e.renderGeneration == 0)
    }

    @Test func multipleOwnersKeepRenderingUntilTheLastActiveOwnerLeaves() {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        let ownerA = TerminalVisibilityOwner()
        let ownerB = TerminalVisibilityOwner()

        #expect(!e.setVisibility(true, for: ownerA))
        #expect(!e.setVisibility(true, for: ownerB))
        #expect(!e.setVisibility(false, for: ownerA))
        #expect(e.isVisible)
        #expect(!e.removeVisibilityOwner(ownerA))
        #expect(e.isVisible)

        #expect(e.setVisibility(false, for: ownerB))
        #expect(!e.isVisible)
        #expect(clock.startCount == 0)

        #expect(e.setVisibility(true, for: ownerB))
        #expect(e.isVisible)
        #expect(clock.startCount == 1)
        #expect(clock.isRunning)

        clock.fire()

        #expect(e.renderGeneration == 1)
        #expect(!clock.isRunning)
        #expect(e.removeVisibilityOwner(ownerB))
        #expect(!e.isVisible)
    }

    @Test func replacementRegistersBeforeRemovalWithoutVisibilityChurn() {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(frameClock: clock)
        let oldOwner = TerminalVisibilityOwner()
        let newOwner = TerminalVisibilityOwner()

        #expect(!e.setVisibility(true, for: oldOwner))
        #expect(!e.setVisibility(true, for: newOwner))
        #expect(!e.removeVisibilityOwner(oldOwner))

        #expect(e.isVisible)
        #expect(clock.startCount == 0)
        #expect(clock.stopCount == 0)
    }

    @Test func negativeLocalHistoryLimitNormalizesToZero() {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(history: .local(limit: -1), frameClock: clock)

        #expect(e.history == .local(limit: 0))
        #expect(e.localScrollbackLimit == 0)
    }

    @Test func hostOwnedHistoryPublishesOnlyTheViewportAfterSustainedOutput() async {
        let rowCount = 5
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(
            cols: 20,
            rows: rowCount,
            history: .hostOwned,
            frameClock: clock
        )
        // RIS recreates SwiftTerm's normal buffer from options.scrollback. Its
        // options type cannot represent nil, so this also exercises the row-sized
        // ring after a remote reset has restored `some(0)` internally.
        let output = "\u{1b}c" + (0..<2_000).map { "line-\($0)\r\n" }.joined()

        e.feed(Data(output.utf8))
        await Task.yield()
        #expect(clock.startCount == 1)
        clock.fire()

        #expect(e.lines.count == rowCount)
        #expect(e.lines.map(\.plainText).joined(separator: "\n").contains("line-1999"))
        #expect(e.visibleText().contains("line-1999"))
    }

    @Test func hostOwnedRowsStayViewportRelativeAcrossAlternateScreenTransitions() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 30, rows: 5, history: .hostOwned, frameClock: clock)

        e.feed(Data("NORMAL-MARKER".utf8))
        await Task.yield()
        clock.fire()
        #expect(e.lines.contains { $0.plainText.contains("NORMAL-MARKER") })

        e.feed(Data("\u{1b}[?1049hALT-MARKER".utf8))
        await Task.yield()
        clock.fire()
        #expect(e.isAlternateScreen)
        #expect(e.lines.count == e.rows)
        #expect(e.lines.contains { $0.plainText.contains("ALT-MARKER") })

        e.feed(Data("\u{1b}[?1049l".utf8))
        await Task.yield()
        clock.fire()
        #expect(!e.isAlternateScreen)
        #expect(e.lines.count == e.rows)
        #expect(e.lines.contains { $0.plainText.contains("NORMAL-MARKER") })
    }

    @Test func burstFeedCoalescesIntoOneFrameAndPublishesRealTerminalState() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)

        e.feed(Data("a".utf8))
        e.feed(Data("b".utf8))
        e.feed(Data("c".utf8))

        #expect(e.coreCursorColumn == 0)
        #expect(e.lines.isEmpty)
        await Task.yield()
        #expect(clock.startCount == 1)
        #expect(clock.isRunning)

        clock.fire()

        #expect(e.coreCursorColumn == 3)
        #expect(e.visibleText() == "abc")
        #expect(!e.lines.isEmpty)
        #expect(e.renderGeneration == 1)
        #expect(!clock.isRunning)
        #expect(clock.stopCount == 1)
    }

    @Test func unchangedRowsRemainEqualAcrossADirtyRowUpdate() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        e.feed(Data("one\r\ntwo".utf8))
        await Task.yield()
        clock.fire()
        let before = e.lines

        e.feed(Data("!".utf8))
        await Task.yield()
        clock.fire()

        #expect(e.lines[0] == before[0])
        #expect(e.lines[1] != before[1])
    }

    @Test func cjkCellsKeepTheirAuthoritativeWidthWithoutAContinuationSpace() async throws {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 10, rows: 3, frameClock: clock)
        e.feed(Data("界x".utf8))
        await Task.yield()
        clock.fire()

        let row = try #require(e.lines.first)
        let columnsBeforeCursor = row.runs
            .prefix { !$0.isCursor }
            .reduce(0) { $0 + $1.columns }

        #expect(row.plainText == "界x")
        #expect(columnsBeforeCursor == 3)
        #expect(row.runs.reduce(0) { $0 + $1.columns } == e.cols)
    }

    @Test func supplementaryEmojiUsesSwiftTermsExtendedCharacterLookup() async throws {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 10, rows: 3, frameClock: clock)
        e.feed(Data("😀x".utf8))
        await Task.yield()
        clock.fire()

        let row = try #require(e.lines.first)
        let columnsBeforeCursor = row.runs
            .prefix { !$0.isCursor }
            .reduce(0) { $0 + $1.columns }

        #expect(row.plainText == "😀x")
        #expect(columnsBeforeCursor == 3)
        #expect(row.runs.reduce(0) { $0 + $1.columns } == e.cols)
    }

    @Test func plainTextPreservesWrittenTrailingSpacesButOmitsTerminalPadding() async throws {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 10, rows: 3, frameClock: clock)
        e.feed(Data("x ".utf8))
        await Task.yield()
        clock.fire()

        let row = try #require(e.lines.first)
        #expect(row.plainText == "x ")
    }

    @Test func appendDuringFrameRetirementRestartsAndDrainsTheNextFrame() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        e.feed(Data("first".utf8))
        await Task.yield()

        clock.onStop = {
            clock.onStop = nil
            e.feed(Data("second".utf8))
        }
        clock.fire()

        #expect(e.coreCursorColumn == 5)
        #expect(e.visibleText() == "first")
        #expect(!clock.isRunning)
        await Task.yield()
        #expect(clock.startCount == 2)
        #expect(clock.isRunning)

        clock.fire()
        #expect(e.coreCursorColumn == 11)
        #expect(e.visibleText() == "firstsecond")
        #expect(e.renderGeneration == 2)
        #expect(!clock.isRunning)
        #expect(clock.stopCount == 2)
    }

    // MARK: - Pictures

    /// A picture of about `bytes` bytes, sent as programs send one: in pieces of
    /// 4096, then placed.
    private static func picture(bytes: Int, id: Int = 7) -> String {
        var commands = ""
        var left = bytes
        var first = true
        while left > 0 {
            let piece = min(4096, left)
            left -= piece
            let control = (first ? "a=t,t=d,f=24,s=320,v=200,i=\(id),q=2," : "") + "m=\(left > 0 ? 1 : 0)"
            commands += "\u{1b}_G\(control);" + String(repeating: "A", count: piece) + "\u{1b}\\"
            first = false
        }
        return commands + "\u{1b}_Ga=p,i=\(id),p=1,c=35,r=10,q=2\u{1b}\\"
    }

    /// What a program that shows a page or a photo sends: far more than a thumbnail.
    private static let frame = picture(bytes: 256 * 1024)
    /// What Codex 0.172 sends once for a picture attached to its prompt, when the
    /// terminal has said it shows pictures: a thumbnail six cells wide.
    private static let thumbnail = "\u{1b}_Ga=T,t=d,f=100,c=6,r=3,q=2,i=49408,m=0,C=1;"
        + String(repeating: "A", count: 3517) + "\u{1b}\\"

    private func eventually(_ what: String, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition(), "timed out waiting for: \(what)")
    }

    @Test func aProgramAskingWhetherPicturesWorkGetsNoYesFromThisTerminal() {
        // The engine understands the kitty graphics protocol and answered "OK",
        // while the app shows no pictures at all. terminal-browser was told yes
        // and its user looked at an empty pane.
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        let pty = FakePTYChannel(command: "herdr", cols: 20, rows: 5, onOutput: { _ in }, onClose: {})
        e.pty = pty

        // The question every such program asks, followed by "who are you".
        e.feed(Data("\u{1b}_Gi=4207,a=q,t=d,f=24,s=1,v=1;AAAA\u{1b}\\\u{1b}[c".utf8))
        e.tick()

        let answer = String(decoding: pty.sent, as: UTF8.self)
        #expect(answer.contains("\u{1b}[?"), "It still says what kind of terminal it is")
        #expect(!answer.contains("_G"), "and nothing about pictures: \(answer.debugDescription)")
        #expect(!e.isRefusingPictures, "Asking is not drawing")
    }

    @Test func oneLargePictureIsAnnouncedToo() {
        // A photo shown once with an image viewer: nothing appears where it
        // should be, and the tab says why.
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        e.feed(Data(Self.picture(bytes: 100 * 1024).utf8))
        e.tick()
        #expect(e.isRefusingPictures)
    }

    @Test func picturesAreKeptFromTheScreenAndTheTabSaysTheyAreNotSupported() {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        e.setVisibility(true, for: TerminalVisibilityOwner())

        e.feed(Data("before\(Self.frame)after".utf8))
        e.tick()

        #expect(e.isRefusingPictures)
        #expect(e.lines.first?.plainText.hasPrefix("beforeafter") == true)
    }

    @Test func aThumbnailIsNotWorthANotice() {
        // On a host whose Herdr allows pictures, Codex draws a thumbnail of every
        // attached screenshot. The tab said "Pictures are not supported" and
        // advised quitting the program, each time a picture was uploaded.
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        e.setVisibility(true, for: TerminalVisibilityOwner())

        e.feed(Data("before\(Self.thumbnail)after".utf8))
        e.tick()

        #expect(!e.isRefusingPictures)
        // It is kept from the screen all the same.
        #expect(e.lines.first?.plainText.hasPrefix("beforeafter") == true)

        // Several pictures attached one after the other are still thumbnails.
        for _ in 0..<5 {
            e.feed(Data(Self.thumbnail.utf8))
            e.tick()
        }
        #expect(!e.isRefusingPictures)
    }

    @Test func picturesThatKeepComingAreAnnouncedHoweverSmallEachIs() {
        // A program that redraws a small picture over and over is a stream.
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        var fed = 0
        while !e.isRefusingPictures && fed < 200 {
            e.feed(Data(Self.thumbnail.utf8))
            e.tick()
            fed += 1
        }
        #expect(e.isRefusingPictures)
        // The allowance is counted in what arrives, not in pictures.
        #expect(fed == e.pictureQuietBytes / Self.thumbnail.utf8.count + 1, "announced after \(fed) thumbnails")
    }

    @Test func thumbnailsFarApartNeverAddUp() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        e.pictureQuietBytes = 5_000        // room for one thumbnail, not for two
        e.pictureWindow = .milliseconds(60)

        e.feed(Data(Self.thumbnail.utf8))
        e.tick()
        try? await Task.sleep(for: .milliseconds(150))
        e.feed(Data(Self.thumbnail.utf8))
        e.tick()
        #expect(!e.isRefusingPictures, "Two attachments a while apart are two thumbnails")

        // Two inside the window are more than the allowance.
        e.feed(Data(Self.thumbnail.utf8))
        e.tick()
        #expect(e.isRefusingPictures)
    }

    @Test func aStreamThatEndedDoesNotCountAgainstTheThumbnailThatFollows() async {
        // The notice leaves a few seconds after a stream ends. A screenshot
        // attached right then is still only a thumbnail.
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        e.pictureNoticeLinger = .milliseconds(60)
        #expect(e.pictureWindow > .seconds(1), "the count reaches back well past the linger")

        e.feed(Data(Self.frame.utf8))
        e.tick()
        #expect(e.isRefusingPictures)
        // While the notice is up, a thumbnail is part of what is being drawn.
        e.feed(Data(Self.thumbnail.utf8))
        e.tick()
        #expect(e.isRefusingPictures)

        await eventually("the notice to leave") { !e.isRefusingPictures }
        e.feed(Data(Self.thumbnail.utf8))
        e.tick()
        #expect(!e.isRefusingPictures)
    }

    @Test func theNoticeLeavesOnceThePicturesStop() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        e.pictureNoticeLinger = .milliseconds(60)

        e.feed(Data(Self.frame.utf8))
        e.tick()
        #expect(e.isRefusingPictures)

        await eventually("the notice to leave") { !e.isRefusingPictures }
    }

    @Test func aNoticeTheUserClosedStaysClosedForThatProgramAndReturnsForTheNext() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        e.pictureNoticeLinger = .milliseconds(80)
        e.feed(Data(Self.frame.utf8))
        e.tick()

        e.dismissPictureNotice()
        #expect(!e.isRefusingPictures)
        // The same program draws on: no need to say it again.
        e.feed(Data(Self.frame.utf8))
        e.tick()
        #expect(!e.isRefusingPictures)

        // It stops. Later another one starts.
        try? await Task.sleep(for: .milliseconds(250))
        e.feed(Data(Self.frame.utf8))
        e.tick()
        #expect(e.isRefusingPictures)
    }

    /// Herdr gives a session's one layout to the client that last attached, resized,
    /// typed or regained focus. Without focus reports a host open on two devices
    /// stayed laid out for the other one's grid: the text size in Settings was
    /// right and the screen was not.
    @Test func focusIsReportedWhenTheTerminalLeavesAndReturnsToViewOnceTheRemoteAsksForIt() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        let pty = FakePTYChannel(command: "herdr", cols: 20, rows: 5, onOutput: { _ in }, onClose: {})
        e.pty = pty
        let owner = TerminalVisibilityOwner()

        // A remote that has not asked (a plain shell) is sent nothing.
        e.setVisibility(false, for: owner)
        e.setVisibility(true, for: owner)
        #expect(pty.sent.isEmpty)

        // Herdr switches focus reports on when it attaches.
        e.feed(Data("\u{1b}[?1004h".utf8))
        await Task.yield()
        clock.fire()

        e.setVisibility(false, for: owner)   // tab left, or the app in the background
        #expect(pty.sent == Data("\u{1b}[O".utf8))
        e.setVisibility(true, for: owner)    // back in view: take the layout
        #expect(pty.sent == Data("\u{1b}[O\u{1b}[I".utf8))
    }

    /// A tap on Herdr's sidebar opens a space or a pane without claiming the
    /// layout, so the tap claims it: focus lost then regained, which is the
    /// transition Herdr acts on.
    @Test func aTapTakesTheLayoutBackAtMostOncePerInterval() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        let pty = FakePTYChannel(command: "herdr", cols: 20, rows: 5, onOutput: { _ in }, onClose: {})
        e.pty = pty
        var now = ContinuousClock.now
        e.focusClock = { now }
        e.feed(Data("\u{1b}[?1004h".utf8))
        await Task.yield()
        clock.fire()
        let claim = Data("\u{1b}[O\u{1b}[I".utf8)

        e.reassertFocus()
        #expect(pty.sent == claim)
        e.reassertFocus()
        #expect(pty.sent == claim, "taps come in bursts; one claim covers them")

        now = now.advanced(by: TerminalEmulator.focusClaimInterval)
        e.reassertFocus()
        #expect(pty.sent == claim + claim)

        // Coming back into view is itself a claim, so a tap right after adds nothing.
        let owner = TerminalVisibilityOwner()
        now = now.advanced(by: .seconds(10))
        e.setVisibility(false, for: owner)
        e.setVisibility(true, for: owner)
        let afterReturning = pty.sent
        e.reassertFocus()
        #expect(pty.sent == afterReturning)

        // A terminal that is not on screen claims nothing.
        now = now.advanced(by: .seconds(10))
        e.setVisibility(false, for: owner)
        let whileHidden = pty.sent
        e.reassertFocus()
        #expect(pty.sent == whileHidden)
    }

    /// An off-screen emulator drains inbound bytes into the real terminal core,
    /// but never starts a frame or publishes SwiftUI rows.
    @Test func offscreenInputDrainsWithoutStartingAFrameOrPublishingRows() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        let owner = TerminalVisibilityOwner()
        e.setVisibility(false, for: owner)

        e.feed(Data("hello".utf8))
        await Task.yield()

        #expect(e.coreCursorColumn == 5)
        #expect(e.visibleText() == "hello")
        #expect(e.lines.isEmpty)
        #expect(e.renderGeneration == 0)
        #expect(clock.startCount == 0)
        #expect(!clock.isRunning)
    }

    @Test func hidingWithQueuedInputStopsTheFrameAndDrainsImmediately() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        let owner = TerminalVisibilityOwner()
        e.feed(Data("pending".utf8))
        await Task.yield()
        #expect(clock.isRunning)
        #expect(e.coreCursorColumn == 0)

        e.setVisibility(false, for: owner)

        #expect(!clock.isRunning)
        #expect(e.coreCursorColumn == 7)
        #expect(e.visibleText() == "pending")
        #expect(e.lines.isEmpty)
        #expect(e.renderGeneration == 0)
    }

    @Test func showingAHiddenTerminalRequestsOneFullViewportFrame() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        let owner = TerminalVisibilityOwner()
        e.setVisibility(false, for: owner)
        e.feed(Data("hello".utf8))
        await Task.yield()

        e.setVisibility(true, for: owner)

        #expect(clock.startCount == 1)
        #expect(clock.isRunning)
        #expect(e.lines.isEmpty)
        clock.fire()
        #expect(e.lines.count == 5)
        #expect(e.visibleText() == "hello")
        #expect(e.renderGeneration == 1)
        #expect(!clock.isRunning)
        #expect(clock.stopCount == 1)
    }

    @Test func hiddenAndNewlySelectedOutputCoalescesIntoOneVisibleFrame() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(
            cols: 20,
            rows: 5,
            history: .hostOwned,
            frameClock: clock
        )
        let owner = TerminalVisibilityOwner()
        e.setVisibility(false, for: owner)

        e.feed(Data("hidden".utf8))
        await Task.yield()

        #expect(e.coreCursorColumn == 6)
        #expect(e.renderGeneration == 0)
        #expect(e.lines.isEmpty)
        #expect(clock.startCount == 0)
        #expect(!clock.isRunning)

        e.setVisibility(true, for: owner)
        e.feed(Data(" selected".utf8))
        await Task.yield()

        #expect(clock.startCount == 1)
        #expect(clock.isRunning)

        clock.fire()

        #expect(e.visibleText().contains("hidden selected"))
        #expect(e.lines.map(\.plainText).joined(separator: "\n").contains("hidden selected"))
        #expect(e.renderGeneration == 1)
        #expect(!clock.isRunning)
        #expect(clock.stopCount == 1)
    }

    @Test func repeatedVisibleAssignmentDoesNotScheduleAFrame() {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(frameClock: clock)
        let owner = TerminalVisibilityOwner()

        #expect(!e.setVisibility(true, for: owner))
        #expect(!e.setVisibility(true, for: owner))

        #expect(clock.startCount == 0)
        #expect(clock.stopCount == 0)
        #expect(!clock.isRunning)
    }

    @Test func repeatedHiddenAssignmentDoesNotCreateWork() {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(frameClock: clock)
        let owner = TerminalVisibilityOwner()

        #expect(e.setVisibility(false, for: owner))
        #expect(!e.setVisibility(false, for: owner))

        #expect(clock.startCount == 0)
        #expect(clock.stopCount == 0)
        #expect(!clock.isRunning)
        #expect(e.renderGeneration == 0)
        #expect(e.lines.isEmpty)
    }

    @Test func hiddenConfigurationChangesWaitForOneVisibleRepaint() {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, fontSize: 13, frameClock: clock)
        let oldCellWidth = e.fontMetrics.width
        let oldBackground = e.colorMap.background
        let owner = TerminalVisibilityOwner()
        e.setVisibility(false, for: owner)

        e.setFontSize(9)
        #expect(e.fontMetrics.width < oldCellWidth)
        #expect(clock.startCount == 0)
        #expect(e.lines.isEmpty)

        e.setTheme(.light)
        #expect(e.currentThemeID == TerminalTheme.light.id)
        #expect(e.colorMap.background != oldBackground)
        #expect(clock.startCount == 0)
        #expect(e.lines.isEmpty)

        e.resize(cols: 30, rows: 7)
        #expect(e.cols == 30)
        #expect(e.rows == 7)
        #expect(e.resizeGeneration == 1)
        #expect(clock.startCount == 0)
        #expect(e.lines.isEmpty)
        #expect(e.renderGeneration == 0)

        e.setVisibility(true, for: owner)
        #expect(clock.startCount == 1)
        #expect(clock.isRunning)
        clock.fire()

        #expect(e.lines.count == 7)
        #expect(e.renderGeneration == 1)
        #expect(!clock.isRunning)
    }

    @Test func stoppedTerminalDiscardsPendingAndLateInputAndNeverRestarts() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        e.feed(Data("pending".utf8))
        await Task.yield()
        #expect(clock.isRunning)

        e.stop()
        e.stop()
        e.feed(Data("late".utf8))
        await Task.yield()
        clock.fire()

        #expect(!clock.isRunning)
        #expect(clock.startCount == 1)
        #expect(clock.stopCount == 1)
        #expect(e.coreCursorColumn == 0)
        #expect(e.lines.isEmpty)
        #expect(e.renderGeneration == 0)
    }

    @Test func setFontSizeSchedulesAndRepaintsRows() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 40, rows: 10, fontSize: 13, frameClock: clock)
        let w0 = e.fontMetrics.width
        e.feed(Data("hello".utf8))
        await Task.yield()
        clock.fire()
        let generation = e.renderGeneration
        let starts = clock.startCount

        e.setFontSize(9)
        #expect(e.fontMetrics.width < w0)
        #expect(clock.startCount == starts + 1)
        #expect(clock.isRunning)
        clock.fire()

        #expect(!e.lines.isEmpty)
        #expect(e.renderGeneration == generation + 1)
        #expect(!clock.isRunning)
    }

    @Test func setFontSizeSameValueIsNoOp() {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 40, rows: 10, fontSize: 13, frameClock: clock)
        let w0 = e.fontMetrics.width
        e.setFontSize(13)
        #expect(e.fontMetrics.width == w0)
        #expect(clock.startCount == 0)
        #expect(!clock.isRunning)
    }

    @Test func renderStyleGenerationChangesOnlyForRealStyleChanges() {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 40, rows: 10, fontSize: 13, frameClock: clock)

        #expect(e.renderStyleGeneration == 0)
        e.setFontSize(13)
        #expect(e.renderStyleGeneration == 0)
        e.setFontSize(12)
        #expect(e.renderStyleGeneration == 1)
        e.setFontSize(12)
        #expect(e.renderStyleGeneration == 1)
        e.setTheme(.dark)
        #expect(e.renderStyleGeneration == 1)
        e.setTheme(.light)
        #expect(e.renderStyleGeneration == 2)
        e.setTheme(.light)
        #expect(e.renderStyleGeneration == 2)
    }

    @Test func setThemeSchedulesAndRepaintsRows() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 40, rows: 10, frameClock: clock)
        e.feed(Data("hello".utf8))
        await Task.yield()
        clock.fire()
        let generation = e.renderGeneration
        let oldBackground = e.colorMap.background

        e.setTheme(.light)

        #expect(e.currentThemeID == TerminalTheme.light.id)
        #expect(e.colorMap.background != oldBackground)
        #expect(clock.isRunning)
        clock.fire()
        #expect(e.renderGeneration == generation + 1)
        #expect(!clock.isRunning)
    }

    /// A real geometry change bumps `resizeGeneration` so the view can react (the
    /// divider-handle refresh observes it); a no-op resize must NOT bump it.
    /// `selectedText` and the renderer both use bounded, buffer-relative rows, so
    /// a selection over a known string round-trips. End column is inclusive.
    @Test func selectedTextRoundTripsKnownString() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 40, rows: 6, frameClock: clock)
        e.feed(Data("COPYME".utf8))
        await Task.yield()
        clock.fire()
        // "COPYME" lives on the first rendered row (buffer-relative row 0), cols 0..5.
        let s = e.selectedText(fromRow: 0, fromCol: 0, toRow: 0, toCol: 5)
        #expect(s.contains("COPYME"))
    }

    /// Start/end order is normalized: a backwards selection yields the same text.
    @Test func selectedTextNormalizesOrder() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 40, rows: 6, frameClock: clock)
        e.feed(Data("ABCDEF".utf8))
        await Task.yield()
        clock.fire()
        let forward = e.selectedText(fromRow: 0, fromCol: 0, toRow: 0, toCol: 5)
        let backward = e.selectedText(fromRow: 0, fromCol: 5, toRow: 0, toCol: 0)
        #expect(forward == backward)
        #expect(forward.contains("ABCDEF"))
    }

    /// After the scrollback fills and old lines are trimmed, a selection over a
    /// retained buffer-relative row must still round-trip.
    @Test func selectedTextRoundTripsAfterScrollbackTrim() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(
            cols: 40,
            rows: 6,
            history: .local(limit: 1_000),
            frameClock: clock
        )
        // Push well past the 1000-line scrollback so the bounded ring recycles.
        for n in 0..<1100 {
            e.feed(Data("line\(n)\r\n".utf8))
        }
        e.feed(Data("FINDME".utf8))
        await Task.yield()
        #expect(clock.startCount == 1)
        clock.fire()
        #expect(e.lines.count > e.rows)
        #expect(e.lines.count <= e.rows + e.localScrollbackLimit)
        // The renderer's last rendered row index is lines.count-1 (buffer-relative).
        // "FINDME" is on the current cursor row = the last non-empty rendered row.
        let lastRow = e.lines.count - 1
        // Search the last few rows for the marker via selectedText to confirm mapping.
        var found = false
        for r in stride(from: lastRow, through: max(lastRow - 6, 0), by: -1) {
            if e.selectedText(fromRow: r, fromCol: 0, toRow: r, toCol: 39).contains("FINDME") {
                found = true; break
            }
        }
        #expect(found)
    }

    @Test func renderedRowsAndSelectionShareBufferRelativeCoordinatesAfterTrim() async throws {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(
            cols: 40,
            rows: 6,
            history: .local(limit: 1_000),
            frameClock: clock
        )
        for n in 0..<1_100 {
            e.feed(Data("line\(n)\r\n".utf8))
        }
        await Task.yield()
        clock.fire()

        let firstRenderedRow = try #require(e.lines.first)
        let selectedFirstRow = e.selectedText(
            fromRow: 0,
            fromCol: 0,
            toRow: 0,
            toCol: e.cols - 1
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        #expect(!firstRenderedRow.plainText.isEmpty)
        #expect(firstRenderedRow.plainText == selectedFirstRow)
        #expect(e.lines.count <= e.rows + e.localScrollbackLimit)
    }

    @Test func localRowsStayAlignedWhenTheRingRecyclesAcrossLaterFrames() async throws {
        let frameClock = TestTerminalFrameClock()
        let e = TerminalEmulator(
            cols: 40,
            rows: 4,
            history: .local(limit: 12),
            frameClock: frameClock
        )

        e.feed(Data((0..<30).map { "first-\($0)\r\n" }.joined().utf8))
        await Task.yield()
        frameClock.fire()
        let firstSourceBeforeRecycle = try #require(e.lines.first?.plainText)
        #expect(e.lines.count == e.rows + e.localScrollbackLimit)

        e.feed(Data((30..<40).map { "second-\($0)\r\n" }.joined().utf8))
        await Task.yield()
        frameClock.fire()
        e.feed(Data(((40..<50).map { "third-\($0)\r\n" }.joined() + "STAGED-LATEST").utf8))
        await Task.yield()
        frameClock.fire()

        let firstSourceAfterRecycle = try #require(e.lines.first?.plainText)
        let selectedFirstRow = e.selectedText(
            fromRow: 0,
            fromCol: 0,
            toRow: 0,
            toCol: e.cols - 1
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(firstSourceAfterRecycle != firstSourceBeforeRecycle)
        #expect(firstSourceAfterRecycle == selectedFirstRow)
        #expect(e.lines.count == e.rows + e.localScrollbackLimit)
        #expect(e.lines.contains { $0.plainText.contains("STAGED-LATEST") })
    }

    @Test func resetAndRetrimAfterAnEarlierTrimUsesCurrentBufferRelativeRows() async throws {
        let frameClock = TestTerminalFrameClock()
        let e = TerminalEmulator(
            cols: 40,
            rows: 4,
            history: .local(limit: 8),
            frameClock: frameClock
        )
        e.feed(Data((0..<80).map { "old-\($0)\r\n" }.joined().utf8))
        await Task.yield()
        frameClock.fire()

        let resetOutput = "\u{1b}c"
            + (0..<30).map { "reset-\($0)\r\n" }.joined()
            + "RESET-LATEST"
        e.feed(Data(resetOutput.utf8))
        await Task.yield()
        let elapsed = ContinuousClock().measure {
            frameClock.fire()
        }

        let firstSource = try #require(e.lines.first?.plainText)
        let selectedFirstRow = e.selectedText(
            fromRow: 0,
            fromCol: 0,
            toRow: 0,
            toCol: e.cols - 1
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(elapsed < .seconds(1))
        #expect(firstSource == selectedFirstRow)
        #expect(e.lines.count == e.rows + e.localScrollbackLimit)
        #expect(e.lines.contains { $0.plainText.contains("RESET-LATEST") })
    }

    @Test func localRowsStayBufferRelativeAcrossAlternateScreenTransitions() async throws {
        let frameClock = TestTerminalFrameClock()
        let e = TerminalEmulator(
            cols: 40,
            rows: 4,
            history: .local(limit: 8),
            frameClock: frameClock
        )
        let rowPadding = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)

        e.feed(Data(((0..<20).map { "normal-\($0)\r\n" }.joined() + "NORMAL-LATEST").utf8))
        await Task.yield()
        frameClock.fire()
        let normalRow = try #require(e.lines.firstIndex {
            $0.plainText.contains("NORMAL-LATEST")
        })
        #expect(e.lines[normalRow].plainText.trimmingCharacters(in: rowPadding)
            == e.selectedText(
            fromRow: normalRow,
            fromCol: 0,
            toRow: normalRow,
            toCol: e.cols - 1
        ).trimmingCharacters(in: .whitespacesAndNewlines))

        e.feed(Data("\u{1b}[?1049hALT-LATEST".utf8))
        await Task.yield()
        frameClock.fire()
        #expect(e.isAlternateScreen)
        let alternateRow = try #require(e.lines.firstIndex {
            $0.plainText.contains("ALT-LATEST")
        })
        let alternateSource = e.lines[alternateRow].plainText
            .trimmingCharacters(in: rowPadding)
        let alternateSelection = e.selectedText(
            fromRow: alternateRow,
            fromCol: 0,
            toRow: alternateRow,
            toCol: e.cols - 1
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(alternateSource == alternateSelection)

        e.feed(Data("\u{1b}[?1049l".utf8))
        await Task.yield()
        frameClock.fire()
        #expect(!e.isAlternateScreen)
        let restoredRow = try #require(e.lines.firstIndex {
            $0.plainText.contains("NORMAL-LATEST")
        })
        #expect(e.lines[restoredRow].plainText.trimmingCharacters(in: rowPadding)
            == e.selectedText(
            fromRow: restoredRow,
            fromCol: 0,
            toRow: restoredRow,
            toCol: e.cols - 1
        ).trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(e.lines.count <= e.rows + e.localScrollbackLimit)
    }

    @Test func visibleTextCopiesViewportAndTrimsTrailingBlankRows() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 20, rows: 5, frameClock: clock)
        e.feed(Data("first\r\nsecond".utf8))
        await Task.yield()
        clock.fire()

        #expect(e.visibleText() == "first\nsecond")
    }

    @Test func resizeBumpsGenerationOnlyWhenGeometryChanges() {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 40, rows: 10, frameClock: clock)
        let g0 = e.resizeGeneration
        e.resize(cols: 40, rows: 10)        // same size → no-op
        #expect(e.resizeGeneration == g0)
        #expect(clock.startCount == 0)
        e.resize(cols: 80, rows: 24)        // real change → bump
        #expect(e.resizeGeneration == g0 + 1)
        #expect(e.cols == 80 && e.rows == 24)
        #expect(clock.startCount == 1)
        #expect(clock.isRunning)
        clock.fire()
        #expect(e.lines.count == 24)
        #expect(e.renderGeneration == 1)
        #expect(!clock.isRunning)
    }

    @Test func linkDetectionAtCellFindsSingleLineURL() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 50, rows: 6, frameClock: clock)
        e.feed(Data("Visit https://example.com/docs for info\r\n".utf8))
        await Task.yield()
        clock.fire()

        let foundURL = e.link(atRow: 0, col: 12)
        #expect(foundURL == URL(string: "https://example.com/docs"))

        let nonLink = e.link(atRow: 0, col: 2)
        #expect(nonLink == nil)
    }

    @Test func linkDetectionUnwrapsMultiLineWrappedURL() async {
        let clock = TestTerminalFrameClock()
        let longURL = "https://example.com/a/very/long/path/that/wraps/across/lines"
        let e = TerminalEmulator(cols: 18, rows: 6, frameClock: clock)
        e.feed(Data((longURL + "\r\n").utf8))
        await Task.yield()
        clock.fire()

        // Cell on row 1 (the continuation row) should resolve to the full unwrapped URL
        let wrappedLink = e.link(atRow: 1, col: 3)
        #expect(wrappedLink == URL(string: longURL))

        // Cell on row 0 should also resolve to the full unwrapped URL
        let firstRowLink = e.link(atRow: 0, col: 5)
        #expect(firstRowLink == URL(string: longURL))
    }

    @Test func linkDetectionUnwrapsWhenSplitByNewline() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 50, rows: 6, frameClock: clock)
        let part1 = "https://github.com/Codem0nky87/multi-session-ai-"
        let part2 = "manager/releases/tag/v2.0"
        let fullURL = part1 + part2
        e.feed(Data((part1 + "\r\n" + part2 + "\r\n").utf8))
        await Task.yield()
        clock.fire()

        let link0 = e.link(atRow: 0, col: 10)
        #expect(link0 == URL(string: fullURL))

        let link1 = e.link(atRow: 1, col: 5)
        #expect(link1 == URL(string: fullURL))
    }

    @Test func linkDetectionUnwrapsWhenSplitByNewlineAtWideWidth() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 80, rows: 6, frameClock: clock)
        let part1 = "https://github.com/Codem0nky87/multi-session-ai-"
        let part2 = "manager/releases/tag/v2.0"
        let fullURL = part1 + part2
        e.feed(Data((part1 + "\r\n" + part2 + "\r\n").utf8))
        await Task.yield()
        clock.fire()

        let link0 = e.link(atRow: 0, col: 10)
        #expect(link0 == URL(string: fullURL))

        let link1 = e.link(atRow: 1, col: 5)
        #expect(link1 == URL(string: fullURL))
    }

    @Test func linkDetectionUnwrapsInsideBoxWithBorders() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 80, rows: 6, frameClock: clock)
        let part1 = "https://github.com/Codem0nky87/multi-session-ai-"
        let part2 = "manager/releases/tag/v2.0"
        let fullURL = part1 + part2
        let row0 = "│  " + part1 + "  │\r\n"
        let row1 = "│  " + part2 + "  │\r\n"
        e.feed(Data((row0 + row1).utf8))
        await Task.yield()
        clock.fire()

        let link0 = e.link(atRow: 0, col: 10)
        #expect(link0 == URL(string: fullURL))

        let link1 = e.link(atRow: 1, col: 5)
        #expect(link1 == URL(string: fullURL))
    }

    /// On a Herdr screen the rows of a link that wraps are shared with the
    /// sidebar, which has text of its own on them. The link was cut off at the
    /// end of its first row (user report, 2026-11-24).
    @Test func linkDetectionJoinsALinkWrappedInAPaneBesideASidebarWithText() async {
        let clock = TestTerminalFrameClock()
        let e = TerminalEmulator(cols: 60, rows: 8, frameClock: clock)
        let link = "https://example.com/oauth/authorize?client_id=0000&scope=user%3Aprofile&state=NtNE"
        // Fifteen columns of sidebar, its line, and a pane of 44 up to the right edge.
        func draw(_ row: Int, _ sidebar: String, _ pane: String) -> String {
            "\u{1b}[\(row);1H" + sidebar.padding(toLength: 15, withPad: " ", startingAt: 0) + "│" + pane
        }
        e.feed(Data((draw(1, " spaces", "  1   +") + draw(2, " ○ storefront", "Use the URL below")
                     + draw(3, "   idle", String(link.prefix(44))) + draw(4, " ○ billing-api", String(link.dropFirst(44)))
                     + draw(5, "   main", "") + draw(6, " new       menu", "Paste code here")).utf8))
        await Task.yield()
        clock.fire()

        #expect(e.link(atRow: 2, col: 20) == URL(string: link))
        #expect(e.link(atRow: 3, col: 20) == URL(string: link))
        // The sidebar's own text is no link.
        #expect(e.link(atRow: 3, col: 4) == nil)
    }

    @Test func selectedTextDoesNotInsertNewlineOnWrappedLine() async {
        let clock = TestTerminalFrameClock()
        // cols = 20, feeding 35 continuous characters without newline
        let e = TerminalEmulator(cols: 20, rows: 4, frameClock: clock)
        let longCommand = "curl -H 'Authorization: Bearer' URL"
        e.feed(Data(longCommand.utf8))
        await Task.yield()
        clock.fire()

        // Selected across row 0 and row 1
        let text = e.selectedText(fromRow: 0, fromCol: 0, toRow: 1, toCol: 15)
        #expect(!text.contains("\n"))
        #expect(text == longCommand)
    }

    @Test func linkDetectionUnwrapsLinkSpanningManyLines() async {
        let clock = TestTerminalFrameClock()
        // cols = 30, URL of 180 characters spanning 6 rows
        let longURL = "https://example.com/oauth/authorize?client_id=123456789&redirect_uri=https%3A%2F%2Fexample.com%2Fcallback&scope=user_read+user_write&state=abcdef1234567890abcdef1234567890abcdef&code=123"
        let e = TerminalEmulator(cols: 30, rows: 10, frameClock: clock)
        e.feed(Data((longURL + "\r\n").utf8))
        await Task.yield()
        clock.fire()

        // Tapping on row 5 (which is 5 rows past the start, previously blocked by row - 4 lookback)
        let linkRow5 = e.link(atRow: 5, col: 2)
        #expect(linkRow5 == URL(string: longURL))

        // Tapping on row 0 should also resolve to the full URL
        let linkRow0 = e.link(atRow: 0, col: 5)
        #expect(linkRow0 == URL(string: longURL))

        // Tapping with touch slop (e.g. at cols - 1 on row 0, which wrapped)
        let linkRow0End = e.link(atRow: 0, col: 29)
        #expect(linkRow0End == URL(string: longURL))
    }
}

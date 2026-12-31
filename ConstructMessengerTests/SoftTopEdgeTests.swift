#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import Construct_Messenger

/// Content fades out under the system bar. Left to itself iOS 27 ends it at a blurred band with a
/// dividing line, and it took two passes to see that the style reaches a scroll view in three
/// different ways (`softTopScrollEdge`). Read here off the scroll views themselves: the style the
/// bar draws by, not the modifier that asked for it.
@available(iOS 26.0, *)
@MainActor
final class SoftTopEdgeTests: XCTestCase {

    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    private func scrollView(in root: some View) throws -> UIScrollView {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "tests run hosted in the app, which has a scene"
        )
        let screen = UIHostingController(rootView: root)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = screen
        window.makeKeyAndVisible()
        self.window = window
        screen.view.layoutIfNeeded()
        return try XCTUnwrap(Self.find(in: screen.view))
    }

    private static func find(in view: UIView) -> UIScrollView? {
        if let match = view as? UIScrollView { return match }
        for sub in view.subviews { if let match = find(in: sub) { return match } }
        return nil
    }

    private static var list: some View {
        List { ForEach(0..<40, id: \.self) { Text("row \($0)") } }.navigationTitle("Title").inlineNavTitle()
    }

    /// Without the modifier the style is not soft, so the tests below are able to fail.
    func testTheSystemsOwnChoiceIsNotSoft() throws {
        let scrollView = try scrollView(in: NavigationStack { Self.list })
        XCTAssertNotEqual(scrollView.topEdgeEffect.style, .soft)
    }

    /// Mutation: `softTopScrollEdge()` returns `self` — this reddens.
    func testAListTakesTheEdgeFromTheRoot() throws {
        let scrollView = try scrollView(in: NavigationStack { Self.list }.softTopScrollEdge())
        XCTAssertEqual(scrollView.topEdgeEffect.style, .soft)
    }

    /// A sheet inherits nothing from the root. Mutation: drop it from `SheetNavigation`.
    func testASheetsOwnNavigationAsksForIt() throws {
        let scrollView = try scrollView(in: Self.list.sheetNavigation())
        XCTAssertEqual(scrollView.topEdgeEffect.style, .soft)
    }

    /// The root does not reach a UIKit scroll view. Mutation: drop the style in `makeUIView`.
    func testTheTranscriptSetsItsOwn() throws {
        let transcript = ChatTranscriptScrollView(
            bottomInset: 0, mode: .following, layoutPrimed: false, anchor: nil, scrollTarget: nil,
            landRequest: 0, onLanded: {}, onReachedScrollTarget: {}, onGeometry: { _ in },
            onUserInteraction: {}
        ) {
            VStack { ForEach(0..<40, id: \.self) { Text("row \($0)").frame(height: 44) } }
        }
        let scrollView = try scrollView(in: NavigationStack { transcript }.softTopScrollEdge())
        XCTAssertTrue(scrollView is TranscriptScrollView)
        XCTAssertEqual(scrollView.topEdgeEffect.style, .soft)
    }
}
#endif

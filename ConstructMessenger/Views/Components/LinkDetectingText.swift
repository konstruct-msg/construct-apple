//
//  LinkDetectingText.swift
//  Construct Messenger
//
//  Created by Copilot on 30.01.2026.
//

import SwiftUI

/// Text view that automatically detects and makes URLs tappable
///
/// Features:
/// - Detects konstruct:// deep links
/// - Detects https://konstruct.cc links  
/// - Detects regular URLs
/// - Opens in-app for konstruct links
/// - Opens in Safari for external links
struct LinkDetectingText: View {
    let text: String
    let color: Color
    /// Color applied to tappable links. Defaults to `.blue` on light backgrounds;
    /// pass a lighter shade (e.g. `.white.opacity(0.85)` + underline) for dark backgrounds.
    let linkColor: Color
    let deepLinkHandler: DeepLinkHandler?
    
    @Environment(\.openURL) private var openURL
    /// A disabled text still opens its links. It is disabled while its message is held
    /// (`messageMenu`), and the link would open as the finger lifts.
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.transcriptHighlight) private var highlight
    @State private var tappedURL: URL?
    
    init(_ text: String, color: Color = .primary, linkColor: Color? = nil, deepLinkHandler: DeepLinkHandler? = nil) {
        self.text = text
        self.color = color
        // If no explicit link color given, derive one: on white/light text use blue; on dark bg use
        // a high-contrast light color so links remain readable.
        self.linkColor = linkColor ?? (color == .white ? Color(white: 1.0, opacity: 0.9) : .blue)
        self.deepLinkHandler = deepLinkHandler
    }
    
    var body: some View {
        Text(styled(highlight: highlight))
            .typesetting(asScriptOf: text)
            .environment(\.openURL, OpenURLAction { url in
                guard isEnabled else { return .discarded }
                handleLink(url)
                return .handled
            })
    }
    
    func handleLink(_ url: URL) {
        let urlString = url.absoluteString
        
        // Check if it's a konstruct link (deep link or invite)
        if urlString.hasPrefix("konstruct://") ||
           urlString.contains("konstruct.cc/add") {
            
            Log.info("Opening konstruct link in-app: \(Log.link(urlString))", category: "LinkDetectingText")
            
            // Try to handle as deep link
            if let handler = deepLinkHandler {
                _ = handler.handleURL(url)
            } else {
                // Will be handled by system deep link handler
                #if canImport(UIKit)
                UIApplication.shared.open(url)
                #else
                NSWorkspace.shared.open(url)
                #endif
            }
        } else {
            // External link - open in Safari
            Log.info("Opening external link: \(Log.link(urlString))", category: "LinkDetectingText")
            #if canImport(UIKit)
            UIApplication.shared.open(url)
            #else
            NSWorkspace.shared.open(url)
            #endif
        }
    }
    
    /// The text as it is drawn: links, inline Markdown, a search's words marked.
    func styled(highlight: TranscriptHighlight?) -> AttributedString {
        var text = makeAttributedString()
        highlight?.mark(&text)
        return text
    }

    // MARK: - AttributedString Generation

    private func makeAttributedString() -> AttributedString {
        // Try to parse as Markdown (inline only: **bold**, _italic_, `code`, [link](url))
        // Falls back to plain text if parsing fails.
        var result: AttributedString
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        result = (try? AttributedString(markdown: text, options: options))
            ?? AttributedString(text)

        // Regex patterns for different link types (detect raw URLs not wrapped in Markdown syntax)
        let patterns = [
            ("konstruct://[a-zA-Z0-9\\-._~:/?#\\[\\]@!$&'()*+,;=%]+", true),  // konstruct:// links
            ("https://(?:www\\.)?konstruct\\.cc/[a-zA-Z0-9\\-._~:/?#\\[\\]@!$&'()*+,;=%]+", true),  // konstruct.cc links
            ("https?://[a-zA-Z0-9\\-._~:/?#\\[\\]@!$&'()*+,;=%]+", false)  // Generic URLs
        ]

        for (pattern, _) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
                continue
            }

            let nsString = text as NSString
            let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsString.length))

            for match in matches.reversed() {  // Process in reverse to maintain indices
                guard let range = Range(match.range, in: text) else { continue }
                let urlString = String(text[range])

                if let url = URL(string: urlString),
                   let attributedRange = Range(match.range, in: result) {
                    // Only apply if no link is already set (markdown may have set one)
                    if result[attributedRange].link == nil {
                        result[attributedRange].foregroundColor = linkColor
                        result[attributedRange].underlineStyle = .single
                        result[attributedRange].link = url
                    }
                }
            }
        }

        // Set colors: linkColor for links, base color for plain text.
        // This also overrides the system-default blue that AttributedString assigns to
        // markdown-parsed [text](url) links — ensuring links stay readable on dark bubbles.
        for run in result.runs {
            let rangeInResult = run.range
            if run.link != nil {
                result[rangeInResult].foregroundColor = linkColor
            } else {
                result[rangeInResult].foregroundColor = color
            }
        }

        return result
    }
}

// MARK: - Preview

#Preview {
    VStack(alignment: .leading, spacing: 16) {
        LinkDetectingText(
            "Check out https://konstruct.cc/add?invite=abc123",
            color: .primary
        )
        
        LinkDetectingText(
            "Scan this: konstruct://add?invite=xyz789",
            color: .white
        )
        .padding()
        .background(Color.CT.accent)
        
        LinkDetectingText(
            "Mixed: some text https://example.com and https://konstruct.cc/c/user123?username=alice more text",
            color: .primary
        )
    }
    .padding()
}

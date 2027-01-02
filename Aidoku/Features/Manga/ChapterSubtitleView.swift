//
//  ChapterSubtitleView.swift
//  Aidoku
//
//  Created by Amqx on 1/1/27.
//

import SwiftUI

/// The secondary line of a chapter row, led by a highlighted page label when the chapter is partially read.
struct ChapterSubtitleView: View {
    /// The last read page, or nil if the chapter isn't in progress.
    let page: Int?
    let subtitle: String?

    init(page: Int?, subtitle: String?) {
        // completed chapters are stored with a page of -1
        self.page = page.flatMap { $0 > 0 ? $0 : nil }
        self.subtitle = subtitle
    }

    var body: some View {
        if page != nil || subtitle != nil {
            HStack(spacing: 4) {
                if let page {
                    HStack(spacing: 4) {
                        Image(systemName: "circle.lefthalf.filled")
                            .imageScale(.small)
                            .accessibilityHidden(true)
                        Text(String(format: NSLocalizedString("PAGE_X"), page))
                            .fontWeight(.semibold)
                    }
                    // rows override the tint, so use the accent color directly
                    .foregroundStyle(Color.accentColor)
                    .fixedSize()
                }
                if let subtitle {
                    Text(page == nil ? subtitle : "• \(subtitle)")
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
        }
    }
}

#Preview {
    VStack(alignment: .leading, spacing: 16) {
        ChapterSubtitleView(page: nil, subtitle: "2 days ago • Scanlator")
        ChapterSubtitleView(page: 12, subtitle: "2 days ago • Scanlator with a very long name that has to be truncated")
        ChapterSubtitleView(page: 12, subtitle: nil)
        ChapterSubtitleView(page: -1, subtitle: "2 days ago • Scanlator")
    }
    .font(.system(size: 14))
    .padding()
}

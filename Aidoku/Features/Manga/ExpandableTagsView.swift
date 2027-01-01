//
//  ExpandableTagsView.swift
//  Aidoku
//
//  Created by Amqx on 1/1/27.
//

import SwiftUI

/// Shows a single row of tags with a button that expands to show all of them, wrapped over multiple rows.
struct ExpandableTagsView: View {
    let tags: [String]
    @Binding var expanded: Bool
    /// Returns the action for tapping a tag, or nil if the tag isn't tappable.
    let action: (String) -> (() -> Void)?

    @State private var availableWidth: CGFloat = 0

    @Environment(\.sizeCategory) private var sizeCategory

    private static let spacing: CGFloat = 10
    private static let rowSpacing: CGFloat = 8

    var body: some View {
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
            if availableWidth > 0 {
                content
            } else {
                // reserve the height of a single row until the width is known
                TagView(text: " ").hidden()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear {
                    availableWidth = geometry.size.width
                }
                .onChange(of: geometry.size.width) { width in
                    availableWidth = width
                }
        })
    }

    @ContentBuilder
    private var content: some View {
        let font = UIFont.preferredFont(
            forTextStyle: .footnote,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(sizeCategory))
        )
        let widths = tags.map { TagView.width(of: $0, font: font) }
        let collapsedCount = TagRowLayout.collapsedCount(
            widths: widths,
            spacing: Self.spacing,
            availableWidth: availableWidth,
            moreWidth: { TagView.width(of: Self.moreText(count: $0), font: font) }
        )
        let expandable = collapsedCount < tags.count

        if expanded || !expandable {
            let rows = TagRowLayout.rows(widths: widths, spacing: Self.spacing, availableWidth: availableWidth)
            ForEach(rows, id: \.lowerBound) { row in
                tagRow(row)
            }
            if expandable {
                toggleButton(text: NSLocalizedString("SHOW_LESS"))
            }
        } else {
            HStack(spacing: Self.spacing) {
                tagRow(0..<collapsedCount)
                toggleButton(text: Self.moreText(count: tags.count - collapsedCount))
            }
        }
    }

    private func tagRow(_ range: Range<Int>) -> some View {
        HStack(spacing: Self.spacing) {
            ForEach(range, id: \.self) { index in
                let tag = tags[index]
                if let action = action(tag) {
                    Button(action: action) {
                        TagView(text: tag).textSelection(.enabled)
                    }
                    // without an explicit style, tapping anywhere in the list row triggers every button
                    .buttonStyle(.plain)
                } else {
                    TagView(text: tag).textSelection(.enabled)
                }
            }
        }
    }

    private func toggleButton(text: String) -> some View {
        Button {
            withAnimation {
                expanded.toggle()
            }
        } label: {
            TagView(text: text, color: .accentColor)
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private static func moreText(count: Int) -> String {
        String(format: NSLocalizedString("%lld_PLUS_MORE"), count)
    }
}

enum TagRowLayout {
    /// Splits items into rows that fit the available width. Items wider than a row get a row to themselves.
    static func rows(widths: [CGFloat], spacing: CGFloat, availableWidth: CGFloat) -> [Range<Int>] {
        var rows: [Range<Int>] = []
        var start = 0
        var rowWidth: CGFloat = 0
        for (index, width) in widths.enumerated() {
            if index > start, rowWidth + spacing + width > availableWidth {
                rows.append(start..<index)
                start = index
                rowWidth = width
            } else {
                rowWidth += (index > start ? spacing : 0) + width
            }
        }
        if start < widths.count {
            rows.append(start..<widths.count)
        }
        return rows
    }

    /// The number of items to show in a single row, leaving space for a "more" button if they don't all fit.
    /// At least one item is always shown.
    static func collapsedCount(
        widths: [CGFloat],
        spacing: CGFloat,
        availableWidth: CGFloat,
        moreWidth: (_ hiddenCount: Int) -> CGFloat
    ) -> Int {
        let firstRow = rows(widths: widths, spacing: spacing, availableWidth: availableWidth).first ?? 0..<0
        guard firstRow.count < widths.count else { return widths.count }

        var count = firstRow.count
        while count > 1 {
            let tagsWidth = widths[..<count].reduce(0, +) + spacing * CGFloat(count)
            if tagsWidth + moreWidth(widths.count - count) <= availableWidth {
                break
            }
            count -= 1
        }
        return count
    }
}

private struct TagView: View {
    let text: String
    var color: Color = .secondary

    private static let horizontalPadding: CGFloat = 12

    var body: some View {
        Text(text)
            .lineLimit(1)
            .foregroundStyle(color)
            .font(.footnote)
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.vertical, 5)
            .background(Color(UIColor.tertiarySystemFill))
            .clipShape(RoundedRectangle(cornerRadius: 100))
    }

    static func width(of text: String, font: UIFont) -> CGFloat {
        // extra point of slack so that rounding differences don't truncate the text
        ceil((text as NSString).size(withAttributes: [.font: font]).width) + 1 + horizontalPadding * 2
    }
}

@available(iOS 17.0, *)
#Preview {
    @Previewable @State var collapsed = false
    @Previewable @State var expanded = true

    let tags = ["Action", "Adventure", "Comedy", "Drama", "Fantasy", "Slice of Life", "Supernatural", "Award Winning"]

    VStack(spacing: 40) {
        ExpandableTagsView(tags: tags, expanded: $collapsed) { _ in nil }
        ExpandableTagsView(tags: tags, expanded: $expanded) { _ in {} }
    }
    .padding(20)
}

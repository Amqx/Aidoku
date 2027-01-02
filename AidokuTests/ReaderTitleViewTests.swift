//
//  ReaderTitleViewTests.swift
//  AidokuTests
//
//  Created by Amqx on 12/6/26.
//

import Testing
import UIKit
@testable import Aidoku

@MainActor @Suite struct ReaderTitleViewTests {
    private let light = UITraitCollection(userInterfaceStyle: .light)
    private let dark = UITraitCollection(userInterfaceStyle: .dark)

    @Test func outlineIsOppositeOfTextColor() {
        #expect(ReaderTitleView.contrastingColor(for: .white).resolvedColor(with: light) == .black)
        #expect(ReaderTitleView.contrastingColor(for: .black).resolvedColor(with: light) == .white)
        #expect(ReaderTitleView.contrastingColor(for: .yellow).resolvedColor(with: light) == .black)
        #expect(ReaderTitleView.contrastingColor(for: .blue).resolvedColor(with: light) == .white)
    }

    @Test func outlineFollowsDynamicTextColor() {
        let outline = ReaderTitleView.contrastingColor(for: .label)
        // label is black in light mode and white in dark mode
        #expect(outline.resolvedColor(with: light) == .white)
        #expect(outline.resolvedColor(with: dark) == .black)
    }

    @Test func outlineGrowsLabelSize() {
        let label = OutlinedLabel()
        label.text = "Chapter 12"
        let plain = label.intrinsicContentSize
        label.outlineColor = .black
        let outlined = label.intrinsicContentSize
        #expect(outlined.width == plain.width + label.outlineWidth)
        #expect(outlined.height == plain.height + label.outlineWidth)
    }

    @Test func singleLineHidesVolume() {
        let view = ReaderTitleView()
        view.setTitle(upper: nil, lower: "Chapter 1")
        #expect(!view.hasUpperLine)
        view.setTitle(upper: "Volume 2", lower: "Chapter 1")
        #expect(view.hasUpperLine)
        #expect(view.upperLabel.text == "Volume 2")
    }
}

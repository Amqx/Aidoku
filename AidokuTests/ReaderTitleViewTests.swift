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

    @Test func labelsLeaveRoomForPixelRounding() {
        let view = ReaderTitleView()
        for title in ["Chapter 1", "Chapter 100", "Chapter 100.5"] {
            view.setTitle(upper: nil, lower: title)
            view.setColors(upper: .secondaryLabel, lower: .label, outlined: true)
            let label = view.lowerLabel
            let textWidth = (title as NSString).size(withAttributes: [.font: label.font as Any]).width
            #expect(label.intrinsicContentSize.width - label.outlineWidth >= textWidth + 1)
        }
    }

    @Test func labelsShrinkBeforeTruncating() {
        let view = ReaderTitleView()
        for label in [view.upperLabel, view.lowerLabel] {
            #expect(label.adjustsFontSizeToFitWidth)
            #expect(label.minimumScaleFactor < 1)
        }
    }

    @Test(arguments: [13, 17] as [CGFloat])
    func outlineIsEvenOnBothSides(fontSize: CGFloat) throws {
        let label = OutlinedLabel()
        label.text = "l l l l l l l l"
        label.font = .systemFont(ofSize: fontSize, weight: .semibold)
        label.textColor = .white
        label.outlineColor = .black
        label.frame = CGRect(x: 0, y: 0, width: 130, height: 26)
        label.layer.contentsScale = 3

        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: label.bounds.size, format: format).image { context in
            UIColor.gray.setFill()
            context.fill(label.bounds)
            label.layer.render(in: context.cgContext)
        }

        // read the row of pixels through the middle of the stems
        let cgImage = try #require(image.cgImage)
        let (width, height) = (cgImage.width, cgImage.height)
        var pixels = [UInt8](repeating: 0, count: width * height)
        let context = try #require(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let row = pixels[(height / 2 * width)..<((height / 2 + 1) * width)].map { Double($0) }
        let background = row[0]
        func borderThickness(_ range: Range<Int>) -> Double {
            row[range.clamped(to: 0..<width)].reduce(0) { $0 + max(0, background - $1) } / background
        }

        // compare border thickness in pixels on either side of each stem
        var differences: [Double] = []
        var start: Int?
        for x in 0..<width {
            if row[x] > 200 {
                start = start ?? x
            } else if let stemStart = start {
                differences.append(borderThickness(x..<(x + 5)) - borderThickness((stemStart - 5)..<stemStart))
                start = nil
            }
        }
        #expect(differences.count == 8)
        #expect(abs(differences.reduce(0, +) / Double(differences.count)) < 0.2)
    }
}

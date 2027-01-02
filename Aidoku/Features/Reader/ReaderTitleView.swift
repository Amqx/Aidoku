//
//  ReaderTitleView.swift
//  Aidoku
//
//  Created by Amqx on 12/6/26.
//
//  The reader's navigation title (optional volume line above the chapter line),
//  with an optional outline so it stays legible over page content.
//

import UIKit

/// A label that can draw a border around its glyphs, outside the fill.
final class OutlinedLabel: UILabel {
    /// Color of the border; nil draws a plain label.
    var outlineColor: UIColor? {
        didSet { invalidateOutline() }
    }

    /// Total stroke width in points; half of it shows outside the glyphs.
    var outlineWidth: CGFloat = 1.5 {
        didSet { invalidateOutline() }
    }

    private var outlineInset: CGFloat {
        outlineColor == nil ? 0 : outlineWidth / 2
    }

    /// Pads a text size for the outline, with a point of slack so that the navigation bar rounding
    /// the title view's frame to the pixel grid can't make the text truncate.
    private func padded(_ size: CGSize) -> CGSize {
        CGSize(width: ceil(size.width) + 1 + outlineInset * 2, height: size.height + outlineInset * 2)
    }

    private func invalidateOutline() {
        invalidateIntrinsicContentSize()
        setNeedsDisplay()
    }

    override var intrinsicContentSize: CGSize {
        padded(super.intrinsicContentSize)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        padded(super.sizeThatFits(size))
    }

    override func drawText(in rect: CGRect) {
        let rect = rect.insetBy(dx: outlineInset, dy: outlineInset)
        guard let outlineColor, let context = UIGraphicsGetCurrentContext() else {
            super.drawText(in: rect)
            return
        }

        let fillColor = textColor
        context.saveGState()

        // border: stroke the glyph outlines
        context.setLineWidth(outlineWidth)
        context.setLineJoin(.round)
        context.setTextDrawingMode(.stroke)
        super.textColor = outlineColor
        super.drawText(in: rect)

        // punch out the inner half of the stroke, so translucent text isn't tinted by it
        // (plain fills snap glyphs to different subpixel positions than strokes do, which makes the border
        // lopsided like a drop shadow; a hairline stroke makes the fill line up with it)
        context.setLineWidth(0.01)
        context.setTextDrawingMode(.fillStroke)
        context.setBlendMode(.clear)
        super.drawText(in: rect)

        // fill on top
        context.setBlendMode(.normal)
        super.textColor = fillColor
        super.drawText(in: rect)

        context.restoreGState()
    }
}

final class ReaderTitleView: UIStackView {
    let upperLabel = OutlinedLabel()
    let lowerLabel = OutlinedLabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        axis = .vertical
        alignment = .center
        distribution = .equalCentering
        for label in [upperLabel, lowerLabel] {
            label.textAlignment = .center
            // shrink before truncating, since "Chapte..." loses the number
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.6
            label.baselineAdjustment = .alignCenters
        }
        addArrangedSubview(upperLabel)
        addArrangedSubview(lowerLabel)
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var hasUpperLine: Bool { !upperLabel.isHidden }

    func setTitle(upper: String?, lower: String) {
        upperLabel.text = upper
        upperLabel.isHidden = upper == nil
        lowerLabel.text = lower
        if upper != nil {
            upperLabel.font = .systemFont(ofSize: 11)
            lowerLabel.font = .systemFont(ofSize: 13, weight: .medium)
        } else {
            // match the bar's own title when there's only one line
            lowerLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        }
        resize()
    }

    /// Sets the title colors; `outlined` adds a border in the opposite of each text color.
    func setColors(upper: UIColor, lower: UIColor, outlined: Bool) {
        upperLabel.textColor = upper
        lowerLabel.textColor = lower
        upperLabel.outlineColor = outlined ? Self.contrastingColor(for: upper) : nil
        lowerLabel.outlineColor = outlined ? Self.contrastingColor(for: lower) : nil
        resize()
    }

    private func resize() {
        upperLabel.sizeToFit()
        lowerLabel.sizeToFit()
        let labels = hasUpperLine ? [upperLabel, lowerLabel] : [lowerLabel]
        let width = labels.map(\.frame.width).max() ?? 0
        let height = hasUpperLine ? max(35, labels.map(\.frame.height).reduce(0, +)) : lowerLabel.frame.height
        frame = CGRect(x: 0, y: 0, width: width, height: height)
    }

    /// Black for light colors and white for dark ones, following trait changes.
    static func contrastingColor(for color: UIColor) -> UIColor {
        UIColor { traits in
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 0
            guard color.resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
                return .black
            }
            func linear(_ value: CGFloat) -> CGFloat {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            let luminance = 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
            // where black and white text have equal contrast
            return luminance > 0.179 ? .black : .white
        }
    }
}

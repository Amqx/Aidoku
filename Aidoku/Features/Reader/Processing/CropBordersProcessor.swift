//
//  CropBordersProcessor.swift
//  Aidoku (iOS)
//
//  Created by Axel Lopez on 20/06/2023.
//

import Foundation
import Nuke
import UIKit

struct CropBordersProcessor: ImageProcessing {

    var identifier: String {
        "com.github.Aidoku/Aidoku/cropBorders"
    }

    private let whiteThreshold = 0xAA
    private let blackThreshold = 0x05
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let downscale = 0.4

    func process(_ image: PlatformImage) -> PlatformImage? {
        guard let cgImage = image.cgImage else { return image }

        return autoreleasepool {
            let newRect = createCropRect(cgImage, scale: downscale)
            guard !newRect.isEmpty else { return image }

            if let croppedImage = cgImage.cropping(to: newRect) {
                return PlatformImage(cgImage: croppedImage)
            } else {
                return image
            }
        }
    }

    /// Finds the content rect of `cgImage` in full-resolution pixel coordinates.
    /// The image is drawn into a bitmap context scaled by `scale` for scanning.
    func createCropRect(_ cgImage: CGImage, scale: CGFloat = 1) -> CGRect {
        let width = max(1, Int((CGFloat(cgImage.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(cgImage.height) * scale).rounded()))
        let heightFloat = CGFloat(height)
        let widthFloat = CGFloat(width)
        // actual scale applied after rounding, used to map back to full-res coordinates
        let scaleX = widthFloat / CGFloat(cgImage.width)
        let scaleY = heightFloat / CGFloat(cgImage.height)

        guard
            let context = createARGBBitmapContext(width: width, height: height),
            let data = context.data?.assumingMemoryBound(to: UInt8.self)
        else {
            return CGRect.zero
        }

        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var lowX = width
        var lowY = height
        var highX = 0
        var highY = 0
        let white = UInt8(whiteThreshold)
        let black = UInt8(blackThreshold)

        // Filter through data and look for non-transparent pixels.
        for y in 0 ..< height {
            let rowStart = y * width * 4 /* 4 for A, R, G, B */

            for x in 0 ..< width {
                let pixelIndex = rowStart + x * 4

                // crop transparent
                if data[pixelIndex] == 0 { continue }

                let r = data[pixelIndex + 1]
                let g = data[pixelIndex + 2]
                let b = data[pixelIndex + 3]

                // crop white
                if r > white && g > white && b > white { continue }

                // crop black
                if r < black && g < black && b < black { continue }

                lowX = min(x, lowX)
                highX = max(x, highX)

                lowY = min(y, lowY)
                highY = max(y, highY)
            }
        }

        return CGRect(
            x: CGFloat(lowX) / scaleX,
            y: CGFloat(lowY) / scaleY,
            width: CGFloat(highX - lowX) / scaleX,
            height: CGFloat(highY - lowY) / scaleY
        )
    }

    func createARGBBitmapContext(width: Int, height: Int) -> CGContext? {

        let bitmapBytesPerRow = width * 4

        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bitmapBytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        )

        return context
    }
}

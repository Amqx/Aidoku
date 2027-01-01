//
//  TagRowLayoutTests.swift
//  AidokuTests
//
//  Created by Amqx on 1/1/27.
//

@testable import Aidoku
import CoreGraphics
import Testing

struct TagRowLayoutTests {
    @Test func wrapsIntoRows() {
        #expect(TagRowLayout.rows(widths: [40, 50, 30, 200, 20], spacing: 10, availableWidth: 100) == [0..<2, 2..<3, 3..<4, 4..<5])
        #expect(TagRowLayout.rows(widths: [], spacing: 10, availableWidth: 100).isEmpty)
    }

    @Test func collapsedRowReservesSpaceForMoreButton() {
        func count(_ widths: [CGFloat]) -> Int {
            TagRowLayout.collapsedCount(widths: widths, spacing: 10, availableWidth: 100, moreWidth: { _ in 30 })
        }
        #expect(count([40, 50]) == 2) // everything fits, no button needed
        #expect(count([40, 50, 30]) == 1)
        #expect(count([20, 30, 60]) == 2)
        #expect(count([200, 30]) == 1)
        #expect(count([]) == 0)
    }
}

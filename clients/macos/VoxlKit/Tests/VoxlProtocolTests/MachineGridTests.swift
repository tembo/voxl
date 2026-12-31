import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import VoxlProtocol

@Suite struct MachineGridTests {
    private let caption: CGFloat = 40
    private func grid(_ aspects: [CGFloat], _ width: CGFloat = 1200, _ height: CGFloat = 700) -> MachineGrid {
        MachineGrid(aspects: aspects, in: CGSize(width: width, height: height), caption: caption)
    }

    @Test(arguments: [1, 2, 3, 5, 7, 12, 20], [CGSize(width: 640, height: 400), CGSize(width: 1200, height: 700), CGSize(width: 2560, height: 1300)])
    func everyMachineHasItsOwnPlaceInsideTheWindow(count: Int, size: CGSize) {
        let shapes: [CGFloat] = [16 / 9, 1.6, 21 / 9, 0.75]
        let aspects = (0..<count).map { shapes[$0 % shapes.count] }
        let g = grid(aspects, size.width, size.height)
        #expect(g.pictures.count == count && g.rows.flatMap(Array.init) == Array(0..<count))
        let tiles = g.pictures.map { CGRect(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height + caption) }
        let space = CGRect(x: 0, y: 0, width: size.width, height: g.height)
        for (i, tile) in tiles.enumerated() {
            #expect(space.contains(tile))
            #expect(abs(g.pictures[i].width / g.pictures[i].height - aspects[i]) < 0.02, "its own shape")
            #expect(!tiles[..<i].contains { $0.intersects(tile) })
        }
        #expect(Set(g.pictures.map(\.height)).count == 1)
    }

    @Test func fewMachinesAreLargeButDoNotFillTheWindowAndManyFitWithoutScrolling() {
        let one = grid([1.6]).pictures[0]
        #expect(one.height > 350 && one.height < 450 && abs(one.midX - 600) <= 1)
        let three = grid([1.6, 1.6, 1.6]), twelve = grid(Array(repeating: 1.6, count: 12))
        #expect(three.pictures[0].height > twelve.pictures[0].height)
        #expect(three.height == 700 && twelve.height == 700)
        #expect(twelve.rows.map(\.count) == [4, 4, 4])
    }

    @Test func rowsAreEvenlyFilled() {
        for count in 2...16 {
            let rows = grid(Array(repeating: 1.6, count: count)).rows.map(\.count)
            #expect(rows.max()! <= Int((Double(count) / Double(rows.count)).rounded(.up)), "\(count): \(rows)")
        }
    }

    @Test func tooManyMachinesScrollInsteadOfVanishing() {
        let g = grid(Array(repeating: 1.6, count: 60), 640, 400)
        #expect(g.height > 400 && g.pictures.allSatisfy { $0.height == MachineGrid.minHeight })
        #expect(g.pictures.last!.maxY + caption <= g.height)
    }

    @Test func noMachinesOrNoSpaceIsHarmless() {
        #expect(grid([]).pictures.isEmpty && grid([]).move(from: 0, .right) == 0)
        #expect(grid([1.6, .nan, 0], 0, 0).pictures.allSatisfy { $0.width > 0 && $0.height > 0 })
    }

    @Test func arrowsGoAlongTheOrderAndToTheNearestTileInTheNextRow() {
        let g = grid(Array(repeating: 1.6, count: 11))
        #expect(g.rows == [0..<4, 4..<8, 8..<11])
        #expect(g.move(from: 3, .right) == 4 && g.move(from: 4, .left) == 3)
        #expect(g.move(from: 1, .down) == 5 && g.move(from: 5, .up) == 1)
        // The last row is centred, half a tile further in.
        #expect([8, 9].contains(g.move(from: 5, .down)) && g.move(from: 7, .down) == 10 && g.move(from: 4, .down) == 8)
        // It stays at the ends.
        #expect(g.move(from: 0, .left) == 0 && g.move(from: 10, .right) == 10)
        #expect(g.move(from: 2, .up) == 2 && g.move(from: 9, .down) == 9)
    }
}

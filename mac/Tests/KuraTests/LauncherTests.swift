import CoreGraphics
import Testing

@testable import Kura

@Suite struct ActionPanelPlacementTests {
    @Test func theActionsPanelOpensRightBesideTheTileInEveryColumn() {
        let bounds = LauncherView.size
        let columns = 5
        let inset: CGFloat = 16
        let side = (bounds.width - inset * 2 - inset * CGFloat(columns - 1)) / CGFloat(columns)
        let panel = CGSize(width: ActionPanelPlacement.width, height: 120)
        for column in 0..<columns {
            let tile = CGRect(x: inset + CGFloat(column) * (side + inset), y: 70, width: side, height: side)
            let place = ActionPanelPlacement(tile: tile, panel: panel, in: bounds)
            let frame = CGRect(origin: place.origin, size: panel)
            #expect(!frame.intersects(tile), "column \(column) covers its own tile")
            let touching = abs(frame.minX - tile.maxX) <= ActionPanelPlacement.gap || abs(tile.minX - frame.maxX) <= ActionPanelPlacement.gap
            #expect(touching, "column \(column) opens away from its tile")
            #expect(frame.minX >= 0 && frame.maxX <= bounds.width, "column \(column) leaves the window")
        }
    }
}

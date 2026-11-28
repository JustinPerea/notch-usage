import CoreGraphics

/// Whether a screen point (NSEvent.mouseLocation, bottom-left origin) is on the notch.
/// CGRect.contains excludes the max edges, but a cursor pushed against the top of the screen
/// reports y == screen maxY == notch maxY, so the top edge (and anything above it) must count.
func notchHit(_ p: CGPoint, notch: CGRect) -> Bool {
    !notch.isEmpty && p.x >= notch.minX && p.x <= notch.maxX && p.y >= notch.minY
}

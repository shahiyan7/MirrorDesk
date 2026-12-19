import CoreGraphics

/// Arranges screens as large as possible while keeping relative sizes physical:
/// every phone has the same long edge, so rotating one doesn't make it balloon.
public enum StageLayout {
    public static func frames(sizes: [CGSize], in bounds: CGRect, gap: CGFloat, footer: CGFloat) -> [CGRect] {
        guard !sizes.isEmpty, bounds.width > 0, bounds.height > 0 else { return [] }
        let units = sizes.map { size -> CGSize in
            let long = max(size.width, size.height, 1)
            return CGSize(width: size.width / long, height: size.height / long)
        }

        var best: (scale: CGFloat, rows: [Range<Int>]) = (0, [])
        for rowCount in 1...units.count {
            let perRow = (units.count + rowCount - 1) / rowCount
            let rows = stride(from: 0, to: units.count, by: perRow).map { $0..<min($0 + perRow, units.count) }
            let heights = rows.map { units[$0].map(\.height).max()! }.reduce(0, +)
            let vertical = (bounds.height - gap * CGFloat(rows.count - 1) - footer * CGFloat(rows.count)) / heights
            let horizontal = rows.map { row in
                (bounds.width - gap * CGFloat(row.count - 1)) / units[row].map(\.width).reduce(0, +)
            }.min()!
            let scale = min(vertical, horizontal)
            if scale > best.scale { best = (scale, rows) }
        }
        guard best.scale > 0 else { return sizes.map { _ in .zero } }

        var result: [CGRect] = []
        let rowHeights = best.rows.map { units[$0].map(\.height).max()! * best.scale }
        let total = rowHeights.reduce(0, +) + footer * CGFloat(best.rows.count) + gap * CGFloat(best.rows.count - 1)
        var y = bounds.midY - total / 2
        for (row, height) in zip(best.rows, rowHeights) {
            let width = units[row].map { $0.width * best.scale }.reduce(0, +) + gap * CGFloat(row.count - 1)
            var x = bounds.midX - width / 2
            for unit in units[row] {
                let w = unit.width * best.scale, h = unit.height * best.scale
                result.append(CGRect(x: x, y: y + (height - h) / 2, width: w, height: h))
                x += w + gap
            }
            y += height + footer + gap
        }
        return result
    }
}

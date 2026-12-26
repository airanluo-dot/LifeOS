import Foundation
import LifeCore

/// PDFKit page coordinates are measured from the lower left. Include crop offsets on both legs.
enum PDFRegion {
    static func anchor(rect: CGRect, page: Int, box: CGRect, rotation: Int) throws -> Anchor {
        let region = rect.standardized.intersection(box)
        guard page > 0, !box.isEmpty, !box.isInfinite, !region.isEmpty, !region.isNull,
              [0, 90, 180, 270].contains(rotation) else { throw LibraryError.invalidAnchor }
        return .pdf(page: page, x: (region.minX - box.minX) / box.width,
                    y: (region.minY - box.minY) / box.height, width: region.width / box.width,
                    height: region.height / box.height, rotation: rotation)
    }

    static func rect(for anchor: Anchor, box: CGRect, page: Int, rotation: Int) throws -> CGRect {
        guard case let .pdf(number, x, y, width, height, originalRotation) = anchor,
              page == number, rotation == originalRotation, !box.isEmpty, !box.isInfinite,
              x >= 0, y >= 0, width > 0, height > 0,
              x + width <= 1.000000001, y + height <= 1.000000001 else {
            throw LibraryError.invalidAnchor
        }
        return CGRect(x: box.minX + x * box.width, y: box.minY + y * box.height,
                      width: width * box.width, height: height * box.height)
    }
}

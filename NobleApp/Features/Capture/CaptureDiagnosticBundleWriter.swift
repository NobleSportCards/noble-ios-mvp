import Foundation
import UIKit

/// Debug-only visual artifacts for scan QA.
///
/// The metrics JSON tells us *why* a scan was accepted/rescued/rejected; these
/// images show *where* the border, alpha, or background issue happened.
@MainActor
enum CaptureDiagnosticBundleWriter {
    static func persist(processed: ProcessedCardAsset, cardID: UUID) {
#if DEBUG
        if let bundle = processed.diagnosticBundle,
           let data = try? JSONEncoder().encode(bundle) {
            _ = try? CardStore.saveData(data, name: "diagnostic_metrics.json", cardID: cardID)
        }

        _ = try? CardStore.saveImage(
            processed.originalFront,
            name: "diagnostic_front_original.jpg",
            cardID: cardID,
            quality: 0.94
        )
        _ = try? CardStore.saveImage(
            processed.rectifiedFront,
            name: "diagnostic_front_rectified.jpg",
            cardID: cardID,
            quality: 0.94
        )
        if let cutout = processed.cutoutFront {
            _ = try? CardStore.saveImagePNG(
                cutout,
                name: "diagnostic_front_cutout.png",
                cardID: cardID
            )
            if let checker = self.checkerboardComposite(cutout) {
                _ = try? CardStore.saveImagePNG(
                    checker,
                    name: "diagnostic_front_cutout_checker.png",
                    cardID: cardID
                )
            }
        }

        if let originalBack = processed.originalBack {
            _ = try? CardStore.saveImage(
                originalBack,
                name: "diagnostic_back_original.jpg",
                cardID: cardID,
                quality: 0.94
            )
        }
        if let rectifiedBack = processed.rectifiedBack {
            _ = try? CardStore.saveImage(
                rectifiedBack,
                name: "diagnostic_back_rectified.jpg",
                cardID: cardID,
                quality: 0.94
            )
        }
        if let cutout = processed.cutoutBack {
            _ = try? CardStore.saveImagePNG(
                cutout,
                name: "diagnostic_back_cutout.png",
                cardID: cardID
            )
            if let checker = self.checkerboardComposite(cutout) {
                _ = try? CardStore.saveImagePNG(
                    checker,
                    name: "diagnostic_back_cutout_checker.png",
                    cardID: cardID
                )
            }
        }

        let contactImages: [(String, UIImage?)] = [
            ("front raw", processed.originalFront),
            ("front rect", processed.rectifiedFront),
            ("front alpha", processed.cutoutFront.flatMap { self.checkerboardComposite($0) }),
            ("back raw", processed.originalBack),
            ("back rect", processed.rectifiedBack),
            ("back alpha", processed.cutoutBack.flatMap { self.checkerboardComposite($0) })
        ]
        if let contactSheet = self.contactSheet(contactImages) {
            _ = try? CardStore.saveImage(
                contactSheet,
                name: "diagnostic_contact_sheet.jpg",
                cardID: cardID,
                quality: 0.92
            )
        }
#endif
    }

    static func checkerboardComposite(_ image: UIImage, tileSize: CGFloat = 18) -> UIImage? {
        guard image.size.width > 1, image.size.height > 1 else { return nil }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: format).image { context in
            let cg = context.cgContext
            let rect = CGRect(origin: .zero, size: image.size)
            UIColor(white: 0.82, alpha: 1).setFill()
            cg.fill(rect)

            UIColor(white: 0.62, alpha: 1).setFill()
            var y: CGFloat = 0
            var row = 0
            while y < image.size.height {
                var x: CGFloat = row.isMultiple(of: 2) ? tileSize : 0
                while x < image.size.width {
                    cg.fill(CGRect(x: x, y: y, width: tileSize, height: tileSize))
                    x += tileSize * 2
                }
                y += tileSize
                row += 1
            }

            image.draw(in: rect)
        }
    }

    static func contactSheet(_ items: [(String, UIImage?)]) -> UIImage? {
        let visible = items.compactMap { label, image -> (String, UIImage)? in
            guard let image else { return nil }
            return (label, image)
        }
        guard !visible.isEmpty else { return nil }

        let columns = 3
        let tile = CGSize(width: 320, height: 420)
        let labelHeight: CGFloat = 34
        let rows = Int(ceil(Double(visible.count) / Double(columns)))
        let size = CGSize(width: CGFloat(columns) * tile.width, height: CGFloat(rows) * tile.height)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true

        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIColor(white: 0.94, alpha: 1).setFill()
            UIBezierPath(rect: CGRect(origin: .zero, size: size)).fill()

            for (index, item) in visible.enumerated() {
                let col = index % columns
                let row = index / columns
                let origin = CGPoint(x: CGFloat(col) * tile.width, y: CGFloat(row) * tile.height)
                let tileRect = CGRect(origin: origin, size: tile).insetBy(dx: 8, dy: 8)
                UIColor.white.setFill()
                UIBezierPath(rect: tileRect).fill()

                let labelRect = CGRect(
                    x: tileRect.minX + 10,
                    y: tileRect.minY + 8,
                    width: tileRect.width - 20,
                    height: labelHeight
                )
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 15, weight: .bold),
                    .foregroundColor: UIColor.black
                ]
                item.0.draw(in: labelRect, withAttributes: attributes)

                let imageRect = CGRect(
                    x: tileRect.minX + 10,
                    y: tileRect.minY + labelHeight + 12,
                    width: tileRect.width - 20,
                    height: tileRect.height - labelHeight - 22
                )
                self.drawAspectFit(item.1, in: imageRect)

                UIColor(white: 0.78, alpha: 1).setStroke()
                UIBezierPath(rect: tileRect).stroke()
            }
        }
    }

    private static func drawAspectFit(_ image: UIImage, in rect: CGRect) {
        guard image.size.width > 0, image.size.height > 0 else { return }
        let scale = min(rect.width / image.size.width, rect.height / image.size.height)
        let drawSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let drawRect = CGRect(
            x: rect.midX - drawSize.width / 2,
            y: rect.midY - drawSize.height / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        image.draw(in: drawRect)
    }
}

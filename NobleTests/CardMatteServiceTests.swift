@testable import Noble
import UIKit
import XCTest

/// The cutout silhouette is now a clean geometric rounded rectangle (no ML
/// matte), so it must produce a filled, non-holed cutout deterministically —
/// including in CI / the Simulator, where the Neural Engine isn't available.
final class CardMatteServiceTests: XCTestCase {
    private func solidCard(_ w: Int, _ h: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            UIColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
    }

    private func cardOnTable(_ w: Int, _ h: Int, quad: CardQuad) -> UIImage {
        let pts = quad.scaled(to: CGSize(width: w, height: h))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            UIColor(red: 0.55, green: 0.34, blue: 0.16, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            let path = UIBezierPath()
            path.move(to: pts[0])
            pts.dropFirst().forEach { path.addLine(to: $0) }
            path.close()
            UIColor(red: 0.08, green: 0.24, blue: 0.74, alpha: 1).setFill()
            path.fill()
        }
    }

    private func cardWithStrongInternalRectangle(_ w: Int, _ h: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            UIColor(red: 0.86, green: 0.86, blue: 0.82, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

            UIColor(red: 0.08, green: 0.18, blue: 0.62, alpha: 1).setFill()
            ctx.fill(CGRect(x: 86, y: 118, width: w - 172, height: h - 236))
            UIColor(red: 0.93, green: 0.78, blue: 0.20, alpha: 1).setFill()
            ctx.fill(CGRect(x: 112, y: 154, width: w - 224, height: h - 308))
        }
    }

    private func cardWithBackgroundFringe(_ w: Int, _ h: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            UIColor(red: 0.16, green: 0.15, blue: 0.13, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

            UIColor(red: 0.86, green: 0.87, blue: 0.89, alpha: 1).setFill()
            ctx.fill(CGRect(x: 24, y: 24, width: w - 48, height: h - 48))
            UIColor(red: 0.95, green: 0.63, blue: 0.18, alpha: 1).setFill()
            ctx.fill(CGRect(x: 58, y: 68, width: w - 116, height: h - 136))
        }
    }

    private func cardWithBilateralDarkGutter(_ w: Int, _ h: Int, cardRect: CGRect) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            UIColor(red: 0.13, green: 0.14, blue: 0.13, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            for y in stride(from: 0, to: h, by: 18) {
                let tone = CGFloat((y / 18) % 5) * 0.012
                UIColor(red: 0.11 + tone, green: 0.12 + tone, blue: 0.11 + tone, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: y, width: w, height: 7))
            }
            for x in stride(from: 0, to: w, by: 23) {
                let tone = CGFloat((x / 23) % 4) * 0.010
                UIColor(red: 0.15 + tone, green: 0.15 + tone, blue: 0.14 + tone, alpha: 1).setFill()
                ctx.fill(CGRect(x: x, y: 0, width: 5, height: h))
            }

            UIColor(red: 0.76, green: 0.78, blue: 0.78, alpha: 1).setFill()
            ctx.fill(cardRect)
            UIColor(red: 0.95, green: 0.62, blue: 0.18, alpha: 1).setFill()
            ctx.fill(cardRect.insetBy(dx: 42, dy: 58))
            UIColor(red: 0.12, green: 0.20, blue: 0.36, alpha: 1).setFill()
            ctx.fill(cardRect.insetBy(dx: 88, dy: 140))
        }
    }

    private func cardWithRightEdgeBlackPrintOnDarkTable(_ w: Int, _ h: Int, cardRect: CGRect) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            UIColor(red: 0.12, green: 0.13, blue: 0.12, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            for y in stride(from: 0, to: h, by: 21) {
                let tone = CGFloat((y / 21) % 4) * 0.012
                UIColor(red: 0.10 + tone, green: 0.11 + tone, blue: 0.10 + tone, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: y, width: w, height: 8))
            }

            UIColor(red: 0.92, green: 0.90, blue: 0.82, alpha: 1).setFill()
            ctx.fill(cardRect)
            UIColor(red: 0.92, green: 0.84, blue: 0.22, alpha: 1).setFill()
            ctx.fill(cardRect.insetBy(dx: 34, dy: 58))
            UIColor(red: 0.96, green: 0.96, blue: 0.92, alpha: 1).setFill()
            ctx.fill(CGRect(x: cardRect.minX + 54, y: cardRect.minY + 74, width: cardRect.width - 108, height: 220))

            UIColor(red: 0.02, green: 0.02, blue: 0.02, alpha: 1).setFill()
            for row in 0 ..< 5 {
                ctx.fill(CGRect(
                    x: cardRect.maxX - 132,
                    y: cardRect.maxY - 246 + CGFloat(row * 34),
                    width: 104,
                    height: 13
                ))
            }
            ctx.fill(CGRect(x: cardRect.maxX - 82, y: cardRect.maxY - 92, width: 58, height: 30))
        }
    }

    private func cardWithRightTableSliver(_ w: Int, _ h: Int, cardRect: CGRect) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            UIColor(red: 0.55, green: 0.34, blue: 0.16, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

            UIColor(red: 0.88, green: 0.88, blue: 0.84, alpha: 1).setFill()
            ctx.fill(cardRect)
            UIColor(red: 0.12, green: 0.24, blue: 0.62, alpha: 1).setFill()
            ctx.fill(cardRect.insetBy(dx: 34, dy: 42))
            UIColor(red: 0.93, green: 0.72, blue: 0.24, alpha: 1).setFill()
            ctx.fill(cardRect.insetBy(dx: 64, dy: 96))
        }
    }

    private func warmPrintedCardOnWood(_ w: Int, _ h: Int, cardRect: CGRect) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { ctx in
            UIColor(red: 0.58, green: 0.39, blue: 0.18, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            for y in stride(from: 0, to: h, by: 19) {
                let tone = CGFloat((y / 19) % 5) * 0.018
                UIColor(red: 0.52 + tone, green: 0.34 + tone, blue: 0.15 + tone, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: y, width: w, height: 7))
            }

            UIColor(red: 0.95, green: 0.69, blue: 0.18, alpha: 1).setFill()
            ctx.fill(cardRect)
            UIColor(red: 0.78, green: 0.45, blue: 0.10, alpha: 1).setFill()
            ctx.fill(CGRect(x: cardRect.minX, y: cardRect.maxY - 94, width: cardRect.width, height: 94))
            UIColor(red: 0.90, green: 0.92, blue: 0.88, alpha: 1).setFill()
            ctx.fill(cardRect.insetBy(dx: 28, dy: 34))
            UIColor(red: 0.13, green: 0.16, blue: 0.17, alpha: 1).setFill()
            ctx.fill(cardRect.insetBy(dx: 72, dy: 116))
        }
    }

    /// Renders an image's alpha into a top-left-origin byte grid.
    private func alphaGrid(_ image: UIImage) -> (a: [UInt8], w: Int, h: Int) {
        let cg = image.cgImage!
        let w = cg.width, h = cg.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(
            data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (bytes, w, h)
    }

    private func alphaBounds(_ rgba: [UInt8], width: Int, height: Int, threshold: UInt8 = 8) -> CGRect? {
        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1
        for y in 0 ..< height {
            for x in 0 ..< width {
                let alpha = rgba[(y * width + x) * 4 + 3]
                guard alpha > threshold else { continue }
                minX = min(minX, x)
                minY = min(minY, y)
                maxX = max(maxX, x)
                maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(
            x: CGFloat(minX),
            y: CGFloat(minY),
            width: CGFloat(maxX - minX + 1),
            height: CGFloat(maxY - minY + 1)
        )
    }

    func testRawCutoutIsFilledRoundedRect() {
        guard let cutout = CardMatteService.makeCutout(from: solidCard(600, 840), holderType: .raw) else {
            return XCTFail("makeCutout returned nil (must work without a Neural Engine matte)")
        }
        XCTAssertEqual(cutout.cornerRadiusFraction, CardMatteService.cornerRadiusFraction, accuracy: 0.0001)

        let (a, w, h) = self.alphaGrid(cutout.image)
        func alpha(_ x: Int, _ y: Int) -> UInt8 {
            a[(y * w + x) * 4 + 3]
        }

        // Body fully opaque (no holes / missing pieces).
        XCTAssertGreaterThan(alpha(w / 2, h / 2), 250)
        XCTAssertGreaterThan(alpha(w / 2, 4), 250) // top-edge middle is opaque
        // Corner is transparent (rounded silhouette).
        XCTAssertLessThan(alpha(1, 1), 10)
    }

    func testCoarseSegmentationPolygonIsNotUsedAsFinalMatte() throws {
        let image = self.solidCard(400, 560)
        let simplifiedHexagon = [
            CGPoint(x: 0.28, y: 0.12),
            CGPoint(x: 0.72, y: 0.12),
            CGPoint(x: 0.84, y: 0.50),
            CGPoint(x: 0.72, y: 0.88),
            CGPoint(x: 0.28, y: 0.88),
            CGPoint(x: 0.16, y: 0.50)
        ]

        let cutout = try XCTUnwrap(
            CardMatteService.makeCutout(
                from: image,
                holderType: .raw,
                segmentationPolygon: simplifiedHexagon
            )
        )

        XCTAssertGreaterThan(
            cutout.image.size.width,
            350,
            "A 6-point coarse polygon must be ignored instead of shrinking the cutout and risking border loss."
        )
        XCTAssertGreaterThan(cutout.image.size.height, 500)
    }

    /// Regression for the reported defect: when the card sits a few degrees
    /// skewed in the rectified frame, the rounded-QUAD cutout must FOLLOW the
    /// card's actual corners (no border clipped) rather than cut an axis-aligned
    /// rectangle that eats the protruding corner.
    func testQuadCutoutFollowsRotatedCornersWithoutClipping() throws {
        let w = 700, h = 980
        let theta = 4.0 * Double.pi / 180.0
        let center = CGPoint(x: 0.5, y: 0.5)
        func rotate(_ p: CGPoint) -> CGPoint {
            let dx = p.x - center.x, dy = p.y - center.y
            return CGPoint(
                x: center.x + dx * CGFloat(cos(theta)) - dy * CGFloat(sin(theta)),
                y: center.y + dx * CGFloat(sin(theta)) + dy * CGFloat(cos(theta))
            )
        }
        let quad = CardQuad(
            topLeft: rotate(CGPoint(x: 0.1, y: 0.1)), topRight: rotate(CGPoint(x: 0.9, y: 0.1)),
            bottomRight: rotate(CGPoint(x: 0.9, y: 0.9)), bottomLeft: rotate(CGPoint(x: 0.1, y: 0.9))
        )
        guard let cutout = CardMatteService.makeCutout(
            from: solidCard(w, h), cornerRadiusFraction: 0.05, preciseCorners: quad
        ) else { return XCTFail("quad cutout returned nil") }
        let maxTransparentPadding = Int(CardMatteService.cutoutPaddingPx * 2) + 1
        XCTAssertLessThanOrEqual(
            cutout.image.cgImage?.width ?? w,
            w + maxTransparentPadding,
            "cutout may keep only tiny transparent padding, never a visible gutter"
        )
        XCTAssertLessThanOrEqual(
            cutout.image.cgImage?.height ?? h,
            h + maxTransparentPadding,
            "cutout may keep only tiny transparent padding, never a visible gutter"
        )

        let (a, cw, ch) = self.alphaGrid(cutout.image)
        func alpha(_ x: Int, _ y: Int) -> UInt8 {
            a[(min(max(y, 0), ch - 1) * cw + min(max(x, 0), cw - 1)) * 4 + 3]
        }

        // Center is opaque.
        XCTAssertGreaterThan(alpha(cw / 2, ch / 2), 250)
        // The cropped texture still has transparent rounded corners.
        XCTAssertLessThan(alpha(cw - 2, 2), 10, "bbox corner outside the card must be transparent")
    }

    func testTransparentPixelsAreDefringedFromCardNotTable() throws {
        let w = 700, h = 980
        let quad = CardQuad(
            topLeft: CGPoint(x: 0.12, y: 0.12),
            topRight: CGPoint(x: 0.88, y: 0.12),
            bottomRight: CGPoint(x: 0.88, y: 0.88),
            bottomLeft: CGPoint(x: 0.12, y: 0.88)
        )
        guard let cutout = CardMatteService.makeCutout(
            from: cardOnTable(w, h, quad: quad), cornerRadiusFraction: 0.05, preciseCorners: quad
        ) else { return XCTFail("quad cutout returned nil") }

        let (rgba, cw, _) = self.alphaGrid(cutout.image)
        let i = (1 * cw + 1) * 4
        let a = rgba[i + 3]

        XCTAssertLessThan(a, 10, "corner should remain transparent")
        XCTAssertGreaterThan(cutout.metrics.alphaBBoxAspect, 0.70)
        XCTAssertLessThan(cutout.metrics.rgbContaminationScore, 0.035)
    }

    #if DEBUG
    func testLargeTransparentPixelsUseNearestCardEdgeRGB() throws {
        let w = 1503
        let h = 2100
        let card = CGRect(x: 100, y: 126, width: 1303, height: 1848)
        let radius = 92.0
        let table = (r: UInt8(142), g: UInt8(86), b: UInt8(38))
        let edge = (r: UInt8(236), g: UInt8(238), b: UInt8(230))
        let center = (r: UInt8(216), g: UInt8(38), b: UInt8(22))

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        var alpha = [UInt8](repeating: 0, count: w * h)

        func insideRoundedCard(_ x: Int, _ y: Int) -> Bool {
            let px = Double(x) + 0.5
            let py = Double(y) + 0.5
            guard px >= card.minX, px < card.maxX, py >= card.minY, py < card.maxY else { return false }
            let cx = px < card.minX + radius ? card.minX + radius :
                (px >= card.maxX - radius ? card.maxX - radius : px)
            let cy = py < card.minY + radius ? card.minY + radius :
                (py >= card.maxY - radius ? card.maxY - radius : py)
            let dx = px - cx
            let dy = py - cy
            return dx * dx + dy * dy <= radius * radius
        }

        for y in 0 ..< h {
            for x in 0 ..< w {
                let idx = y * w + x
                let o = idx * 4
                if insideRoundedCard(x, y) {
                    alpha[idx] = 255
                    let inBorder = Double(x) < card.minX + 116 ||
                        Double(x) >= card.maxX - 116 ||
                        Double(y) < card.minY + 116 ||
                        Double(y) >= card.maxY - 116
                    let color = inBorder ? edge : center
                    rgba[o] = color.r
                    rgba[o + 1] = color.g
                    rgba[o + 2] = color.b
                    rgba[o + 3] = 255
                } else {
                    rgba[o] = table.r
                    rgba[o + 1] = table.g
                    rgba[o + 2] = table.b
                    rgba[o + 3] = 0
                }
            }
        }

        let transparentCorner = (Int(card.minX) + 8, Int(card.minY) + 8)
        let cornerIdx = transparentCorner.1 * w + transparentCorner.0
        XCTAssertEqual(alpha[cornerIdx], 0, "sample must sit outside the rounded card corner")

        CardMatteService.debugDefringeRGBForTests(&rgba, alpha: alpha, width: w, height: h)

        let corner = cornerIdx * 4
        XCTAssertEqual(rgba[corner + 3], 0, "defringe must not change alpha")
        XCTAssertGreaterThan(rgba[corner], 220)
        XCTAssertGreaterThan(rgba[corner + 1], 220)
        XCTAssertGreaterThan(rgba[corner + 2], 210)

        let centerIdx = (Int(card.midY) * w + Int(card.midX)) * 4
        XCTAssertEqual(rgba[centerIdx], center.r)
        XCTAssertEqual(rgba[centerIdx + 1], center.g)
        XCTAssertEqual(rgba[centerIdx + 2], center.b)
    }
    #endif

    func testSegmentationPolygonCutoutFollowsOuterContour() throws {
        let w = 700, h = 980
        let polygon = [
            CGPoint(x: 0.14, y: 0.10),
            CGPoint(x: 0.86, y: 0.10),
            CGPoint(x: 0.90, y: 0.14),
            CGPoint(x: 0.90, y: 0.86),
            CGPoint(x: 0.86, y: 0.90),
            CGPoint(x: 0.14, y: 0.90),
            CGPoint(x: 0.10, y: 0.86),
            CGPoint(x: 0.10, y: 0.14)
        ]
        let quad = CardQuad(
            topLeft: CGPoint(x: 0.10, y: 0.10),
            topRight: CGPoint(x: 0.90, y: 0.10),
            bottomRight: CGPoint(x: 0.90, y: 0.90),
            bottomLeft: CGPoint(x: 0.10, y: 0.90)
        )

        guard let cutout = CardMatteService.makeCutout(
            from: cardOnTable(w, h, quad: quad),
            cornerRadiusFraction: 0.04,
            preciseCorners: nil,
            segmentationPolygon: polygon
        ) else { return XCTFail("segmentation polygon cutout returned nil") }

        let (rgba, cw, ch) = self.alphaGrid(cutout.image)
        func alpha(_ x: Int, _ y: Int) -> UInt8 {
            rgba[(min(max(y, 0), ch - 1) * cw + min(max(x, 0), cw - 1)) * 4 + 3]
        }

        XCTAssertGreaterThan(alpha(cw / 2, ch / 2), 250)
        XCTAssertLessThan(alpha(1, 1), 16, "polygon corner outside the physical card must stay transparent")
        XCTAssertGreaterThan(cutout.metrics.alphaBBoxAspect, 0.70)
        XCTAssertLessThan(cutout.metrics.alphaBBoxAspect, 0.73)
        XCTAssertLessThan(cutout.metrics.rgbContaminationScore, 0.035)
    }

    func testSegmentationPolygonSlightlyInsideOneSideRecoversVisibleBorder() throws {
        let w = 720, h = 1008
        let actualRect = CGRect(x: 82, y: 110, width: 558, height: 782)
        let actualQuad = CardQuad(
            topLeft: CGPoint(x: actualRect.minX / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            topRight: CGPoint(x: actualRect.maxX / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            bottomRight: CGPoint(x: actualRect.maxX / CGFloat(w), y: actualRect.maxY / CGFloat(h)),
            bottomLeft: CGPoint(x: actualRect.minX / CGFloat(w), y: actualRect.maxY / CGFloat(h))
        )
        let insetRight = actualRect.maxX - 8
        let radius: CGFloat = 18
        let polygon = [
            CGPoint(x: (actualRect.minX + radius) / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            CGPoint(x: (insetRight - radius) / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            CGPoint(x: insetRight / CGFloat(w), y: (actualRect.minY + radius) / CGFloat(h)),
            CGPoint(x: insetRight / CGFloat(w), y: (actualRect.maxY - radius) / CGFloat(h)),
            CGPoint(x: (insetRight - radius) / CGFloat(w), y: actualRect.maxY / CGFloat(h)),
            CGPoint(x: (actualRect.minX + radius) / CGFloat(w), y: actualRect.maxY / CGFloat(h)),
            CGPoint(x: actualRect.minX / CGFloat(w), y: (actualRect.maxY - radius) / CGFloat(h)),
            CGPoint(x: actualRect.minX / CGFloat(w), y: (actualRect.minY + radius) / CGFloat(h))
        ]

        let cutout = try XCTUnwrap(CardMatteService.makeCutout(
            from: cardOnTable(w, h, quad: actualQuad),
            cornerRadiusFraction: 0.04,
            preciseCorners: nil,
            segmentationPolygon: polygon,
            boundaryRefinement: .interactive
        ))

        XCTAssertGreaterThanOrEqual(
            cutout.metrics.alphaBounds.maxX,
            actualRect.maxX - 3,
            "A point-mask that is slightly inside one side must recover the visible physical card edge."
        )
        XCTAssertLessThanOrEqual(
            cutout.metrics.backgroundSliverScore,
            0.0025,
            "Expanding a segmentation polygon must not trade border recovery for table rebarba."
        )
    }

    func testAngledSegmentationPolygonSlightlyInsideOneSideRecoversVisibleBorder() throws {
        let w = 720, h = 1008
        let actualQuad = CardQuad(
            topLeft: CGPoint(x: 86 / CGFloat(w), y: 138 / CGFloat(h)),
            topRight: CGPoint(x: 628 / CGFloat(w), y: 104 / CGFloat(h)),
            bottomRight: CGPoint(x: 650 / CGFloat(w), y: 888 / CGFloat(h)),
            bottomLeft: CGPoint(x: 74 / CGFloat(w), y: 914 / CGFloat(h))
        )
        let pts = actualQuad.scaled(to: CGSize(width: w, height: h))
        let tl = pts[0], tr = pts[1], br = pts[2], bl = pts[3]
        func lerp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
            CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
        func inwardRight(_ p: CGPoint, _ t: CGFloat) -> CGPoint {
            let leftEdge = lerp(tl, bl, t)
            return CGPoint(
                x: p.x + (leftEdge.x - p.x) * 0.020,
                y: p.y + (leftEdge.y - p.y) * 0.020
            )
        }

        let radiusT: CGFloat = 0.055
        let polygonPx = [
            lerp(tl, tr, radiusT),
            inwardRight(lerp(tl, tr, 1 - radiusT), radiusT),
            inwardRight(lerp(tr, br, radiusT), radiusT),
            inwardRight(lerp(tr, br, 1 - radiusT), 1 - radiusT),
            inwardRight(lerp(br, bl, radiusT), 1 - radiusT),
            lerp(br, bl, 1 - radiusT),
            lerp(bl, tl, radiusT),
            lerp(bl, tl, 1 - radiusT)
        ]
        let polygon = polygonPx.map {
            CGPoint(x: $0.x / CGFloat(w), y: $0.y / CGFloat(h))
        }

        let cutout = try XCTUnwrap(CardMatteService.makeCutout(
            from: cardOnTable(w, h, quad: actualQuad),
            cornerRadiusFraction: 0.04,
            preciseCorners: nil,
            segmentationPolygon: polygon,
            boundaryRefinement: .interactive
        ))

        XCTAssertGreaterThanOrEqual(
            cutout.metrics.alphaBounds.maxX,
            CGFloat(650 - 3),
            "A point-mask on an angled card must recover the true visible right edge before cleanup."
        )
        XCTAssertLessThanOrEqual(
            cutout.metrics.alphaBounds.minX,
            CGFloat(74 + 3),
            "Right-edge recovery must not shift the whole angled card away from its opposite edge."
        )
        XCTAssertLessThanOrEqual(
            cutout.metrics.backgroundSliverScore,
            0.0025,
            "Recovering an angled segmentation contour must not preserve table pixels as opaque alpha."
        )
    }

    func testConnectedBackgroundFringeIsRemovedFromOpaqueCardArea() throws {
        let w = 700, h = 980
        let outerCanvasQuad = CardQuad(
            topLeft: CGPoint(x: 0.02, y: 0.02),
            topRight: CGPoint(x: 0.98, y: 0.02),
            bottomRight: CGPoint(x: 0.98, y: 0.98),
            bottomLeft: CGPoint(x: 0.02, y: 0.98)
        )

        guard let cutout = CardMatteService.makeCutout(
            from: cardWithBackgroundFringe(w, h),
            cornerRadiusFraction: 0.04,
            preciseCorners: outerCanvasQuad
        ) else { return XCTFail("quad cutout returned nil") }

        let (rgba, cw, ch) = self.alphaGrid(cutout.image)
        func alpha(_ x: Int, _ y: Int) -> UInt8 {
            rgba[(min(max(y, 0), ch - 1) * cw + min(max(x, 0), cw - 1)) * 4 + 3]
        }

        XCTAssertLessThan(alpha(1, 1), 10, "rounded crop corner should remain transparent")
        XCTAssertGreaterThan(alpha(cw / 2, ch / 2), 250, "card interior must stay opaque")
        XCTAssertGreaterThan(cutout.image.size.width, CGFloat(w) * 0.92, "visual geometry crop should stay stable while alpha removes fringe")

        let bounds = try XCTUnwrap(self.alphaBounds(rgba, width: cw, height: ch))
        XCTAssertLessThanOrEqual(bounds.minX, 4, "cutout PNG crop should hug the cleaned alpha, not keep old table gutter")
        XCTAssertGreaterThanOrEqual(bounds.maxX, CGFloat(cw - 4), "cutout PNG crop should hug the cleaned alpha on the trailing edge")
    }

    func testLargeBilateralBackgroundRingIsRemovedBeforeViewer() throws {
        let w = 1503, h = 2100
        let cardHeight: CGFloat = 1900
        let cardWidth = cardHeight * PerspectiveRectifier.canonicalCardAspect
        let cardRect = CGRect(
            x: (CGFloat(w) - cardWidth) / 2,
            y: (CGFloat(h) - cardHeight) / 2,
            width: cardWidth,
            height: cardHeight
        )
        let overWideCanvasQuad = PerspectiveRectifier.destinationQuad(margin: PerspectiveRectifier.gutterMargin)

        guard let cutout = CardMatteService.makeCutout(
            from: cardWithBilateralDarkGutter(w, h, cardRect: cardRect),
            cornerRadiusFraction: 0.04,
            preciseCorners: overWideCanvasQuad
        ) else { return XCTFail("quad cutout returned nil") }

        let (rgba, cw, ch) = self.alphaGrid(cutout.image)
        let edgeBand = max(12, Int(Double(min(cw, ch)) * 0.06))
        var opaqueEdge = 0
        var darkBackgroundPixels = 0
        for y in 0 ..< ch {
            for x in 0 ..< cw where min(x, cw - 1 - x, y, ch - 1 - y) <= edgeBand {
                let i = (y * cw + x) * 4
                guard rgba[i + 3] > 192 else { continue }
                opaqueEdge += 1
                let r = Double(rgba[i]) / 255.0
                let g = Double(rgba[i + 1]) / 255.0
                let b = Double(rgba[i + 2]) / 255.0
                if abs(r - 0.13) < 0.06, abs(g - 0.14) < 0.06, abs(b - 0.13) < 0.06 {
                    darkBackgroundPixels += 1
                }
            }
        }

        XCTAssertLessThan(
            Double(darkBackgroundPixels) / Double(max(1, opaqueEdge)),
            0.005,
            "Scene-like dark table gutter must be cleared before the 3D viewer."
        )
        XCTAssertLessThanOrEqual(cutout.metrics.backgroundSliverScore, 0.0025)
        XCTAssertEqual(cutout.metrics.alphaBBoxAspect, PerspectiveRectifier.canonicalCardAspect, accuracy: 0.006)
    }

    func testDarkPrintedTextNearEdgeIsNotTrimmedAsDarkTable() throws {
        let w = 720, h = 1008
        let cardRect = CGRect(x: 82, y: 110, width: 558, height: 782)
        let detectedTooWide = CardQuad(
            topLeft: CGPoint(x: (cardRect.minX - 10) / CGFloat(w), y: cardRect.minY / CGFloat(h)),
            topRight: CGPoint(x: (cardRect.maxX + 34) / CGFloat(w), y: cardRect.minY / CGFloat(h)),
            bottomRight: CGPoint(x: (cardRect.maxX + 34) / CGFloat(w), y: cardRect.maxY / CGFloat(h)),
            bottomLeft: CGPoint(x: (cardRect.minX - 10) / CGFloat(w), y: cardRect.maxY / CGFloat(h))
        )

        let cutout = try XCTUnwrap(CardMatteService.makeCutout(
            from: cardWithRightEdgeBlackPrintOnDarkTable(w, h, cardRect: cardRect),
            cornerRadiusFraction: 0.04,
            preciseCorners: detectedTooWide,
            boundaryRefinement: .interactive
        ))

        let (rgba, cw, ch) = self.alphaGrid(cutout.image)
        let xRange = Int(Double(cw) * 0.70) ..< Int(Double(cw) * 0.96)
        let yRange = Int(Double(ch) * 0.66) ..< Int(Double(ch) * 0.92)
        var darkInk = 0
        var transparentInk = 0
        for y in yRange {
            for x in xRange {
                let i = (y * cw + x) * 4
                let isDarkInk = rgba[i] < 44 && rgba[i + 1] < 44 && rgba[i + 2] < 44
                guard isDarkInk else { continue }
                darkInk += 1
                if rgba[i + 3] < 192 {
                    transparentInk += 1
                }
            }
        }

        XCTAssertGreaterThan(darkInk, 120, "fixture must include right-edge dark print.")
        XCTAssertLessThan(
            Double(transparentInk) / Double(max(1, darkInk)),
            0.01,
            "Dark printed text near the edge is card texture, not removable table background."
        )
    }

    func testOpaqueTableSliverOnEdgeIsRemovedBeforeViewer() throws {
        let w = 720, h = 1008
        let cardRect = CGRect(x: 92, y: 96, width: 500, height: 700)
        let detectedTooWide = CardQuad(
            topLeft: CGPoint(x: cardRect.minX / CGFloat(w), y: cardRect.minY / CGFloat(h)),
            topRight: CGPoint(x: (cardRect.maxX + 28) / CGFloat(w), y: cardRect.minY / CGFloat(h)),
            bottomRight: CGPoint(x: (cardRect.maxX + 28) / CGFloat(w), y: cardRect.maxY / CGFloat(h)),
            bottomLeft: CGPoint(x: cardRect.minX / CGFloat(w), y: cardRect.maxY / CGFloat(h))
        )

        guard let cutout = CardMatteService.makeCutout(
            from: cardWithRightTableSliver(w, h, cardRect: cardRect),
            cornerRadiusFraction: 0.04,
            preciseCorners: detectedTooWide
        ) else { return XCTFail("quad cutout returned nil") }

        let (rgba, cw, ch) = self.alphaGrid(cutout.image)
        var opaqueEdge = 0
        var tablePixels = 0
        for y in 0 ..< ch {
            for x in max(0, cw - 44) ..< cw {
                let i = (y * cw + x) * 4
                guard rgba[i + 3] > 192 else { continue }
                opaqueEdge += 1
                let r = Double(rgba[i]) / 255.0
                let g = Double(rgba[i + 1]) / 255.0
                let b = Double(rgba[i + 2]) / 255.0
                if abs(r - 0.55) < 0.08, abs(g - 0.34) < 0.08, abs(b - 0.16) < 0.08 {
                    tablePixels += 1
                }
            }
        }

        XCTAssertLessThan(
            Double(tablePixels) / Double(max(1, opaqueEdge)),
            0.005,
            "A small connected wood/table sliver should be alpha-cleared, not merely reported."
        )
        XCTAssertLessThanOrEqual(cutout.metrics.backgroundSliverScore, 0.0025)
        XCTAssertEqual(cutout.metrics.alphaBounds.width, cardRect.width, accuracy: 4)
    }

    func testWarmPrintedCardOnWoodIsPreservedDuringBackgroundCleanup() throws {
        let w = 720, h = 1008
        let cardRect = CGRect(x: 82, y: 110, width: 558, height: 782)
        let detectedSlightlyWide = CardQuad(
            topLeft: CGPoint(x: (cardRect.minX - 18) / CGFloat(w), y: (cardRect.minY - 10) / CGFloat(h)),
            topRight: CGPoint(x: (cardRect.maxX + 18) / CGFloat(w), y: (cardRect.minY - 10) / CGFloat(h)),
            bottomRight: CGPoint(x: (cardRect.maxX + 18) / CGFloat(w), y: (cardRect.maxY + 10) / CGFloat(h)),
            bottomLeft: CGPoint(x: (cardRect.minX - 18) / CGFloat(w), y: (cardRect.maxY + 10) / CGFloat(h))
        )

        let cutout = try XCTUnwrap(CardMatteService.makeCutout(
            from: warmPrintedCardOnWood(w, h, cardRect: cardRect),
            cornerRadiusFraction: 0.04,
            preciseCorners: detectedSlightlyWide
        ))

        let (rgba, cw, ch) = self.alphaGrid(cutout.image)
        var checked = 0
        var transparent = 0
        let xRange = Int(Double(cw) * 0.16) ..< Int(Double(cw) * 0.84)
        let yRange = Int(Double(ch) * 0.76) ..< Int(Double(ch) * 0.94)
        for y in yRange {
            for x in xRange {
                checked += 1
                if rgba[(y * cw + x) * 4 + 3] < 192 {
                    transparent += 1
                }
            }
        }

        XCTAssertLessThan(
            Double(transparent) / Double(max(1, checked)),
            0.001,
            "Warm/yellow printed card content must not be trimmed as wood-table background."
        )
        XCTAssertGreaterThan(cutout.metrics.alphaBounds.width, cardRect.width - 8)
        XCTAssertGreaterThan(cutout.metrics.alphaBounds.height, cardRect.height - 8)
    }

    func testInternalArtworkRectangleCannotShrinkPhysicalCardBoundary() throws {
        let w = 700, h = 980
        let theta = 4.0 * Double.pi / 180.0
        let center = CGPoint(x: 0.5, y: 0.5)
        func rotate(_ p: CGPoint) -> CGPoint {
            let dx = p.x - center.x, dy = p.y - center.y
            return CGPoint(
                x: center.x + dx * CGFloat(cos(theta)) - dy * CGFloat(sin(theta)),
                y: center.y + dx * CGFloat(sin(theta)) + dy * CGFloat(cos(theta))
            )
        }
        let quad = CardQuad(
            topLeft: rotate(CGPoint(x: 0.1, y: 0.1)),
            topRight: rotate(CGPoint(x: 0.9, y: 0.1)),
            bottomRight: rotate(CGPoint(x: 0.9, y: 0.9)),
            bottomLeft: rotate(CGPoint(x: 0.1, y: 0.9))
        )

        guard let cutout = CardMatteService.makeCutout(
            from: cardWithStrongInternalRectangle(w, h),
            cornerRadiusFraction: 0.05,
            preciseCorners: quad
        ) else { return XCTFail("quad cutout returned nil") }

        XCTAssertGreaterThan(cutout.image.size.width, CGFloat(w) * 0.84)
        XCTAssertGreaterThan(cutout.image.size.height, CGFloat(h) * 0.80)
    }

    func testQuadCutoutAppliesTinySafetyOutsetForInwardBoundary() throws {
        let w = 700, h = 980
        let slightlyInside = CardQuad(
            topLeft: CGPoint(x: 0.104, y: 0.104),
            topRight: CGPoint(x: 0.896, y: 0.104),
            bottomRight: CGPoint(x: 0.896, y: 0.896),
            bottomLeft: CGPoint(x: 0.104, y: 0.896)
        )

        guard let cutout = CardMatteService.makeCutout(
            from: solidCard(w, h),
            cornerRadiusFraction: 0.05,
            preciseCorners: slightlyInside
        ) else { return XCTFail("quad cutout returned nil") }

        XCTAssertGreaterThan(cutout.metrics.alphaBounds.width, CGFloat(w) * 0.792)
        XCTAssertGreaterThan(cutout.metrics.alphaBounds.height, CGFloat(h) * 0.792)
    }

    func testNarrowPreciseBoundaryExpandsInsteadOfEatingSideBorder() throws {
        let w = 1503, h = 2100
        let narrowLikeRealScan = CardQuad(
            topLeft: CGPoint(x: 0.040, y: 0.025),
            topRight: CGPoint(x: 0.960, y: 0.025),
            bottomRight: CGPoint(x: 0.960, y: 0.975),
            bottomLeft: CGPoint(x: 0.040, y: 0.975)
        )

        guard let cutout = CardMatteService.makeCutout(
            from: solidCard(w, h),
            cornerRadiusFraction: 0.04,
            preciseCorners: narrowLikeRealScan
        ) else { return XCTFail("quad cutout returned nil") }

        XCTAssertEqual(
            cutout.metrics.alphaBBoxAspect,
            PerspectiveRectifier.canonicalCardAspect,
            accuracy: 0.004,
            "A slightly narrow final quad should expand back to card aspect instead of cropping a side border."
        )
        XCTAssertGreaterThan(cutout.image.size.width, 1420)
    }

    func testOuterEdgeScanRecoversCardWhenDetectedQuadIsInsidePhysicalBorder() throws {
        let w = 720, h = 1008
        let actualRect = CGRect(x: 80, y: 112, width: 560, height: 784)
        let actualQuad = CardQuad(
            topLeft: CGPoint(x: actualRect.minX / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            topRight: CGPoint(x: actualRect.maxX / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            bottomRight: CGPoint(x: actualRect.maxX / CGFloat(w), y: actualRect.maxY / CGFloat(h)),
            bottomLeft: CGPoint(x: actualRect.minX / CGFloat(w), y: actualRect.maxY / CGFloat(h))
        )
        let inwardQuad = CardQuad(
            topLeft: CGPoint(x: (actualRect.minX + 24) / CGFloat(w), y: (actualRect.minY + 32) / CGFloat(h)),
            topRight: CGPoint(x: (actualRect.maxX - 24) / CGFloat(w), y: (actualRect.minY + 32) / CGFloat(h)),
            bottomRight: CGPoint(x: (actualRect.maxX - 24) / CGFloat(w), y: (actualRect.maxY - 32) / CGFloat(h)),
            bottomLeft: CGPoint(x: (actualRect.minX + 24) / CGFloat(w), y: (actualRect.maxY - 32) / CGFloat(h))
        )

        guard let cutout = CardMatteService.makeCutout(
            from: cardOnTable(w, h, quad: actualQuad),
            cornerRadiusFraction: 0.04,
            preciseCorners: inwardQuad
        ) else { return XCTFail("quad cutout returned nil") }

        XCTAssertGreaterThanOrEqual(
            cutout.metrics.alphaBounds.width,
            actualRect.width - 8,
            "A clean but inward quad must be expanded to the visible physical card edge."
        )
        XCTAssertGreaterThanOrEqual(
            cutout.metrics.alphaBounds.height,
            actualRect.height - 8,
            "A clean but inward quad must preserve the full physical card height."
        )
        XCTAssertLessThanOrEqual(cutout.metrics.backgroundSliverScore, 0.0025)
    }

    func testOneSidedInwardBoundaryKeepsThePhysicalCardEdge() throws {
        let w = 720, h = 1008
        let actualRect = CGRect(x: 82, y: 110, width: 558, height: 782)
        let actualQuad = CardQuad(
            topLeft: CGPoint(x: actualRect.minX / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            topRight: CGPoint(x: actualRect.maxX / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            bottomRight: CGPoint(x: actualRect.maxX / CGFloat(w), y: actualRect.maxY / CGFloat(h)),
            bottomLeft: CGPoint(x: actualRect.minX / CGFloat(w), y: actualRect.maxY / CGFloat(h))
        )
        let rightEdgeInside = CardQuad(
            topLeft: actualQuad.topLeft,
            topRight: CGPoint(x: (actualRect.maxX - 18) / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            bottomRight: CGPoint(x: (actualRect.maxX - 18) / CGFloat(w), y: actualRect.maxY / CGFloat(h)),
            bottomLeft: actualQuad.bottomLeft
        )

        guard let cutout = CardMatteService.makeCutout(
            from: cardOnTable(w, h, quad: actualQuad),
            cornerRadiusFraction: 0.04,
            preciseCorners: rightEdgeInside
        ) else { return XCTFail("quad cutout returned nil") }

        XCTAssertGreaterThanOrEqual(
            cutout.metrics.alphaBounds.maxX,
            actualRect.maxX - 8,
            "A single inward side must not become the final cut line; preserve the visible card edge first."
        )
        XCTAssertLessThanOrEqual(
            cutout.metrics.backgroundSliverScore,
            0.0025,
            "Preserving a side edge must still avoid carrying table pixels into the viewer."
        )
    }

    func testSubtleOneSidedInwardBoundaryStillRecoversMissingSideBorder() throws {
        let w = 720, h = 1008
        let actualRect = CGRect(x: 82, y: 110, width: 558, height: 782)
        let actualQuad = CardQuad(
            topLeft: CGPoint(x: actualRect.minX / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            topRight: CGPoint(x: actualRect.maxX / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            bottomRight: CGPoint(x: actualRect.maxX / CGFloat(w), y: actualRect.maxY / CGFloat(h)),
            bottomLeft: CGPoint(x: actualRect.minX / CGFloat(w), y: actualRect.maxY / CGFloat(h))
        )
        let subtlyInsideRight = CardQuad(
            topLeft: actualQuad.topLeft,
            topRight: CGPoint(x: (actualRect.maxX - 6) / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            bottomRight: CGPoint(x: (actualRect.maxX - 6) / CGFloat(w), y: actualRect.maxY / CGFloat(h)),
            bottomLeft: actualQuad.bottomLeft
        )
        let subtlyInsideLeft = CardQuad(
            topLeft: CGPoint(x: (actualRect.minX + 6) / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            topRight: actualQuad.topRight,
            bottomRight: actualQuad.bottomRight,
            bottomLeft: CGPoint(x: (actualRect.minX + 6) / CGFloat(w), y: actualRect.maxY / CGFloat(h))
        )

        let rightCutout = try XCTUnwrap(CardMatteService.makeCutout(
            from: cardOnTable(w, h, quad: actualQuad),
            cornerRadiusFraction: 0.04,
            preciseCorners: subtlyInsideRight,
            boundaryRefinement: .interactive
        ))
        XCTAssertGreaterThanOrEqual(
            rightCutout.metrics.alphaBounds.maxX,
            actualRect.maxX - 2,
            "Even a barely inward right edge is visible in 3D and must be recovered."
        )
        XCTAssertLessThanOrEqual(rightCutout.metrics.backgroundSliverScore, 0.0025)

        let leftCutout = try XCTUnwrap(CardMatteService.makeCutout(
            from: cardOnTable(w, h, quad: actualQuad),
            cornerRadiusFraction: 0.04,
            preciseCorners: subtlyInsideLeft,
            boundaryRefinement: .interactive
        ))
        XCTAssertLessThanOrEqual(
            leftCutout.metrics.alphaBounds.minX,
            actualRect.minX + 2,
            "Even a barely inward left edge is visible in 3D and must be recovered."
        )
        XCTAssertLessThanOrEqual(leftCutout.metrics.backgroundSliverScore, 0.0025)
    }

    func testAngledOneSidedInwardBoundaryRecoversTheVisibleSideEdge() throws {
        let w = 720, h = 1008
        let actualQuad = CardQuad(
            topLeft: CGPoint(x: 86 / CGFloat(w), y: 138 / CGFloat(h)),
            topRight: CGPoint(x: 628 / CGFloat(w), y: 104 / CGFloat(h)),
            bottomRight: CGPoint(x: 650 / CGFloat(w), y: 888 / CGFloat(h)),
            bottomLeft: CGPoint(x: 74 / CGFloat(w), y: 914 / CGFloat(h))
        )
        let inwardRightQuad = CardQuad(
            topLeft: actualQuad.topLeft,
            topRight: CGPoint(x: 620 / CGFloat(w), y: 106 / CGFloat(h)),
            bottomRight: CGPoint(x: 640 / CGFloat(w), y: 886 / CGFloat(h)),
            bottomLeft: actualQuad.bottomLeft
        )

        let cutout = try XCTUnwrap(CardMatteService.makeCutout(
            from: cardOnTable(w, h, quad: actualQuad),
            cornerRadiusFraction: 0.04,
            preciseCorners: inwardRightQuad,
            boundaryRefinement: .interactive
        ))

        XCTAssertGreaterThanOrEqual(
            cutout.metrics.alphaBounds.maxX,
            CGFloat(650 - 2),
            "A slightly angled card cannot use the inward detected side as the final physical cut."
        )
        XCTAssertLessThanOrEqual(
            cutout.metrics.alphaBounds.minX,
            CGFloat(86 + 2),
            "Recovering the right edge should preserve the opposite visible side instead of shifting the card."
        )
        XCTAssertLessThanOrEqual(cutout.metrics.backgroundSliverScore, 0.0025)
    }

    func testOuterEdgeScanRecoversAggressivelyInwardBoundaryWithoutUsingTable() throws {
        let w = 720, h = 1008
        let actualRect = CGRect(x: 80, y: 112, width: 560, height: 784)
        let actualQuad = CardQuad(
            topLeft: CGPoint(x: actualRect.minX / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            topRight: CGPoint(x: actualRect.maxX / CGFloat(w), y: actualRect.minY / CGFloat(h)),
            bottomRight: CGPoint(x: actualRect.maxX / CGFloat(w), y: actualRect.maxY / CGFloat(h)),
            bottomLeft: CGPoint(x: actualRect.minX / CGFloat(w), y: actualRect.maxY / CGFloat(h))
        )
        let aggressivelyInwardQuad = CardQuad(
            topLeft: CGPoint(x: (actualRect.minX + 55) / CGFloat(w), y: (actualRect.minY + 76) / CGFloat(h)),
            topRight: CGPoint(x: (actualRect.maxX - 55) / CGFloat(w), y: (actualRect.minY + 76) / CGFloat(h)),
            bottomRight: CGPoint(x: (actualRect.maxX - 55) / CGFloat(w), y: (actualRect.maxY - 76) / CGFloat(h)),
            bottomLeft: CGPoint(x: (actualRect.minX + 55) / CGFloat(w), y: (actualRect.maxY - 76) / CGFloat(h))
        )

        guard let cutout = CardMatteService.makeCutout(
            from: cardOnTable(w, h, quad: actualQuad),
            cornerRadiusFraction: 0.04,
            preciseCorners: aggressivelyInwardQuad,
            boundaryRefinement: .interactive
        ) else { return XCTFail("quad cutout returned nil") }

        XCTAssertGreaterThanOrEqual(
            cutout.metrics.alphaBounds.width,
            actualRect.width - 10,
            "A strongly inward but visually plausible quad must recover the physical card width."
        )
        XCTAssertGreaterThanOrEqual(
            cutout.metrics.alphaBounds.height,
            actualRect.height - 10,
            "A strongly inward but visually plausible quad must recover the physical card height."
        )
        XCTAssertLessThanOrEqual(
            cutout.metrics.backgroundSliverScore,
            0.0025,
            "Recovering missing border must not trade the defect for visible table pixels."
        )
    }
}

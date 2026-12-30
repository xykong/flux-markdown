import CryptoKit
import Foundation
import PDFKit

guard CommandLine.arguments.count == 2,
      let pdfBytes = try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])),
      let document = PDFDocument(data: pdfBytes) else {
    fputs("Expected a readable issue-64 PDF path\n", stderr)
    exit(2)
}
let pdfSha256 = SHA256.hash(data: pdfBytes).map { String(format: "%02x", $0) }.joined()
var links: [[String: Any]] = []
var checkedSourceAnnotation: PDFAnnotation?
var checkedDestinationPoint: CGPoint?
var checkedTargetPage: PDFPage?

for index in 0..<document.pageCount {
    guard let page = document.page(at: index) else { exit(1) }
    for annotation in page.annotations where annotation.type == "Link" {
        let resolvedDestination: PDFDestination? = (annotation.action as? PDFActionGoTo)?.destination ?? annotation.destination
        guard let dest = resolvedDestination,
              let targetPage = dest.page else {
            fputs("Expected an internal equation-reference destination\n", stderr)
            exit(1)
        }
        let destination = document.index(for: targetPage)
        guard destination != NSNotFound,
              targetPage.bounds(for: .mediaBox).contains(dest.point) else {
            fputs("Equation-reference destination is outside the PDF\n", stderr)
            exit(1)
        }
        checkedSourceAnnotation = annotation
        checkedDestinationPoint = dest.point
        checkedTargetPage = targetPage
        let b = annotation.bounds
        links.append([
            "sourcePage": index + 1,
            "destinationPage": destination + 1,
            "annotationBounds": [b.origin.x, b.origin.y, b.size.width, b.size.height],
            "destinationPoint": [dest.point.x, dest.point.y],
        ])
    }
}
guard document.pageCount == 2, links.count == 1,
      links[0]["sourcePage"] as? Int == 2, links[0]["destinationPage"] as? Int == 2,
      let annotation = checkedSourceAnnotation,
      let destPoint = checkedDestinationPoint,
      let page2 = checkedTargetPage else {
    fputs("Issue-64 PDF page or equation-reference structure changed\n", stderr)
    exit(1)
}

// B16-18: Verify BOTH that the clickable annotation covers the M10 `(1)` reference AND that its
// GoTo destination lands near the M09 Pythagorean equation (strictly above M10, NOT M11 or margin)!
let mediaBox = page2.bounds(for: .mediaBox)
let pageHeight = mediaBox.height
let pageWidth = mediaBox.width

// Convert reviewed top-down candidate crop boxes from build-review-packet.py into PDFKit bottom-up coordinates:
//   M08 (matrix & piecewise):   top-down (x0: 134, y0: 325, x1: 460, y1: 381)
//   M09 (Pythagorean equation): top-down (x0: 244, y0: 432, x1: 540, y1: 465)
//   M10 (`(1)` reference):      top-down (x0: 170.5, y0: 476, x1: 193.2, y1: 503)
//   M11 (lower equation):       top-down (x0: 247, y0: 558, x1: 348, y1: 605)
func topDownToPDFKit(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) -> CGRect {
    CGRect(x: x0, y: pageHeight - y1, width: x1 - x0, height: y1 - y0)
}

let expectedM08Rect = topDownToPDFKit(134, 325, 460, 381)
let expectedM09Rect = topDownToPDFKit(244, 432, 540, 465)
let expectedM10Rect = topDownToPDFKit(170.5, 476, 193.2, 503)
let expectedM11Rect = topDownToPDFKit(247, 558, 348, 605)

// B20-19, B21-26 & B22-58: Render a clipped PDF region onto a bitmap and measure BOTH foreground
// ink relative to local perimeter background AND horizontal foreground/background stroke transitions
// so solid filled rectangles, uniform tinted pages, and remote-ink/blank-landing fakes are rejected!
struct RegionContrastStats {
    let foregroundPixels: Int
    let backgroundPixels: Int
    let maxHorizontalTransitions: Int
    let bgR: Int
    let bgG: Int
    let bgB: Int
}

func measureLocalContrast(
    on page: PDFPage,
    in pdfRect: CGRect,
    scale: CGFloat = 2.0,
    backgroundRGB: (Int, Int, Int)? = nil
) -> RegionContrastStats {
    let clamped = pdfRect.intersection(mediaBox)
    guard !clamped.isNull && clamped.width >= 1.0 && clamped.height >= 1.0 else {
        return RegionContrastStats(foregroundPixels: 0, backgroundPixels: 0, maxHorizontalTransitions: 0, bgR: 255, bgG: 255, bgB: 255)
    }
    let pxW = max(2, Int(ceil(clamped.width * scale)))
    let pxH = max(2, Int(ceil(clamped.height * scale)))
    let bytesPerRow = pxW * 4
    var pixels = [UInt8](repeating: 255, count: pxH * bytesPerRow)
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else {
        return RegionContrastStats(foregroundPixels: 0, backgroundPixels: 0, maxHorizontalTransitions: 0, bgR: 255, bgG: 255, bgB: 255)
    }
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let rendered = pixels.withUnsafeMutableBytes { buf -> Bool in
        guard let base = buf.baseAddress,
              let ctx = CGContext(
                  data: base,
                  width: pxW,
                  height: pxH,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: cs,
                  bitmapInfo: bitmapInfo
              ) else {
            return false
        }
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -clamped.minX, y: -clamped.minY)
        page.draw(with: .mediaBox, to: ctx)
        return true
    }
    guard rendered else {
        return RegionContrastStats(foregroundPixels: 0, backgroundPixels: 0, maxHorizontalTransitions: 0, bgR: 255, bgG: 255, bgB: 255)
    }
    let bgR: Int
    let bgG: Int
    let bgB: Int
    if let explicitBg = backgroundRGB {
        bgR = explicitBg.0
        bgG = explicitBg.1
        bgB = explicitBg.2
    } else {
        // Sample local background along the crop's 1px perimeter (top/bottom rows + left/right columns).
        var borderR: [Int] = []
        var borderG: [Int] = []
        var borderB: [Int] = []
        borderR.reserveCapacity(2 * (pxW + pxH))
        borderG.reserveCapacity(2 * (pxW + pxH))
        borderB.reserveCapacity(2 * (pxW + pxH))
        func appendBorderPixel(x: Int, y: Int) {
            let off = y * bytesPerRow + x * 4
            borderR.append(Int(pixels[off]))
            borderG.append(Int(pixels[off + 1]))
            borderB.append(Int(pixels[off + 2]))
        }
        for x in 0..<pxW {
            appendBorderPixel(x: x, y: 0)
            if pxH > 1 { appendBorderPixel(x: x, y: pxH - 1) }
        }
        if pxH > 2 {
            for y in 1..<(pxH - 1) {
                appendBorderPixel(x: 0, y: y)
                if pxW > 1 { appendBorderPixel(x: pxW - 1, y: y) }
            }
        }
        borderR.sort(); borderG.sort(); borderB.sort()
        let mid = borderR.count / 2
        bgR = borderR.isEmpty ? 255 : borderR[mid]
        bgG = borderG.isEmpty ? 255 : borderG[mid]
        bgB = borderB.isEmpty ? 255 : borderB[mid]
    }

    var fg = 0
    var bg = 0
    var maxTransitions = 0
    for y in 0..<pxH {
        var prevFg = false
        var rowTransitions = 0
        for x in 0..<pxW {
            let off = y * bytesPerRow + x * 4
            let dr = abs(Int(pixels[off]) - bgR)
            let dg = abs(Int(pixels[off + 1]) - bgG)
            let db = abs(Int(pixels[off + 2]) - bgB)
            let dist = max(dr, max(dg, db))
            let isFg = dist >= 24
            if isFg {
                fg += 1
            } else if dist <= 12 {
                bg += 1
            }
            if x > 0 && isFg != prevFg {
                rowTransitions += 1
            }
            prevFg = isFg
        }
        if rowTransitions > maxTransitions {
            maxTransitions = rowTransitions
        }
    }
    return RegionContrastStats(foregroundPixels: fg, backgroundPixels: bg, maxHorizontalTransitions: maxTransitions, bgR: bgR, bgG: bgG, bgB: bgB)
}

// 1. B17-23, B28-44 & R62 B-F01: Verify clickable annotation genuinely covers the M10 `(1)`
// reference itself (unpadded intersection covering center and >= 50% of width & height; keep
// search tolerance separate), stays tightly bounded on ALL four sides, and measure ink strictly
// inside the TRUE unpadded intersection against the local surrounding background!
let annBounds = annotation.bounds
let m10TextSearchRegion = expectedM10Rect.insetBy(dx: -18, dy: -18)
let m10RefMatches = document.findString("(1)", withOptions: []).filter { sel in
    guard sel.pages.contains(page2) else { return false }
    return sel.bounds(for: page2).intersects(m10TextSearchRegion)
}
let annotationCoversM10: Bool
let m10AnchorRect: CGRect
let m10VisibleCheckRect: CGRect
if !m10RefMatches.isEmpty {
    var matchedSelRect: CGRect?
    var matchedDirectOverlap: CGRect?
    for sel in m10RefMatches {
        let selRect = sel.bounds(for: page2)
        guard selRect.width > 0 && selRect.height > 0 else { continue }
        let directOverlap = annBounds.intersection(selRect)
        let selCenter = CGPoint(x: selRect.midX, y: selRect.midY)
        let minWidth = max(4.0, selRect.width * 0.5)
        let minHeight = max(4.0, selRect.height * 0.5)
        if !directOverlap.isNull
            && annBounds.contains(selCenter)
            && directOverlap.width >= minWidth
            && directOverlap.height >= minHeight {
            matchedSelRect = selRect
            matchedDirectOverlap = directOverlap
            break
        }
    }
    annotationCoversM10 = (matchedSelRect != nil && matchedDirectOverlap != nil)
    m10AnchorRect = matchedSelRect ?? expectedM10Rect
    m10VisibleCheckRect = matchedDirectOverlap ?? .null
} else {
    // Vector-only fallback: require direct meaningful overlap covering center + >= 40% of reviewed crop.
    let directOverlap = annBounds.intersection(expectedM10Rect)
    let minRequiredWidth = min(annBounds.width, expectedM10Rect.width) * 0.4
    let minRequiredHeight = min(annBounds.height, expectedM10Rect.height) * 0.4
    annotationCoversM10 = !directOverlap.isNull
        && directOverlap.width >= max(4.0, minRequiredWidth)
        && directOverlap.height >= max(4.0, minRequiredHeight)
    m10AnchorRect = expectedM10Rect
    m10VisibleCheckRect = directOverlap
}
guard annotationCoversM10 && !m10VisibleCheckRect.isNull else {
    let annText = (page2.selection(for: annBounds)?.string ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    fputs("Equation-reference annotation bounds \(annBounds) do not cover M10 '(1)' reference at \(expectedM10Rect) (extracted=\(annText), m10RefMatches=\(m10RefMatches.count))\n", stderr)
    exit(1)
}
let maxAllowedM10HitRect = m10AnchorRect.insetBy(dx: -16.0, dy: -12.0)
let maxAllowedM10Width = max(m10AnchorRect.width + 24.0, m10AnchorRect.width * 2.5)
let maxAllowedM10Height = max(m10AnchorRect.height + 16.0, m10AnchorRect.height * 2.5)
guard maxAllowedM10HitRect.contains(annBounds)
    && annBounds.width <= maxAllowedM10Width
    && annBounds.height <= maxAllowedM10Height else {
    fputs("Equation-reference annotation bounds \(annBounds) exceed localized M10 '(1)' hit envelope \(maxAllowedM10HitRect) (anchor=\(m10AnchorRect), maxW=\(maxAllowedM10Width), maxH=\(maxAllowedM10Height)); refusing oversized clickable strip\n", stderr)
    exit(1)
}
let m10Contrast = measureLocalContrast(on: page2, in: m10VisibleCheckRect.insetBy(dx: -4, dy: -4))
// Evaluate ink STRICTLY inside the unpadded true intersection (`m10VisibleCheckRect`) relative to
// the local surrounding background so adjacent ink outside the link box can never satisfy it.
let m10AnnContrast = measureLocalContrast(
    on: page2,
    in: m10VisibleCheckRect,
    backgroundRGB: (m10Contrast.bgR, m10Contrast.bgG, m10Contrast.bgB)
)
guard m10Contrast.foregroundPixels >= 8 && m10Contrast.backgroundPixels >= 16
    && m10AnnContrast.foregroundPixels >= 8 && m10AnnContrast.backgroundPixels >= 12 else {
    fputs("Equation-reference source M10 intersection \(m10VisibleCheckRect) / annotation \(annBounds) lacks localized contrast against background rgb(\(m10Contrast.bgR),\(m10Contrast.bgG),\(m10Contrast.bgB)) (fg=\(m10Contrast.foregroundPixels), annFg=\(m10AnnContrast.foregroundPixels), bg=\(m10Contrast.backgroundPixels), annBg=\(m10AnnContrast.backgroundPixels)); refusing blank/uniform source verification\n", stderr)
    exit(1)
}
if m10RefMatches.isEmpty && m10Contrast.maxHorizontalTransitions < 4 {
    fputs("Equation-reference source M10 vector region lacks multi-stroke '(1)' glyph contours (transitions=\(m10Contrast.maxHorizontalTransitions) < 4; solid rectangle without text anchor is inconclusive)\n", stderr)
    exit(1)
}

// 2. B18-05: Locate M09 target region using text anchors strictly bounded to M09 (above M10 and
// strictly below adjacent M08 in PDFKit bottom-up coordinates), falling back to reviewed M09 box.
var m09TargetRect = expectedM09Rect
let m09AnchorRegion = expectedM09Rect.insetBy(dx: -40.0, dy: -20.0)
let m09AnchorQueries = ["Pythagorean", "a²", "b²", "c²", "a2 + b2", "a+b"]
var anchorRects: [CGRect] = []
for q in m09AnchorQueries {
    for sel in document.findString(q, withOptions: [.caseInsensitive]) where sel.pages.contains(page2) {
        let r = sel.bounds(for: page2)
        if r.minY >= annBounds.maxY - 12
            && r.maxY < expectedM08Rect.minY - 4
            && r.intersects(m09AnchorRegion) {
            anchorRects.append(r)
        }
    }
}
if let firstAnchor = anchorRects.first {
    m09TargetRect = anchorRects.dropFirst().reduce(firstAnchor) { $0.union($1) }
}

// Reject destinations pointing into blank horizontal margins (< 36pt from page edges)
// AND constrain X horizontally against the M09 target rectangle (within a 48pt tolerance to
// accommodate valid equation-left/number-label offsets while rejecting far-left off-target X, B19-26).
let marginInset: CGFloat = 36.0
let horizontalTolerance: CGFloat = 48.0
guard destPoint.x >= mediaBox.minX + marginInset && destPoint.x <= mediaBox.maxX - marginInset else {
    fputs("Equation-reference destination X (\(destPoint.x)) lands in horizontal blank margin (pageWidth=\(pageWidth))\n", stderr)
    exit(1)
}
let m09HorizontalBand = (
    minX: max(mediaBox.minX + marginInset, m09TargetRect.minX - horizontalTolerance),
    maxX: min(mediaBox.maxX - marginInset, m09TargetRect.maxX + horizontalTolerance)
)
guard destPoint.x >= m09HorizontalBand.minX && destPoint.x <= m09HorizontalBand.maxX else {
    fputs("Equation-reference destination X (\(destPoint.x)) falls outside M09 equation horizontal band [\(m09HorizontalBand.minX), \(m09HorizontalBand.maxX)] (m09TargetRect=\(m09TargetRect))\n", stderr)
    exit(1)
}

// In PDFKit bottom-up coordinates, M09 lies strictly ABOVE M10 (greater Y) and strictly BELOW M08
// (smaller Y), whereas M11 lies BELOW M10. Bound the accepted Y window tightly around M09 and
// explicitly exclude both adjacent formula boxes M08 and M11 (B18-05).
guard destPoint.y > annBounds.maxY else {
    fputs("Equation-reference destination Y (\(destPoint.y)) does not land above M10 reference (annMaxY=\(annBounds.maxY)); likely points to M11 or below\n", stderr)
    exit(1)
}
let m09VerticalBand = (
    minY: max(annBounds.maxY + 1.0, m09TargetRect.minY - 24.0),
    maxY: min(expectedM08Rect.minY - 4.0, m09TargetRect.maxY + 32.0)
)
guard destPoint.y >= m09VerticalBand.minY && destPoint.y <= m09VerticalBand.maxY else {
    fputs("Equation-reference destination Y (\(destPoint.y)) falls outside M09 equation band [\(m09VerticalBand.minY), \(m09VerticalBand.maxY)] (M08 minY=\(expectedM08Rect.minY))\n", stderr)
    exit(1)
}
if expectedM08Rect.insetBy(dx: -8, dy: -8).contains(destPoint) {
    fputs("Equation-reference destination \(destPoint) erroneously targets M08 equation\n", stderr)
    exit(1)
}
if expectedM11Rect.insetBy(dx: -20, dy: -20).contains(destPoint) {
    fputs("Equation-reference destination \(destPoint) erroneously targets M11 equation\n", stderr)
    exit(1)
}

// B20-19 & B22-58: Require BOTH visible multi-stroke equation content in the M09 target region
// AND localized foreground contrast directly around `destPoint` so remote ink at the far end of
// M09 with a blank landing area (or a single solid rectangle without text anchor) NEVER passes!
let m09VisibleRect = CGRect(
    x: m09TargetRect.minX - 8.0,
    y: max(annBounds.maxY + 2.0, m09TargetRect.minY - 8.0),
    width: m09TargetRect.width + 16.0,
    height: min(expectedM08Rect.minY - 4.0, m09TargetRect.maxY + 8.0) - max(annBounds.maxY + 2.0, m09TargetRect.minY - 8.0)
)
let m09Contrast = measureLocalContrast(on: page2, in: m09VisibleRect)
guard m09Contrast.foregroundPixels >= 16 && m09Contrast.backgroundPixels >= 32 else {
    fputs("Equation-reference target M09 region \(m09VisibleRect) lacks localized contrast against background rgb(\(m09Contrast.bgR),\(m09Contrast.bgG),\(m09Contrast.bgB)) (fg=\(m09Contrast.foregroundPixels), bg=\(m09Contrast.backgroundPixels), anchors=\(anchorRects.count)); refusing blank/uniform target verification\n", stderr)
    exit(1)
}
let destLandingRect = CGRect(
    x: destPoint.x - 28.0,
    y: max(annBounds.maxY + 2.0, destPoint.y - 34.0),
    width: 64.0,
    height: min(expectedM08Rect.minY - 4.0, destPoint.y + 18.0) - max(annBounds.maxY + 2.0, destPoint.y - 34.0)
).intersection(m09VisibleRect.insetBy(dx: -48.0, dy: 0.0))
let destLandingContrast = measureLocalContrast(on: page2, in: destLandingRect)
guard destLandingContrast.foregroundPixels >= 8 && destLandingContrast.backgroundPixels >= 16 else {
    fputs("Equation-reference landing zone \(destLandingRect) around destination \(destPoint) is blank (fg=\(destLandingContrast.foregroundPixels), bg=\(destLandingContrast.backgroundPixels)); remote ink elsewhere in M09 does not verify destination\n", stderr)
    exit(1)
}
if anchorRects.isEmpty && m09Contrast.maxHorizontalTransitions < 6 {
    fputs("Equation-reference target M09 vector region lacks multi-stroke equation glyph contours (transitions=\(m09Contrast.maxHorizontalTransitions) < 6; solid rectangle without text anchor is inconclusive)\n", stderr)
    exit(1)
}

links[0]["destinationVerified"] = true
links[0]["verificationEvidence"] = (!anchorRects.isEmpty || !m10RefMatches.isEmpty) ? "text-anchored" : "vector-glyph-contours"
links[0]["landingForegroundPixels"] = destLandingContrast.foregroundPixels
links[0]["targetHorizontalTransitions"] = m09Contrast.maxHorizontalTransitions
links[0]["sourceHorizontalTransitions"] = m10Contrast.maxHorizontalTransitions
let data = try JSONSerialization.data(
    withJSONObject: ["pages": document.pageCount, "internalLinks": links, "pdfSha256": pdfSha256],
    options: [.prettyPrinted, .sortedKeys]
)
print(String(decoding: data, as: UTF8.self))

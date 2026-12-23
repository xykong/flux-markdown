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

// B20-19: Render a clipped PDF region onto a white bitmap and count visible drawn foreground pixels
// so neither vector-only M10 nor vector-only M09 can ever verify on a blank page!
func countVisibleForegroundPixels(on page: PDFPage, in pdfRect: CGRect, scale: CGFloat = 2.0) -> Int {
    let clamped = pdfRect.intersection(mediaBox)
    guard !clamped.isNull && clamped.width >= 1.0 && clamped.height >= 1.0 else { return 0 }
    let pxW = max(1, Int(ceil(clamped.width * scale)))
    let pxH = max(1, Int(ceil(clamped.height * scale)))
    let bytesPerRow = pxW * 4
    var pixels = [UInt8](repeating: 255, count: pxH * bytesPerRow)
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return 0 }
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
    guard rendered else { return 0 }
    var ink = 0
    for i in stride(from: 0, to: pixels.count, by: 4) {
        if pixels[i] < 245 || pixels[i + 1] < 245 || pixels[i + 2] < 245 {
            ink += 1
        }
    }
    return ink
}

// 1. B17-23: Verify clickable annotation covers the M10 `(1)` reference specifically!
// Constrain matched text selections to the reviewed M10 region, and for vector-only PDFs require
// meaningful overlap directly with the reviewed M10 bounds (never a wide 55x70pt margin).
let annBounds = annotation.bounds
let m10TextSearchRegion = expectedM10Rect.insetBy(dx: -18, dy: -18)
let m10RefMatches = document.findString("(1)", withOptions: []).filter { sel in
    guard sel.pages.contains(page2) else { return false }
    return sel.bounds(for: page2).intersects(m10TextSearchRegion)
}
let annotationCoversM10: Bool
let m10VisibleCheckRect: CGRect
if !m10RefMatches.isEmpty {
    var matchedRect: CGRect?
    for sel in m10RefMatches {
        let selRect = sel.bounds(for: page2)
        let overlap = annBounds.intersection(selRect.insetBy(dx: -4, dy: -4))
        if !overlap.isNull && overlap.width >= 4.0 && overlap.height >= 4.0 {
            matchedRect = selRect.union(annBounds)
            break
        }
    }
    annotationCoversM10 = (matchedRect != nil)
    m10VisibleCheckRect = matchedRect ?? annBounds.intersection(expectedM10Rect)
} else {
    // Vector-only fallback: require direct meaningful overlap with the reviewed M10 `(1)` crop box.
    let directOverlap = annBounds.intersection(expectedM10Rect)
    let minRequiredWidth = min(annBounds.width, expectedM10Rect.width) * 0.4
    let minRequiredHeight = min(annBounds.height, expectedM10Rect.height) * 0.4
    annotationCoversM10 = !directOverlap.isNull
        && directOverlap.width >= max(4.0, minRequiredWidth)
        && directOverlap.height >= max(4.0, minRequiredHeight)
    m10VisibleCheckRect = directOverlap
}
guard annotationCoversM10 else {
    let annText = (page2.selection(for: annBounds.insetBy(dx: -4, dy: -4))?.string ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    fputs("Equation-reference annotation bounds \(annBounds) do not cover M10 '(1)' reference at \(expectedM10Rect) (extracted=\(annText), m10RefMatches=\(m10RefMatches.count))\n", stderr)
    exit(1)
}
let m10InkPixels = countVisibleForegroundPixels(on: page2, in: m10VisibleCheckRect.insetBy(dx: -2, dy: -2))
guard m10InkPixels >= 8 else {
    fputs("Equation-reference source M10 region \(m10VisibleCheckRect) has no visible drawn content (inkPixels=\(m10InkPixels)); refusing blank-source verification\n", stderr)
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

// B20-19: Independently require visible drawn foreground content in the M09 target equation band
// (strictly below M08 and above M10) so a blank target page never passes on coordinates alone!
let m09VisibleRect = CGRect(
    x: m09TargetRect.minX - 8.0,
    y: max(annBounds.maxY + 2.0, m09TargetRect.minY - 8.0),
    width: m09TargetRect.width + 16.0,
    height: min(expectedM08Rect.minY - 4.0, m09TargetRect.maxY + 8.0) - max(annBounds.maxY + 2.0, m09TargetRect.minY - 8.0)
)
let m09InkPixels = countVisibleForegroundPixels(on: page2, in: m09VisibleRect)
guard m09InkPixels >= 16 else {
    fputs("Equation-reference target M09 region \(m09VisibleRect) has no visible drawn equation content (inkPixels=\(m09InkPixels), anchors=\(anchorRects.count)); refusing blank-target verification\n", stderr)
    exit(1)
}

links[0]["destinationVerified"] = true
let data = try JSONSerialization.data(
    withJSONObject: ["pages": document.pageCount, "internalLinks": links, "pdfSha256": pdfSha256],
    options: [.prettyPrinted, .sortedKeys]
)
print(String(decoding: data, as: UTF8.self))

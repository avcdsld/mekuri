import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

// MARK: - Settings and data

enum SpreadMode: String, Codable, CaseIterable { case rightBound, leftBound, single
  var label: String { switch self { case .rightBound: "Spread, right-bound (vertical text)"; case .leftBound: "Spread, left-bound (horizontal text)"; case .single: "Single sheet" } }
}
enum Finish: String, Codable, CaseIterable { case clean, gray, original
  var label: String { switch self { case .clean: "Whiten"; case .gray: "Whiten (grayscale)"; case .original: "Original" } }
}
struct TextLine: Codable { var text: String; var tl: CGPoint; var tr: CGPoint; var br: CGPoint; var bl: CGPoint } // 0...1, origin at top left
struct PageResult { var image: CGImage; var lines: [TextLine]; var text: String }
/// Result of one capture: `pages` holds the individual pages, `spread` the whole spread as one image
struct ShotResult { var pages: [PageResult]; var spread: PageResult }
struct Quad { var tl: CGPoint; var tr: CGPoint; var br: CGPoint; var bl: CGPoint }

/// The S1 captures A3 landscape (420 mm) across 3264 px, which is about 197 dpi at the desk surface.
let scannerDPI: CGFloat = 197

// MARK: - Page detection

struct Raster {
  let w: Int, h: Int
  var luma: [Float], sat: [Float], skin: [Bool], cool: [Bool]
  init(_ cg: CGImage, width: Int) {
    w = width; h = Int((Double(cg.height) * Double(width) / Double(cg.width)).rounded())
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let (ww, hh) = (w, h)
    px.withUnsafeMutableBytes { p in
      let c = CGContext(data: p.baseAddress, width: ww, height: hh, bitsPerComponent: 8, bytesPerRow: ww * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
      c.interpolationQuality = .high
      c.draw(cg, in: CGRect(x: 0, y: 0, width: ww, height: hh))
    }
    luma = .init(repeating: 0, count: w * h); sat = luma; skin = .init(repeating: false, count: w * h); cool = skin
    for i in 0..<(w * h) {
      let r = Float(px[i*4]), g = Float(px[i*4+1]), b = Float(px[i*4+2]), m = max(r, g, b)
      luma[i] = 0.299 * r + 0.587 * g + 0.114 * b
      sat[i] = m > 0 ? (m - min(r, g, b)) / m : 0
      skin[i] = r > g && g >= b * 0.9 && sat[i] > 0.15 && sat[i] < 0.6 && r > 50
      cool[i] = b > r
    }
  }
}

struct PageFinder {
  var r: Raster
  var source: CGImage
  var mask = [Bool]()
  var x0 = 0, x1 = 0, y0 = 0, y1 = 0
  var found = false

  init(_ cg: CGImage) {
    source = cg
    r = Raster(cg, width: 816)
    let w = r.w, h = r.h
    // Otsu's method: separate the paper from the black mat
    var hist = [Double](repeating: 0, count: 256)
    for v in r.luma { hist[min(255, Int(v))] += 1 }
    let total = Double(w * h), sum = hist.enumerated().reduce(0) { $0 + Double($1.offset) * $1.element }
    var wb = 0.0, sb = 0.0, best = 0.0, thr = 128
    for t in 0..<256 {
      wb += hist[t]; sb += Double(t) * hist[t]
      if wb == 0 || wb == total { continue }
      let d = sb / wb - (sum - sb) / (total - wb), v = wb * (total - wb) * d * d
      if v > best { best = v; thr = t }
    }
    let cut = Float(min(170, max(90, thr)))
    let ra = r
    // Mat brightness (a representative value from the dark side)
    let dark = ra.luma.filter { $0 < 90 }.sorted(), mat = dark.isEmpty ? 0 : dark[dark.count / 2]
    let white = (0..<(w*h)).map { ra.luma[$0] > cut && ra.sat[$0] < 0.2 }
    // For colored covers and photo pages: everything that differs from the mat (also try a version without skin tones)
    let any = (0..<(w*h)).map { ra.luma[$0] > mat + 22 || (ra.sat[$0] > 0.45 && ra.luma[$0] > mat + 12) }
    let noSkin = (0..<(w*h)).map { any[$0] && !ra.skin[$0] }
    let a = Self.region(white, w, h)
    if let a { use(a) }
    // Prefer a rectangular object that is clearly larger than the area found as white paper
    var bestArea = found ? rectangle().area * 1.2 : 0
    for m in [any, noSkin] {
      guard let c = Self.region(m, w, h) else { continue }
      var t = self; t.use(c)
      let q = t.rectangle()
      if q.fill > 0.93, q.area > bestArea, q.area < Double(w * h) * 0.97 { bestArea = q.area * 1.05; self = t }
    }
  }

  typealias Region = (mask: [Bool], x0: Int, x1: Int, y0: Int, y1: Int)
  private mutating func use(_ g: Region) { mask = g.mask; x0 = g.x0; x1 = g.x1; y0 = g.y0; y1 = g.y1; found = true }

  /// Area of the fitted quadrilateral and how much of it is filled
  private func rectangle() -> (area: Double, fill: Double) {
    let w = r.w, h = r.h, q = outline()
    let p = [q.tl, q.tr, q.br, q.bl].map { (Double($0.x) * Double(w), Double($0.y) * Double(h)) }
    var s = 0.0
    for i in 0..<4 { let a = p[i], b = p[(i+1)%4]; s += a.0 * b.1 - b.0 * a.1 }
    // Count holes left by figures as filled, and penalize anything outside the quadrilateral
    var inside = 0.0, outside = 0.0
    for y in 0..<h {
      guard let l = (0..<w).first(where: { mask[y*w+$0] }), let rr = (0..<w).last(where: { mask[y*w+$0] }) else { continue }
      let v = Double(y), ty = { (a: Int, b: Int, x: Double) -> Double in p[a].1 + (p[b].1 - p[a].1) * (x - p[a].0) / max(1, p[b].0 - p[a].0) }
      let lx = p[0].0 + (p[3].0 - p[0].0) * (v - p[0].1) / max(1, p[3].1 - p[0].1), rx = p[1].0 + (p[2].0 - p[1].0) * (v - p[1].1) / max(1, p[2].1 - p[1].1)
      for x in l...rr { let u = Double(x); if u >= lx - 1, u <= rx + 1, v >= ty(0, 1, u) - 1, v <= ty(3, 2, u) + 1 { inside += 1 } else { outside += 1 } }
    }
    let area = abs(s) / 2
    return (area, area < 1 ? 0 : (inside - outside) / area)
  }

  /// Extract the largest connected region near the center
  static func region(_ on: [Bool], _ w: Int, _ h: Int) -> Region? {
    var label = [Int32](repeating: -1, count: w * h), next: Int32 = 0
    var bestScore = 0.0, bestLabel: Int32 = -1, bestArea = 0, stack = [Int]()
    for s in 0..<(w*h) where on[s] && label[s] < 0 {
      stack = [s]; label[s] = next
      var area = 0, near = 0.0
      while let p = stack.popLast() {
        let x = p % w, y = p / w
        area += 1
        let dx = Double(x) / Double(w) - 0.5, dy = Double(y) / Double(h) - 0.5
        near += exp(-(dx*dx + dy*dy) * 6)
        if x > 0, on[p-1], label[p-1] < 0 { label[p-1] = next; stack.append(p-1) }
        if x < w-1, on[p+1], label[p+1] < 0 { label[p+1] = next; stack.append(p+1) }
        if y > 0, on[p-w], label[p-w] < 0 { label[p-w] = next; stack.append(p-w) }
        if y < h-1, on[p+w], label[p+w] < 0 { label[p+w] = next; stack.append(p+w) }
      }
      if near > bestScore { bestScore = near; bestLabel = next; bestArea = area }
      next += 1
    }
    guard bestArea > w * h / 40 else { return nil }
    let mask = label.map { $0 == bestLabel }
    var cols = [Int](repeating: 0, count: w), rows = [Int](repeating: 0, count: h)
    for y in 0..<h { for x in 0..<w where mask[y*w+x] { cols[x] += 1; rows[y] += 1 } }
    let cm = cols.max()! * 4 / 10, rm = rows.max()! * 4 / 10
    let x0 = cols.firstIndex { $0 > cm }!, x1 = cols.lastIndex { $0 > cm }!, y0 = rows.firstIndex { $0 > rm }!, y1 = rows.lastIndex { $0 > rm }!
    return x1 - x0 > 40 && y1 - y0 > 40 ? (mask, x0, x1, y0, y1) : nil
  }

  /// v = a + b*u. Line fit that is robust to outliers such as fingers
  static func fit(_ pts: [(Double, Double)], tol: Double = 2.5, maxSlope: Double = 0.2) -> (a: Double, b: Double)? {
    guard pts.count > 10 else { return nil }
    let step = max(1, pts.count / 60), s = stride(from: 0, to: pts.count, by: step).map { pts[$0] }
    var best = 0, res: (Double, Double)?
    for i in 0..<s.count { for j in (i+1)..<max(i+1, s.count) {
      let du = s[j].0 - s[i].0
      if abs(du) < 15 { continue }
      let b = (s[j].1 - s[i].1) / du, a = s[i].1 - b * s[i].0
      if abs(b) > maxSlope { continue }
      let n = pts.reduce(0) { $0 + (abs($1.1 - a - b * $1.0) < tol ? 1 : 0) }
      if n > best { best = n; res = (a, b) }
    } }
    guard let (a, b) = res else { return nil }
    let inl = pts.filter { abs($0.1 - a - b * $0.0) < tol }
    let n = Double(inl.count), mu = inl.reduce(0) { $0 + $1.0 } / n, mv = inl.reduce(0) { $0 + $1.1 } / n
    let den = inl.reduce(0) { $0 + ($1.0 - mu) * ($1.0 - mu) }
    if den == 0 { return (a, b) }
    let bb = inl.reduce(0) { $0 + ($1.0 - mu) * ($1.1 - mv) } / den
    return (mv - bb * mu, bb)
  }

  /// Gutter (binding): x = a + b*y
  func seam() -> (a: Double, b: Double) {
    let w = r.w, W = Double(x1 - x0), H = Double(y1 - y0)
    let mid = Double(x0 + x1) / 2
    // The lowest point of the top contour is a good estimate of the gutter
    var notch = mid, deepest = -1.0
    let lo = x0 + Int(W * 0.3), hi = x0 + Int(W * 0.7)
    var tops = [Double](repeating: 0, count: w)
    for x in lo...hi { tops[x] = Double((max(0, y0 - 40)..<y1).first { mask[$0*w+x] } ?? y1) }
    for x in lo...hi where tops[x] < Double(y0) + H * 0.2 && tops[x] > deepest { deepest = tops[x]; notch = Double(x) }
    let yt = Double(y0) + H * 0.12, yb = Double(y0) + H * 0.8, ym = (yt + yb) / 2
    var bestS = -Double.infinity, res = (mid, 0.0)
    for xi in stride(from: Double(lo), through: Double(hi), by: 1) {
      for k in stride(from: -0.08, through: 0.08, by: 0.005) {
        var g = 0.0, ink = 0.0, n = 0.0
        for y in stride(from: yt, to: yb, by: 2) {
          let x = Int((xi + k * (y - ym)).rounded()), p = Int(y) * w + x
          let d = Double(r.luma[p+2] - r.luma[p-2])
          g += max(-15, min(15, d)); if r.luma[p] < 120 { ink += 1 }
          n += 1
        }
        let top = xi + k * (Double(y0) - ym)
        let s = abs(g / n) - 40 * ink / n - 6 * pow((top - notch) / (W * 0.08), 2) - 3 * pow((xi - mid) / (W * 0.12), 2)
        if s > bestS { bestS = s; res = (xi - k * ym, k) }
      }
    }
    return res
  }

  static let full = Quad(tl: .zero, tr: CGPoint(x: 1, y: 0), br: CGPoint(x: 1, y: 1), bl: CGPoint(x: 0, y: 1))
  typealias Line = (a: Double, b: Double)

  private func sides() -> (Line, Line) {
    let w = r.w, H = y1 - y0
    var lp = [(Double, Double)](), rp = lp
    for y in (y0 + H/20)..<(y1 - H/10) {
      if let x = (0..<w).first(where: { mask[y*w+$0] }) { lp.append((Double(y), Double(x))) }
      if let x = (0..<w).last(where: { mask[y*w+$0] }) { rp.append((Double(y), Double(x))) }
    }
    return (Self.fit(lp) ?? (Double(x0), 0), Self.fit(rp) ?? (Double(x1), 0))
  }
  /// Top and bottom edges between two side lines
  private func ends(_ l: Line, _ rr: Line) -> (Line, Line) {
    let w = r.w, h = r.h
    let a = max(0, Int(l.a + l.b * Double(y0))) + 4, b = min(w - 1, Int(rr.a + rr.b * Double(y0))) - 4
    var tp = [(Double, Double)](), bp = tp
    if a < b { for x in a...b {
      if let y = (0..<h).first(where: { mask[$0*w+x] }) { tp.append((Double(x), Double(y))) }
      if let y = (0..<h).last(where: { mask[$0*w+x] }) { bp.append((Double(x), Double(y))) }
    } }
    return (Self.fit(tp, tol: 4) ?? (Double(y0), 0), Self.fit(bp, tol: 4) ?? (Double(y1), 0))
  }
  /// `whole` holds the top and bottom edges of the open book. A single page whose corner is too dim to count as paper
  /// can get a slanting edge that cuts through the text, so an edge far from that of the book is replaced with it
  private func make(_ l: Line, _ rr: Line, whole: (Line, Line)? = nil) -> Quad {
    let w = r.w, h = r.h
    var (T, B) = ends(l, rr)
    if let whole {
      let H = Double(y1 - y0), ym = Double(y0 + y1) / 2, x = (l.a + l.b * ym + rr.a + rr.b * ym) / 2
      func far(_ p: Line, _ q: Line) -> Bool { abs(p.a + p.b * x - q.a - q.b * x) > H * 0.04 }
      if far(T, whole.0) { T = whole.0 }
      if far(B, whole.1) { B = whole.1 }
    }
    func cross(_ v: Line, _ u: Line) -> CGPoint { // x=a+by, y=a+bx
      let x = (v.a + v.b * u.a) / (1 - v.b * u.b)
      return CGPoint(x: min(1, max(0, x / Double(w))), y: min(1, max(0, (u.a + u.b * x) / Double(h))))
    }
    return Quad(tl: cross(l, T), tr: cross(rr, T), br: cross(rr, B), bl: cross(l, B))
  }
  /// Whether to split into left and right pages. Anything not landscape, such as a closed cover, is never split
  private func splits(_ mode: SpreadMode) -> Bool { mode != .single && x1 - x0 >= y1 - y0 }

  /// Quadrilateral of the whole book
  func outline() -> Quad { let (l, rr) = sides(); return make(l, rr) }
  func outline(_ mode: SpreadMode) -> Quad { let (l, rr) = splits(mode) ? pageEdges() : sides(); return make(l, rr) }

  /// Left and right edges of the open pages themselves.
  /// Underlying pages and the cover show outside them, so take the innermost line that runs unbroken from top to bottom.
  /// Lines printed on the page (see `printed`) do not count
  func pageEdges() -> (Line, Line) {
    let (l, rr) = sides()
    let hi = Raster(source, width: r.w * 2), w = hi.w, h = hi.h
    // Average vertically to suppress paper texture
    var s = [Float](repeating: 0, count: w * h)
    for y in 3..<(h - 3) { for x in 0..<w { var t: Float = 0; for d in -3...3 { t += hi.luma[(y + d) * w + x] }; s[y * w + x] = t / 7 } }
    let top = Double(y0) * 2, H = Double(y1 - y0) * 2, ym = top + H * 0.4
    let reach = Int(Double(x1 - x0) * 2 * 0.075)
    /// Whether a line is printed on the page rather than its edge. Averaging closes the gaps between closely set characters, so look at single rows.
    /// Cutting here would lose a column of text, while passing over a real edge only leaves a strip of what lies beneath
    func printed(_ inward: Int, _ x: (Int) -> Int) -> Bool {
      var dark = [Float](), beyond = [Float]() // how much darker than the paper inside: the line itself, and the area past it
      for y in Int(top + H * 0.07)..<Int(top + H * 0.92) {
        let c = x(y)
        guard c > 14, c < w - 14 else { continue }
        let p = y * w + c
        if (-3...3).contains(where: { hi.skin[p + $0 * 3] && hi.sat[p + $0 * 3] > 0.2 }) { continue }
        let inner = (s[p + inward * 6] + s[p + inward * 8] + s[p + inward * 10]) / 3
        if inner < 110 { continue }
        dark.append(inner - (-2...2).map { hi.luma[p + $0] }.min()!)
        beyond.append(inner - (s[p - inward * 6] + s[p - inward * 8] + s[p - inward * 10]) / 3)
      }
      guard dark.count > 20 else { return false }
      let gaps = Double(dark.count { $0 < 9 }) / Double(dark.count)
      dark.sort(); beyond.sort()
      func at(_ v: [Float], _ q: Int) -> Float { v[v.count * q / 10] }
      // Text: dark strokes with gaps between them, and paper on both sides
      if gaps > 0.02, at(dark, 5) > 30, at(dark, 1) < at(dark, 9) * 0.3, at(beyond, 5) < 25 { return true }
      // Axis or frame of a figure: a solid dark line with equally bright paper on both sides
      return at(dark, 5) > 60 && at(beyond, 5) < 3 && at(beyond, 9) < 30
    }
    func trim(_ e: Line, _ inward: Int) -> Line {
      let base = e.a * 2 + e.b * ym
      for depth in stride(from: reach, through: 2, by: -1) { // from the inside out
        var best = 0.0, slope = 0.0
        for k in stride(from: e.b - 0.03, through: e.b + 0.03, by: 0.003) {
          var hit = 0.0, n = 0.0
          for y in stride(from: Int(top + H * 0.07), to: Int(top + H * 0.92), by: 4) {
            let x = Int((base + Double(inward * depth) + k * (Double(y) - ym)).rounded())
            guard x > 14, x < w - 14 else { continue }
            let p = y * w + x
            // Skip rows covered by a finger and rows whose inner side is not paper
            if (-3...3).contains(where: { hi.skin[p + $0 * 3] && hi.sat[p + $0 * 3] > 0.2 }) { continue }
            let inner = (s[p + inward * 6] + s[p + inward * 8] + s[p + inward * 10]) / 3
            if inner < 110 { continue }
            n += 1
            if inner - min(s[p-1], s[p], s[p+1]) > 9 { hit += 1 }
          }
          let v = n > H / 4 * 0.3 ? hit / n : 0
          if v > best { best = v; slope = k }
        }
        if best > 0.85 {
          let k = slope
          if printed(inward, { Int((base + Double(inward * depth) + k * (Double($0) - ym)).rounded()) }) { continue }
          let x = base + Double(inward * (depth + 2)) // leave out the line itself too
          return ((x - slope * ym) / 2, slope)
        }
      }
      return e
    }
    return (trim(l, 1), trim(rr, -1))
  }

  /// Page outlines in reading order. Anything not landscape, such as a closed cover, is not split
  func quads(_ mode: SpreadMode) -> [Quad] {
    guard found else { return [Self.full] }
    guard splits(mode) else { return [outline()] }
    let (l, rr) = pageEdges(), s = seam(), whole = ends(l, rr), left = make(l, s, whole: whole), right = make(s, rr, whole: whole)
    return mode == .rightBound ? [right, left] : [left, right]
  }
}

/// Projective map from the unit square to a quadrilateral. Used to carry text positions read on split pages over to the spread image
struct Homography {
  var m: [Double]
  init(_ q: Quad) {
    let (x0, y0, x1, y1) = (Double(q.tl.x), Double(q.tl.y), Double(q.tr.x), Double(q.tr.y)), (x2, y2, x3, y3) = (Double(q.br.x), Double(q.br.y), Double(q.bl.x), Double(q.bl.y))
    let dx1 = x1 - x2, dx2 = x3 - x2, sx = x0 - x1 + x2 - x3, dy1 = y1 - y2, dy2 = y3 - y2, sy = y0 - y1 + y2 - y3
    let den = dx1 * dy2 - dx2 * dy1, g = (sx * dy2 - dx2 * sy) / den, h = (dx1 * sy - sx * dy1) / den
    m = [x1 - x0 + g * x1, x3 - x0 + h * x3, x0, y1 - y0 + g * y1, y3 - y0 + h * y3, y0, g, h, 1]
  }
  func apply(_ p: CGPoint) -> CGPoint {
    let x = Double(p.x), y = Double(p.y), w = m[6] * x + m[7] * y + m[8]
    return CGPoint(x: (m[0] * x + m[1] * y + m[2]) / w, y: (m[3] * x + m[4] * y + m[5]) / w)
  }
  var inverse: Homography {
    var o = self; let a = m
    o.m = [a[4]*a[8]-a[5]*a[7], a[2]*a[7]-a[1]*a[8], a[1]*a[5]-a[2]*a[4], a[5]*a[6]-a[3]*a[8], a[0]*a[8]-a[2]*a[6], a[2]*a[3]-a[0]*a[5], a[3]*a[7]-a[4]*a[6], a[1]*a[6]-a[0]*a[7], a[0]*a[4]-a[1]*a[3]]
    return o
  }
}

// MARK: - Correction and OCR

enum Core {
  /// Increase this when the correction method changes. Pages processed by an older version are rebuilt when the book is opened
  static let version = 4
  static let ctx = CIContext(options: [.cacheIntermediates: false])
  static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

  static func load(_ u: URL) -> CGImage? {
    guard let s = CGImageSourceCreateWithURL(u as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(s, 0, nil)
  }
  static func saveJPEG(_ cg: CGImage, _ u: URL, quality: Double) throws {
    guard let d = CGImageDestinationCreateWithURL(u as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(d, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    if !CGImageDestinationFinalize(d) { throw CocoaError(.fileWriteUnknown) }
  }
  static func render(_ i: CIImage) -> CGImage? { ctx.createCGImage(i, from: i.extent.integral, format: .RGBA8, colorSpace: srgb) }

  static func warp(_ src: CIImage, _ q: Quad) -> CIImage {
    let W = src.extent.width, H = src.extent.height
    func p(_ c: CGPoint) -> CGPoint { CGPoint(x: c.x * W, y: (1 - c.y) * H) }
    let f = CIFilter.perspectiveCorrection()
    f.inputImage = src; f.topLeft = p(q.tl); f.topRight = p(q.tr); f.bottomRight = p(q.br); f.bottomLeft = p(q.bl); f.crop = true
    let o = f.outputImage ?? src
    return o.transformed(by: .init(translationX: -o.extent.minX, y: -o.extent.minY))
  }

  /// Remove uneven lighting and paper color
  static func clean(_ page: CIImage, gray: Bool) -> CIImage {
    let e = page.extent, k: CGFloat = 0.125
    let small = page.transformed(by: .init(scaleX: k, y: k))
    let m = CIFilter.morphologyMaximum(); m.inputImage = small.clampedToExtent(); m.radius = 7
    let bg = m.outputImage!.applyingGaussianBlur(sigma: 9)
      .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0.22, y: 0.22, z: 0.22, w: 1), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
      .transformed(by: .init(scaleX: 1 / k, y: 1 / k)).cropped(to: e)
    let d = CIFilter.divideBlendMode(); d.inputImage = bg; d.backgroundImage = page
    let c = CIFilter.colorControls(); c.inputImage = d.outputImage!.cropped(to: e); c.contrast = 1.08; c.brightness = 0.02; c.saturation = gray ? 0 : 1
    return c.outputImage!.cropped(to: e)
  }

  /// Whether there is a photo or large figure, judged by the share of broad dark areas that text alone does not produce
  static func hasPicture(_ page: CGImage) -> Bool {
    let r = Raster(page, width: 240), c = 12
    let paper = r.luma.sorted()[r.luma.count * 9 / 10]
    var n = 0, dark = 0
    for y in stride(from: c, to: r.h - 2 * c, by: c) { for x in stride(from: c, to: r.w - 2 * c, by: c) {
      var s: Float = 0
      for j in 0..<c { for i in 0..<c { s += r.luma[(y + j) * r.w + x + i] } }
      n += 1; if s / Float(c * c) < paper * 0.62 { dark += 1 }
    } }
    return n > 0 && Double(dark) / Double(n) > 0.04
  }
  /// Only adjust the overall paper white. Tones are preserved, which suits photos and figures
  static func gentle(_ page: CIImage, _ cg: CGImage, gray: Bool) -> CIImage {
    let r = Raster(cg, width: 240), paper = CGFloat(r.luma.sorted()[r.luma.count * 9 / 10]) / 255
    let f = CIFilter.exposureAdjust(); f.inputImage = page
    f.ev = Float(min(1.2, max(0, log2(pow(0.96, 2.2) / pow(max(0.2, paper), 2.2)))))
    let c = CIFilter.colorControls(); c.inputImage = f.outputImage; c.saturation = gray ? 0 : 1; c.contrast = 1; c.brightness = 0
    return c.outputImage!.cropped(to: page.extent)
  }
  static func finished(_ page: CIImage, _ cg: CGImage, _ lines: [TextLine], _ finish: Finish, keep: Bool) -> CGImage? {
    if keep || finish == .original { return cg }
    let e = page.extent, gray = finish == .gray
    var fin = hasPicture(cg) ? gentle(page, cg, gray: gray) : clean(page, gray: gray)
    if let m = edgeMask(cg, lines) {
      let mi = CIImage(cgImage: m).transformed(by: .init(scaleX: e.width / CGFloat(m.width), y: e.height / CGFloat(m.height)))
      fin = CIImage(color: .white).cropped(to: e).applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: fin, kCIInputMaskImageKey: mi.clampedToExtent().applyingGaussianBlur(sigma: 2).cropped(to: e)])
    }
    return render(fin.cropped(to: e))
  }

  static func recognize(_ cg: CGImage) async throws -> (lines: [TextLine], text: String) {
    var q = RecognizeDocumentsRequest()
    q.textRecognitionOptions.recognitionLanguages = [Locale.Language(identifier: "ja-JP"), Locale.Language(identifier: "en-US")]
    var lines = [TextLine](), text = [String]()
    for o in try await q.perform(on: cg) {
      text.append(o.document.text.transcript)
      for l in o.document.text.lines {
        func c(_ p: NormalizedPoint) -> CGPoint { CGPoint(x: p.x, y: 1 - p.y) }
        lines.append(TextLine(text: l.transcript, tl: c(l.topLeft), tr: c(l.topRight), br: c(l.bottomRight), bl: c(l.bottomLeft)))
      }
    }
    return (lines, text.joined(separator: "\n"))
  }

  /// Measure text skew by the sharpness of its projection. Returns the skew at both ends of the page (vertical text: left and right; horizontal text: top and bottom)
  static func shear(_ page: CGImage, vertical: Bool) -> (Double, Double) {
    let r = Raster(page, width: 700), w = r.w, h = r.h, U = Double(vertical ? w : h)
    var pts = [(Double, Double)]()
    for y in (h / 10)..<(h * 8 / 10) { for x in (w / 12)..<(w * 11 / 12) {
      let p = y * w + x
      if r.sat[p] < 0.25, r.luma[p] < 130, max(r.luma[p-3], r.luma[p+3], r.luma[p - 3*w], r.luma[p + 3*w]) > 150 {
        pts.append(vertical ? (Double(x), Double(y - h/2)) : (Double(y), Double(x - w/2)))
      }
    } }
    guard pts.count > 400 else { return (0, 0) }
    if pts.count > 20000 { let k = pts.count / 20000 + 1; pts = pts.enumerated().filter { $0.offset % k == 0 }.map(\.element) }
    let n = Int(U) + 200
    func energy(_ a: Double, _ b: Double) -> Double {
      var bins = [Double](repeating: 0, count: n)
      for (u, v) in pts { let i = Int(u - (a + b * (u / U - 0.5)) * v) + 100; if i >= 0 && i < n { bins[i] += 1 } }
      return bins.reduce(0) { $0 + $1 * $1 }
    }
    var best = -1.0, A = 0.0, B = 0.0
    for a in stride(from: -0.08, through: 0.08, by: 0.004) { for b in stride(from: -0.06, through: 0.06, by: 0.01) {
      let e = energy(a, b); if e > best { best = e; A = a; B = b }
    } }
    let (a0, b0) = (A, B)
    for a in stride(from: a0 - 0.004, through: a0 + 0.004, by: 0.001) { for b in stride(from: b0 - 0.01, through: b0 + 0.01, by: 0.0025) {
      let e = energy(a, b); if e > best { best = e; A = a; B = b }
    } }
    // Do nothing if the improvement is small, as with figures
    if best < energy(0, 0) * 1.03 || abs(A) > 0.079 { return (0, 0) }
    return (A - B / 2, A + B / 2)
  }

  /// Adjust the crop outline to cancel the skew, so the image is resampled only once and text stays sharp
  static func adjust(_ q: Quad, _ s: (Double, Double), _ size: CGSize, vertical: Bool) -> Quad {
    func at(_ u: Double, _ v: Double) -> CGPoint {
      let x = CGFloat(u), y = CGFloat(v)
      func m(_ f: (CGPoint) -> CGFloat) -> CGFloat { (1-x)*(1-y)*f(q.tl) + x*(1-y)*f(q.tr) + x*y*f(q.br) + (1-x)*y*f(q.bl) }
      return CGPoint(x: min(1, max(0, m { $0.x })), y: min(1, max(0, m { $0.y })))
    }
    let r = Double(size.height / size.width) / 2
    if vertical { return Quad(tl: at(-s.0 * r, 0), tr: at(1 - s.1 * r, 0), br: at(1 + s.1 * r, 1), bl: at(s.0 * r, 1)) }
    let k = 0.25 / r
    return Quad(tl: at(0, -s.0 * k), tr: at(1, s.0 * k), br: at(1, 1 + s.1 * k), bl: at(0, 1 - s.1 * k))
  }

  /// Paint out fingers reaching in from the paper edge and dark background left at the edges. Text areas are not touched.
  /// Paper lit unevenly turns dim and bluish towards a corner. It must not count as either, or figures there are erased with it
  static func edgeMask(_ page: CGImage, _ lines: [TextLine]) -> CGImage? {
    let r = Raster(page, width: 360), w = r.w, h = r.h
    var text = [Bool](repeating: false, count: w * h)
    for l in lines {
      let xs = [l.tl.x, l.tr.x, l.br.x, l.bl.x], ys = [l.tl.y, l.tr.y, l.br.y, l.bl.y]
      let ax = max(0, Int(xs.min()! * CGFloat(w)) - 2), bx = min(w - 1, Int(xs.max()! * CGFloat(w)) + 2)
      let ay = max(0, Int(ys.min()! * CGFloat(h)) - 2), by = min(h - 1, Int(ys.max()! * CGFloat(h)) + 2)
      if ax <= bx && ay <= by { for y in ay...by { for x in ax...bx { text[y*w+x] = true } } }
    }
    var out = [UInt8](repeating: 0, count: w * h), any = false
    let dark = min(120, r.luma.sorted()[r.luma.count * 9 / 10] * 0.6)
    for (test, limit) in [({ (p: Int) in r.sat[p] > 0.17 && !r.cool[p] && r.luma[p] > 50 }, 0.15), ({ (p: Int) in r.luma[p] < dark }, 0.08)] as [((Int) -> Bool, Double)] {
      var seen = [Bool](repeating: false, count: w * h)
      for s in 0..<(w*h) {
        let sx = s % w, sy = s / w
        guard sx < 3 || sy < 3 || sx >= w-3 || sy >= h-3, !seen[s], !text[s], test(s) else { continue }
        var stack = [s], blob = [Int](); seen[s] = true
        while let p = stack.popLast() {
          blob.append(p)
          let x = p % w, y = p / w
          for (nx, ny) in [(x-1, y), (x+1, y), (x, y-1), (x, y+1)] where nx >= 0 && ny >= 0 && nx < w && ny < h {
            let q = ny * w + nx
            if !seen[q] && !text[q] && test(q) { seen[q] = true; stack.append(q) }
          }
        }
        if blob.count < 12 || Double(blob.count) > limit * Double(w * h) { continue }
        any = true
        for p in blob { let x = p % w, y = p / w
          for ny in max(0, y-5)...min(h-1, y+5) { for nx in max(0, x-5)...min(w-1, x+5) where !text[ny*w+nx] { out[ny*w+nx] = 255 } } }
      }
    }
    guard any else { return nil }
    return CGContext(data: &out, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)?.makeImage()
  }

  static func upscaled(_ i: CIImage) -> CGImage? {
    let f = CIFilter.lanczosScaleTransform(); f.inputImage = i; f.scale = 2; f.aspectRatio = 1
    return f.outputImage.flatMap(render)
  }

  static func process(_ cg: CGImage, mode: SpreadMode, finish: Finish, log: (String) -> Void = { _ in }) async throws -> ShotResult {
    let src = CIImage(cgImage: cg), finder = PageFinder(cg), quads = finder.quads(mode)
    let vertical = mode == .rightBound
    // Anything captured without opening the book, such as a cover, is only cropped; its color and shape are unchanged
    let cover = mode != .single && quads.count == 1
    var pages = [PageResult](), spreadLines = [TextLine](), any = false
    let whole = finder.found ? finder.outline(mode) : PageFinder.full
    let toSpread = Homography(whole).inverse
    for q in quads {
      guard let flat = render(warp(src, q)) else { continue }
      let s = cover ? (0, 0) : shear(flat, vertical: vertical)
      var aq = adjust(q, s, CGSize(width: flat.width, height: flat.height), vertical: vertical)
      var page = warp(src, aq)
      guard let big = upscaled(page) else { continue }
      let ocr = try await recognize(big)
      let hasText = ocr.text.filter { $0.isLetter }.count >= 2
      if !hasText { aq = q; page = warp(src, q) }
      any = any || hasText
      let h = Homography(aq)
      for l in ocr.lines { func t(_ p: CGPoint) -> CGPoint { toSpread.apply(h.apply(p)) }; spreadLines.append(TextLine(text: l.text, tl: t(l.tl), tr: t(l.tr), br: t(l.br), bl: t(l.bl))) }
      guard let straight = render(page), let img = finished(page, straight, ocr.lines, finish, keep: cover || !hasText) else { continue }
      log(String(format: "page %dx%d shear %.3f/%.3f text %d%@%@", img.width, img.height, s.0, s.1, ocr.text.count, hasText ? "" : " [as is]", hasPicture(straight) ? " [picture]" : ""))
      pages.append(PageResult(image: img, lines: ocr.lines, text: ocr.text))
    }
    guard let first = pages.first else { throw CocoaError(.fileReadCorruptFile) }
    if quads.count == 1 { return ShotResult(pages: pages, spread: first) }
    let sp = warp(src, whole)
    guard let raw = render(sp), let img = finished(sp, raw, spreadLines, finish, keep: !any) else { throw CocoaError(.fileReadCorruptFile) }
    return ShotResult(pages: pages, spread: PageResult(image: img, lines: spreadLines, text: pages.map(\.text).joined(separator: "\n")))
  }

  // MARK: Searchable PDF

  static func writePDF(_ pages: [(jpeg: URL, lines: [TextLine])], to url: URL, title: String) throws {
    guard let c = CGContext(url as CFURL, mediaBox: nil, [kCGPDFContextTitle: title] as CFDictionary) else { throw CocoaError(.fileWriteUnknown) }
    for p in pages {
      guard let img = load(p.jpeg) else { continue }
      let k = 72 / scannerDPI, W = CGFloat(img.width) * k, H = CGFloat(img.height) * k
      var box = CGRect(x: 0, y: 0, width: W, height: H)
      c.beginPage(mediaBox: &box)
      c.draw(img, in: box)
      c.setTextDrawingMode(.invisible)
      for l in p.lines where !l.text.isEmpty {
        func pt(_ q: CGPoint) -> CGPoint { CGPoint(x: q.x * W, y: (1 - q.y) * H) }
        let xs = [l.tl, l.tr, l.br, l.bl].map(pt), r = xs.reduce(CGRect(origin: xs[0], size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
        let vertical = r.height > r.width * 1.3 && l.text.count > 1
        let thick = max(2, vertical ? r.width : r.height), len = vertical ? r.height : r.width
        let font = CTFontCreateWithName("HiraginoSans-W3" as CFString, thick * 0.85, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: l.text, attributes: [.font: font]))
        let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        if w <= 0 { continue }
        c.saveGState()
        if vertical { c.translateBy(x: r.minX + thick * 0.15, y: r.maxY); c.rotate(by: -.pi / 2) }
        else { c.translateBy(x: r.minX, y: r.minY + thick * 0.15) }
        c.scaleBy(x: len / w, y: 1)
        c.textPosition = .zero
        CTLineDraw(line, c)
        c.restoreGState()
      }
      c.endPage()
    }
    c.closePDF()
  }
}

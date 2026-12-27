import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Vision

// Helper called by reocr.py. Built together with ../Sources/Core.swift.
//   vision prep   <book folder> <work folder>                   prepare the saved page images for OCR
//   vision read   <work folder> <key>...                        read each line found by NDL with Vision
//   vision finish <book folder> <work folder> <output> <title>  write book.json, the PDF and the text

struct PageRec: Codable { var id: UUID; var shot: Int; var side: Int; var file: String; var text: String; var lines: [TextLine]; var version: Int? }
struct BookFile: Codable { var mode: SpreadMode; var finish: Finish; var pages: [PageRec]; var spreads: [PageRec]?; var layout: String? }
struct Geo: Codable { var w: Int; var h: Int }
struct NewPage: Codable { var text: String; var lines: [TextLine]; var spread: [TextLine] } // spread: positions on the spread image

func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }
func scaled(_ i: CIImage, _ k: Float) -> CGImage? {
  let f = CIFilter.lanczosScaleTransform(); f.inputImage = i; f.scale = k; f.aspectRatio = 1
  return f.outputImage.flatMap(Core.render)
}
func png(_ cg: CGImage, _ u: URL) throws { try NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!.write(to: u) }
func key(_ p: PageRec) -> String { String(format: "%04d-%d", p.shot, p.side + 1) }
func readLine(_ cg: CGImage) async -> String {
  var q = RecognizeTextRequest()
  q.recognitionLevel = .accurate; q.usesLanguageCorrection = true
  q.recognitionLanguages = [Locale.Language(identifier: "ja-JP"), Locale.Language(identifier: "en-US")]
  let r = (try? await q.perform(on: cg)) ?? []
  return r.compactMap { $0.topCandidates(1).first?.string }.joined()
}

struct NDLLine: Codable { var box: [Double]; var text: String }
func same(_ s: String) -> String {   // same normalization as canon in fusion.py, ignoring spaces
  var t = s.precomposedStringWithCompatibilityMapping
  t = t.replacingOccurrences(of: "[“”″〝〟]", with: "\"", options: .regularExpression)
  t = t.replacingOccurrences(of: "[―—–─]", with: "―", options: .regularExpression)
  return t.replacingOccurrences(of: "\\s", with: "", options: .regularExpression)
}
func readAll(_ images: [CGImage?], _ jobs: Int) async -> [String] {   // reads up to `jobs` lines at a time
  await withTaskGroup(of: (Int, String).self) { g in
    var out = Array(repeating: "", count: images.count), next = 0
    func add() { guard next < images.count else { return }; let i = next, c = images[i]; next += 1; g.addTask { (i, c == nil ? "" : await readLine(c!)) } }
    for _ in 0..<max(1, jobs) { add() }
    for await (i, s) in g { out[i] = s; add() }
    return out
  }
}

let a = CommandLine.arguments
guard a.count > 3 else { fail("usage: vision prep|read|finish ...") }
let fm = FileManager.default

switch a[1] {
case "prep":
  let book = URL(fileURLWithPath: a[2]), work = URL(fileURLWithPath: a[3])
  let b = try JSONDecoder().decode(BookFile.self, from: Data(contentsOf: book.appendingPathComponent("book.json")))
  for d in ["x1", "x2"] { try fm.createDirectory(at: work.appendingPathComponent(d), withIntermediateDirectories: true) }
  // Use the saved page images as they are (redoing them from the originals shifts the crop slightly, so text would not line up with the PDF)
  var geo = [String: Geo]()
  for p in b.pages {
    guard let cg = Core.load(book.appendingPathComponent(p.file)), let two = scaled(CIImage(cgImage: cg), 2) else { fail("cannot read image " + p.file) }
    try png(cg, work.appendingPathComponent("x1/\(key(p)).png")); try png(two, work.appendingPathComponent("x2/\(key(p)).png"))
    geo[key(p)] = Geo(w: cg.width, h: cg.height)
  }
  try JSONEncoder().encode(geo).write(to: work.appendingPathComponent("geo.json"))
  print("prep \(geo.count) pages")

case "read":
  let work = URL(fileURLWithPath: a[2]), out = work.appendingPathComponent("v")
  try fm.createDirectory(at: out, withIntermediateDirectories: true)
  let jobs = Int(ProcessInfo.processInfo.environment["REOCR_JOBS"] ?? "") ?? 4
  for k in a.dropFirst(3) {
    guard let cg = Core.load(work.appendingPathComponent("x1/\(k).png")) else { fail("no image for " + k) }
    let lines = try JSONDecoder().decode([NDLLine].self, from: Data(contentsOf: work.appendingPathComponent("boxes/\(k).json")))
    let page = CIImage(cgImage: cg), raw = scaled(page, 2)!
    let rect = { (b: [Double], px: CGFloat, py: CGFloat) -> CGRect in
      let r = CGRect(x: b[0] * 2, y: b[1] * 2, width: (b[2] - b[0]) * 2, height: (b[3] - b[1]) * 2), v = r.height > r.width
      return r.insetBy(dx: -(v ? px : py) * 2, dy: -(v ? py : px) * 2)
    }
    let none = lines.map { _ in String?.none }
    var res: [String: [String?]] = ["raw2": none, "clean2": none, "wide2": none]
    guard !lines.isEmpty else { try JSONEncoder().encode(res).write(to: out.appendingPathComponent("\(k).json"), options: .atomic); continue }
    let first = await readAll(lines.map { raw.cropping(to: rect($0.box, 5, 7)) }, jobs)
    for (i, s) in first.enumerated() { res["raw2"]![i] = s }
    // Done if the first reading matches NDL. Otherwise read twice more with a different image and margin, so the mistakes differ
    let more = lines.indices.filter { same(first[$0]) != same(lines[$0].text) }
    if !more.isEmpty {
      let clean = scaled(Core.clean(page, gray: true), 2)!
      let r = await readAll(more.map { clean.cropping(to: rect(lines[$0].box, 5, 7)) } + more.map { raw.cropping(to: rect(lines[$0].box, 8, 20)) }, jobs)
      for (j, i) in more.enumerated() { res["clean2"]![i] = r[j]; res["wide2"]![i] = r[more.count + j] }
    }
    try JSONEncoder().encode(res).write(to: out.appendingPathComponent("\(k).json"), options: .atomic)
  }

case "finish":
  guard a.count > 5 else { fail("finish: missing arguments") }
  let book = URL(fileURLWithPath: a[2]), work = URL(fileURLWithPath: a[3]), out = URL(fileURLWithPath: a[4]), title = a[5]
  var b = try JSONDecoder().decode(BookFile.self, from: Data(contentsOf: book.appendingPathComponent("book.json")))
  let new = try JSONDecoder().decode([String: NewPage].self, from: Data(contentsOf: work.appendingPathComponent("fused.json")))
  for i in b.pages.indices { if let n = new[key(b.pages[i])] { b.pages[i].text = n.text; b.pages[i].lines = n.lines } }
  if var sp = b.spreads {
    for i in sp.indices {
      let ps = b.pages.filter { $0.shot == sp[i].shot }.sorted { $0.side < $1.side }
      guard !ps.isEmpty, ps.allSatisfy({ new[key($0)] != nil }) else { continue }
      sp[i].text = ps.map(\.text).joined(separator: "\n")
      sp[i].lines = ps.flatMap { new[key($0)]!.spread }
    }
    b.spreads = sp
  }
  try fm.createDirectory(at: out, withIntermediateDirectories: true)
  let shown = b.layout == "page" ? b.pages : (b.spreads ?? b.pages)
  try JSONEncoder().encode(b).write(to: out.appendingPathComponent("book.json"), options: .atomic)
  try shown.map(\.text).joined(separator: "\n\n").write(to: out.appendingPathComponent(title + ".txt"), atomically: true, encoding: .utf8)
  try Core.writePDF(shown.map { (jpeg: book.appendingPathComponent($0.file), lines: $0.lines) }, to: out.appendingPathComponent(title + ".pdf"), title: title)
  print("finish \(shown.count) sheets")
default: fail("unknown command " + a[1])
}


import AppKit
import SwiftUI

struct PageRec: Codable, Identifiable { var id = UUID(); var shot: Int; var side: Int; var file: String; var text: String; var lines: [TextLine]; var version: Int? }
enum Layout: String, Codable, CaseIterable { case spread, page
  var label: String { self == .spread ? "Spreads" : "Single pages" }
}
struct BookFile: Codable { var mode: SpreadMode; var finish: Finish; var pages: [PageRec]; var spreads: [PageRec]?; var layout: Layout? }

/// One book = one folder (raw: original captures, pages: single pages, views: spreads, book.json: OCR results)
@MainActor final class Library: ObservableObject {
  /// ~/Pictures/Mekuri unless the `libraryPath` default points somewhere else
  static let root = UserDefaults.standard.string(forKey: "libraryPath").map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("Mekuri")
  @Published var names: [String] = []
  @Published var title = ""
  @Published var pages: [PageRec] = []
  @Published var spreads: [PageRec] = []
  @Published var layout: Layout = .spread { didSet { if layout != oldValue { save() } } }
  /// Items shown in the list and written to the PDF
  var shown: [PageRec] { layout == .spread ? spreads : pages }
  @Published var mode: SpreadMode = .rightBound { didSet { if mode != oldValue { save() } } }
  @Published var finish: Finish = .clean { didSet { if finish != oldValue { save() } } }
  @Published var pending = 0
  @Published var ready = false
  @Published var notice = ""
  private var chain: Task<Void, Never>?
  private var nextShot = 1, loading = false
  let fm = FileManager.default
  var dir: URL { Self.root.appendingPathComponent(title) }

  init() {
    try? fm.createDirectory(at: Self.root, withIntermediateDirectories: true)
    refresh()
    let last = UserDefaults.standard.string(forKey: "lastBook") ?? ""
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
    open(names.contains(last) ? last : "Scan " + f.string(from: Date()))
    // Loading the OCR model for the first time can take tens of seconds, so do it up front
    Task.detached(priority: .userInitiated) {
      let c = CGContext(data: nil, width: 400, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: Core.srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
      c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
      _ = try? await Core.recognize(c.makeImage()!)
      await MainActor.run { self.ready = true }
    }
  }
  func refresh() {
    names = ((try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
      .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.map(\.lastPathComponent).sorted()
  }
  func open(_ raw: String) {
    var n = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    while n.hasPrefix(".") { n.removeFirst() }
    guard !n.isEmpty, pending == 0 else { return }
    loading = true; defer { loading = false }
    title = n; pages = []; spreads = []; layout = .spread; nextShot = 1; notice = ""
    for s in ["raw", "pages", "views"] { try? fm.createDirectory(at: dir.appendingPathComponent(s), withIntermediateDirectories: true) }
    if let d = try? Data(contentsOf: dir.appendingPathComponent("book.json")), let b = try? JSONDecoder().decode(BookFile.self, from: d) {
      mode = b.mode; finish = b.finish; pages = b.pages; spreads = b.spreads ?? []; layout = b.layout ?? .spread
    }
    // Rebuild anything processed by an earlier version from the original images
    let have = Set(spreads.filter { ($0.version ?? 0) >= Core.version }.map(\.shot)), old = Set(pages.map(\.shot)).subtracting(have).sorted()
    defer { for s in old { enqueue(s, nil, dropDuplicate: false) } }
    nextShot = (rawShots().max() ?? 0) + 1
    UserDefaults.standard.set(n, forKey: "lastBook")
    refresh()
  }
  func rawURL(_ s: Int) -> URL { dir.appendingPathComponent(String(format: "raw/%04d.jpg", s)) }
  func rawShots() -> [Int] { ((try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent("raw").path)) ?? []).compactMap { Int($0.replacingOccurrences(of: ".jpg", with: "")) }.sorted() }
  func save() {
    if loading || title.isEmpty { return }
    do { try JSONEncoder().encode(BookFile(mode: mode, finish: finish, pages: pages, spreads: spreads, layout: layout)).write(to: dir.appendingPathComponent("book.json"), options: .atomic) }
    catch { notice = "Could not save: \(error.localizedDescription)" }
  }

  func add(_ cg: CGImage, auto: Bool) {
    let s = nextShot; nextShot += 1
    // Save the original image first, so a capture is never lost even if processing fails
    do { try Core.saveJPEG(cg, rawURL(s), quality: 0.92) } catch { notice = "Could not save the original image: \(error.localizedDescription)" }
    enqueue(s, cg, dropDuplicate: auto)
  }
  private func enqueue(_ s: Int, _ image: CGImage?, dropDuplicate: Bool) {
    pending += 1
    let before = chain, u = rawURL(s), m = mode, f = finish, d = dir
    chain = Task {
      await before?.value
      defer { pending -= 1 }
      do {
        let made = try await Task.detached(priority: .userInitiated) { () -> [(PageRec, CGImage)] in
          func rec(_ i: Int, _ r: PageResult) -> (PageRec, CGImage) {
            let tag = UUID().uuidString.prefix(4)
            return (PageRec(shot: s, side: i, file: i < 0 ? "views/" + String(format: "%04d-", s) + tag + ".jpg" : "pages/" + String(format: "%04d-%d-", s, i + 1) + tag + ".jpg", text: r.text, lines: r.lines, version: Core.version), r.image)
          }
          guard let cg = image ?? Core.load(u) else { throw CocoaError(.fileReadCorruptFile) }
          let r = try await Core.process(cg, mode: m, finish: f)
          return r.pages.enumerated().map { rec($0.offset, $0.element) } + [rec(-1, r.spread)]
        }.value
        if dropDuplicate, let last = pages.map(\.shot).filter({ $0 < s }).max() {
          let a = pages.filter { $0.shot == last }.map(\.text).joined(), b = made.filter { $0.0.side >= 0 }.map(\.0.text).joined()
          if a.count > 60, Self.similarity(a, b) > 0.88 {
            try? fm.trashItem(at: u, resultingItemURL: nil)
            notice = "Same page as before, so one capture was removed (moved to the Trash)"
            return
          }
        }
        for (rec, img) in made { try Core.saveJPEG(img, d.appendingPathComponent(rec.file), quality: 0.8) }
        for p in pages + spreads where p.shot == s { try? fm.removeItem(at: url(p)) }
        pages.removeAll { $0.shot == s }; spreads.removeAll { $0.shot == s }
        pages.append(contentsOf: made.map(\.0).filter { $0.side >= 0 }); spreads.append(contentsOf: made.map(\.0).filter { $0.side < 0 })
        pages.sort { ($0.shot, $0.side) < ($1.shot, $1.side) }; spreads.sort { $0.shot < $1.shot }
        save()
      } catch { notice = "Could not process capture \(s): \(error.localizedDescription)" }
    }
  }
  /// Text similarity from overlapping two-character sequences (0...1)
  static func similarity(_ a: String, _ b: String) -> Double {
    func grams(_ s: String) -> [String: Int] { let c = Array(s.filter { !$0.isWhitespace }); var d = [String: Int](); if c.count > 1 { for i in 0..<(c.count - 1) { d[String(c[i...i+1]), default: 0] += 1 } }; return d }
    let x = grams(a), y = grams(b), n = x.values.reduce(0, +) + y.values.reduce(0, +)
    return n == 0 ? 0 : 2 * Double(x.reduce(0) { $0 + min($1.value, y[$1.key] ?? 0) }) / Double(n)
  }
  func undoLast() { if let s = (pages + spreads).map(\.shot).max() { remove(shot: s) } }
  func remove(shot s: Int) {
    try? fm.trashItem(at: rawURL(s), resultingItemURL: nil)
    for p in pages + spreads where p.shot == s { try? fm.trashItem(at: url(p), resultingItemURL: nil) }
    pages.removeAll { $0.shot == s }; spreads.removeAll { $0.shot == s }; save()
  }
  func remove(_ p: PageRec) { try? fm.trashItem(at: url(p), resultingItemURL: nil); pages.removeAll { $0.id == p.id }; save() }
  func rebuild() { for s in rawShots() { enqueue(s, nil, dropDuplicate: false) } }
  func url(_ p: PageRec) -> URL { dir.appendingPathComponent(p.file.contains("/") ? p.file : "pages/" + p.file) }

  func export() {
    let pdf = dir.appendingPathComponent(title + ".pdf"), txt = dir.appendingPathComponent(title + ".txt")
    let list = shown.map { (jpeg: url($0), lines: $0.lines) }, t = title, body = shown.map(\.text).joined(separator: "\n\n")
    notice = "Creating PDF…"
    Task {
      do {
        try await Task.detached { try Core.writePDF(list, to: pdf, title: t); try body.write(to: txt, atomically: true, encoding: .utf8) }.value
        notice = "Exported the PDF and text file"
        NSWorkspace.shared.activateFileViewerSelecting([pdf])
      } catch { notice = "Could not export: \(error.localizedDescription)" }
    }
  }
}

// Uses ObservableObject instead of @State (a macro) so that it builds with only the Command Line Tools
@MainActor final class ThumbState: ObservableObject { @Published var img: NSImage? }
@MainActor final class UIState: ObservableObject { @Published var naming = false; @Published var newName = ""; @Published var askRebuild = false }

struct Thumb: View {
  let url: URL
  let height: CGFloat
  @StateObject private var st = ThumbState()
  var body: some View {
    ZStack { Color.white; if let img = st.img { Image(nsImage: img).resizable().scaledToFit() } }
      .frame(height: height).clipShape(RoundedRectangle(cornerRadius: 4)).shadow(radius: 1)
      .task(id: url) {
        let u = url
        let cg = await Task.detached { () -> CGImage? in
          guard let s = CGImageSourceCreateWithURL(u as CFURL, nil) else { return nil }
          return CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 420] as CFDictionary)
        }.value
        if let cg { st.img = NSImage(cgImage: cg, size: .zero) }
      }
  }
}

struct ContentView: View {
  @StateObject private var cam = Camera()
  @StateObject private var lib = Library()
  @AppStorage("auto") private var auto = true
  @AppStorage("still") private var still = 1.0
  @AppStorage("sensitivity") private var sensitivity = 1.0
  @StateObject private var ui = UIState()

  var body: some View {
    HSplitView {
      VStack(spacing: 0) {
        ZStack(alignment: .bottom) {
          Preview(session: cam.session)
          HStack(spacing: 10) {
            if case .settling(let p) = cam.phase { ProgressView(value: p).progressViewStyle(.circular).controlSize(.small) }
            else { Circle().fill(cam.phase.color).frame(width: 12, height: 12) }
            Text(cam.phase.text).font(.title3.weight(.semibold))
          }
          .padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial, in: Capsule()).padding(14)
        }
        controls.padding(12)
      }.frame(minWidth: 520)
      sidebar.frame(minWidth: 300, idealWidth: 380)
    }
    .frame(minWidth: 900, minHeight: 620)
    .onAppear {
      cam.onCapture = { cg, a in DispatchQueue.main.async { lib.add(cg, auto: a) } }
      apply(); cam.start()
    }
    .onChange(of: auto) { apply() }.onChange(of: still) { apply() }.onChange(of: sensitivity) { apply() }
    .alert("New Book", isPresented: $ui.naming) {
      TextField("Title", text: $ui.newName)
      Button("Create") { lib.open(ui.newName); cam.forgetLast(); ui.newName = "" }
      Button("Cancel", role: .cancel) {}
    }
    .confirmationDialog("Rebuild all pages from the original images? Pages you deleted individually will come back.", isPresented: $ui.askRebuild) { Button("Rebuild") { lib.rebuild() } }
  }
  private func apply() { cam.configure(auto: auto, still: still, sensitivity: sensitivity) }

  private var controls: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Toggle("Auto capture", isOn: $auto).toggleStyle(.switch)
        Spacer()
        Button { lib.undoLast(); cam.forgetLast() } label: { Label("Undo last", systemImage: "arrow.uturn.backward") }
          .keyboardShortcut("z", modifiers: .command).disabled(lib.pages.isEmpty || lib.pending > 0)
        Button { cam.shoot() } label: { Label("Capture (Space)", systemImage: "camera") }
          .keyboardShortcut(.space, modifiers: []).buttonStyle(.borderedProminent)
      }
      HStack {
        Text("Still for \(still, specifier: "%.1f") s").monospacedDigit().frame(width: 130, alignment: .leading)
        Slider(value: $still, in: 0.4...3, step: 0.1)
        Text("Sensitivity"); Slider(value: $sensitivity, in: 0.25...4).frame(width: 110)
        Gauge(value: min(1, cam.motion / 0.05)) { EmptyView() }.gaugeStyle(.accessoryLinearCapacity).frame(width: 60).help("Motion in the frame")
      }.disabled(!auto)
      HStack {
        Picker("Binding", selection: $lib.mode) { ForEach(SpreadMode.allCases, id: \.self) { Text($0.label) } }
        Picker("Finish", selection: $lib.finish) { ForEach(Finish.allCases, id: \.self) { Text($0.label) } }
      }
    }
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Menu(lib.title) {
          ForEach(lib.names, id: \.self) { n in Button(n) { lib.open(n); cam.forgetLast() } }
          Divider(); Button("New Book…") { ui.naming = true }
        }.disabled(lib.pending > 0)
        Button { NSWorkspace.shared.open(lib.dir) } label: { Image(systemName: "folder") }.help("Open folder")
      }
      HStack {
        Text(lib.layout == .spread ? "Captures: \(lib.spreads.count) (pages: \(lib.pages.count))" : "Pages: \(lib.pages.count)")
        if lib.pending > 0 { ProgressView().controlSize(.small); Text("Processing \(lib.pending)") }
        else if !lib.ready { ProgressView().controlSize(.small); Text("Preparing OCR (you can already capture)") }
      }.foregroundStyle(.secondary).font(.callout)
      ScrollViewReader { sv in
        ScrollView {
          LazyVGrid(columns: [GridItem(.adaptive(minimum: lib.layout == .spread ? 170 : 125), spacing: 10)], spacing: 12) {
            ForEach(Array(lib.shown.enumerated()), id: \.element.id) { i, p in
              VStack(spacing: 3) {
                Thumb(url: lib.url(p), height: lib.layout == .spread ? 135 : 190)
                Text(p.text.isEmpty ? "\(i + 1) (no text)" : "\(i + 1)").font(.caption).foregroundStyle(.secondary)
              }
              .id(p.id)
              .onTapGesture(count: 2) { NSWorkspace.shared.open(lib.url(p)) }
              .contextMenu {
                Button("Open") { NSWorkspace.shared.open(lib.url(p)) }
                Button("Copy text") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(p.text, forType: .string) }
                Divider()
                if lib.layout == .page { Button("Delete this page", role: .destructive) { lib.remove(p) }.disabled(lib.pending > 0) }
                Button("Delete this capture", role: .destructive) { lib.remove(shot: p.shot) }.disabled(lib.pending > 0)
              }
            }
          }.padding(4)
        }
        .onChange(of: lib.shown.count) { if let l = lib.shown.last { withAnimation { sv.scrollTo(l.id, anchor: .bottom) } } }
      }
      Picker("PDF layout", selection: $lib.layout) { ForEach(Layout.allCases, id: \.self) { Text($0.label) } }.pickerStyle(.segmented)
      if !lib.notice.isEmpty { Text(lib.notice).font(.callout).foregroundStyle(.secondary) }
      HStack {
        Button("Rebuild all pages…") { ui.askRebuild = true }.disabled(lib.pending > 0 || lib.rawShots().isEmpty)
        Spacer()
        Button { lib.export() } label: { Label("Export PDF", systemImage: "square.and.arrow.up") }
          .keyboardShortcut("e", modifiers: .command).disabled(lib.pages.isEmpty || lib.pending > 0)
      }
    }.padding(12)
  }
}

@main struct S1ScanApp: App {
  var body: some Scene {
    Window("Mekuri", id: "main") { ContentView() }.defaultSize(width: 1200, height: 780)
  }
}

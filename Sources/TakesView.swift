import AVFoundation
import Combine
import ImageIO
import SwiftUI
import UIKit
#if targetEnvironment(simulator)
import CoreMedia
import VideoToolbox
#endif

// TOMADAS (0.16.0): a fila do iPhone e a lista da nuvem, sem página web. O que está aqui toca sem internet; o que está na nuvem mostra a
// última lista guardada quando a rede falta. Compartilhar, renomear e lixeira continuam na Galeria completa.

// ------------------------------------------------------------------ miniaturas
/// 1º quadro de verdade da tomada, na cor normal. Uma por vez, em fila própria; fica guardada (memória e disco) e nunca é refeita
enum TakeThumbs {
  private static let memory: NSCache<NSString, UIImage> = { let c = NSCache<NSString, UIImage>(); c.countLimit = 200; return c }()
  private static let work = DispatchQueue(label: "cowboy.miniaturas", qos: .utility)
  nonisolated(unsafe) private static var failed = Set<String>()   // só na fila
  private static let folder: URL = {
    let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("CowboyMiniaturas")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
  }()
  private static func file(_ key: String) -> URL { folder.appendingPathComponent(key.replacingOccurrences(of: "/", with: "_") + ".jpg") }
  static func ready(_ key: String) -> UIImage? { memory.object(forKey: key as NSString) }
  static func put(_ key: String, _ i: UIImage) { memory.setObject(i, forKey: key as NSString) }
  static func forget(_ key: String) { memory.removeObject(forKey: key as NSString); work.async { try? FileManager.default.removeItem(at: file(key)) } }
  private static func saved(_ key: String) -> UIImage? {
    guard let d = try? Data(contentsOf: file(key)), let i = UIImage(data: d)?.preparingForDisplay() else { return nil }
    put(key, i); return i
  }
  private static func keep(_ key: String, _ d: Data) -> UIImage? {
    guard let i = UIImage(data: d)?.preparingForDisplay() else { return nil }
    try? d.write(to: file(key), options: .atomic); put(key, i); return i
  }

  static func local(_ id: String, whole: Bool) async -> UIImage? {
    if let i = ready(id) { return i }
    return await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in work.async { c.resume(returning: make(id, whole)) } }
  }
  private static func make(_ id: String, _ whole: Bool) -> UIImage? {
    if let i = ready(id) ?? saved(id) { return i }
    if whole, !failed.contains(id), !RecGate.recording, let p = CloudStream.shared.localPieces(id), p.count > 1, let tmp = TakeFrame.join(p[0].url, p[1].url, name: id) {
      defer { try? FileManager.default.removeItem(at: tmp) }
      let made = autoreleasepool { () -> UIImage? in
        guard let pb = TakeFrame.first(tmp), let d = TakeColor.jpeg(pb, TakeInfo.load(id, header: p[0].url), side: 360) else { return nil }
        return keep(id, d)
      }
      if let made { return made }
      failed.insert(id)
    }
    // a foto que a câmera guardou no começo da tomada (pode estar cinza, em Log): só enquanto não dá pra fazer a boa
    guard let d = try? Data(contentsOf: CloudStream.shared.sideFile(id, kind: "thumb")) else { return nil }
    return UIImage(data: d)?.preparingForDisplay()
  }

  static func cloud(_ id: String, _ url: URL) async -> UIImage? {
    let key = "nuvem-" + id
    if let i = ready(key) { return i }
    if let i = await withCheckedContinuation({ (c: CheckedContinuation<UIImage?, Never>) in work.async { c.resume(returning: saved(key)) } }) { return i }
    guard url.host == CloudStream.origin.host, let cookie = await CowboyCloud.shared.cookieNow() else { return nil }
    var r = URLRequest(url: url); r.setValue(cookie, forHTTPHeaderField: "Cookie")
    guard let (d, a) = try? await CloudShelf.http.data(for: r), (a as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in work.async { c.resume(returning: shrink(d).flatMap { keep(key, $0) }) } }
  }
  /// foto inteira vira miniatura sem abrir a imagem toda na memória
  private static func shrink(_ d: Data) -> Data? {
    let o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 360]
    guard let s = CGImageSourceCreateWithData(d as CFData, nil), let i = CGImageSourceCreateThumbnailAtIndex(s, 0, o as CFDictionary) else { return nil }
    return UIImage(cgImage: i).jpegData(compressionQuality: 0.8)
  }
}

// ------------------------------------------------------------------ nuvem
struct CloudTake: Identifiable, Equatable {
  let id: String, name: String, detail: String
  var ms = 0, bytes: Int64 = 0, fps = 30.0, photo = false
  var phase = "", state = "", pct = 0
  var thumb: URL?, hls: URL?, wake: URL?
  var meta = CloudStream.Meta()
  /// a nuvem está trabalhando nela agora
  var preparing: Bool { hls == nil && !photo && (state == "gerando" || state == "na fila" || phase == "organizando") }
  /// a cópia leve saiu da nuvem pra dar espaço: pedir de novo faz ela voltar
  var asleep: Bool { hls == nil && !photo && state == "liberado" && wake != nil }
  var status: String {
    if photo { return "Foto: veja na Galeria completa" }
    if hls != nil { return "" }
    switch phase {
    case "gravando": return "gravando agora"
    case "subindo": return "ainda subindo"
    case "esperando": return "falta o iPhone mandar o resto"
    case "interrompida", "incompleta": return "chegou incompleta na nuvem"
    default: break
    }
    switch state {
    case "gerando": return pct > 0 ? "preparando \(pct)%" : "preparando"
    case "na fila": return "na fila pra preparar"
    case "liberado": return "toque pra preparar"
    case "sem suporte": return "este formato não toca aqui"
    case "falhou": return "não deu pra preparar: veja na Galeria completa"
    default: return "organizando"
    }
  }
}
struct CloudGroup: Identifiable, Equatable { let id: String; let title: String; var takes: [CloudTake] }

@MainActor final class CloudShelf: ObservableObject {
  static let shared = CloudShelf()
  nonisolated static let http: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.httpShouldSetCookies = false; c.timeoutIntervalForRequest = 20; c.urlCache = nil
    return URLSession(configuration: c, delegate: CowboyNoRedirect(), delegateQueue: nil)
  }()
  @Published private(set) var groups: [CloudGroup] = []
  @Published private(set) var loading = false
  @Published private(set) var message = ""
  @Published private(set) var oldFrom: Date?      // a lista da tela é a guardada, deste horário
  private var loadedAt: Date?, whose = "", frozen = false
  var busy: Bool { groups.contains { $0.takes.contains { $0.preparing } } }

  func load() async {
    guard !loading, !frozen else { return }
    loading = true; defer { loading = false }
    let owner = CowboyCloud.shared.owner ?? ""
    if owner != whose { groups = []; loadedAt = nil; oldFrom = nil; whose = owner }
    if groups.isEmpty, !owner.isEmpty, let old = await Task.detached(operation: { Self.saved(owner) }).value { groups = old.groups; loadedAt = old.at; oldFrom = old.at }
    guard let cookie = await CowboyCloud.shared.cookieNow() else { fail("Entre na conta Cowboy pra ver o que está na nuvem."); return }
    do {
      var r = URLRequest(url: URL(string: "/api/rec/list", relativeTo: CloudStream.origin)!.absoluteURL)
      r.setValue(cookie, forHTTPHeaderField: "Cookie")
      let (d, a) = try await Self.http.data(for: r), code = (a as? HTTPURLResponse)?.statusCode ?? 0
      if code == 401 || code == 403 || (300..<400).contains(code) { fail("Entre de novo na conta Cowboy pra ver o que está na nuvem."); return }
      guard code == 200, let g = await Task.detached(operation: { Self.parse(d) }).value else { fail("A nuvem não respondeu direito."); return }
      if groups != g { groups = g }
      message = ""; oldFrom = nil; loadedAt = Date()
      if !owner.isEmpty { Task.detached(priority: .utility) { Self.keep(d, owner) } }
    } catch {
      if Task.isCancelled { return }
      fail(DeviceStatus.shared.net == .none ? "Sem internet." : "A nuvem não respondeu.")
    }
  }
  private func fail(_ t: String) { message = t; oldFrom = groups.isEmpty ? nil : loadedAt }

  /// pede a cópia leve de volta; só diz que está preparando se a nuvem respondeu
  func wake(_ t: CloudTake) async {
    guard let url = t.wake, url.host == CloudStream.origin.host, let cookie = await CowboyCloud.shared.cookieNow() else { message = "Entre na conta Cowboy pra preparar o vídeo."; return }
    var r = URLRequest(url: url); r.setValue(cookie, forHTTPHeaderField: "Cookie")
    guard (try? await Self.http.data(for: r)) != nil else { fail(DeviceStatus.shared.net == .none ? "Sem internet." : "A nuvem não respondeu."); return }
    try? await Task.sleep(nanoseconds: 800_000_000)
    await load()
  }
  /// estrela, cena, número e anotação de tomada que já não está no iPhone
  func note(_ id: String, _ m: CloudStream.Meta) async -> Bool {
    guard let cookie = await CowboyCloud.shared.cookieNow() else { return false }
    var b = m.json; b["take"] = id
    var r = URLRequest(url: URL(string: "/api/rec/take", relativeTo: CloudStream.origin)!.absoluteURL)
    r.httpMethod = "PATCH"; r.httpBody = try? JSONSerialization.data(withJSONObject: b)
    r.setValue(cookie, forHTTPHeaderField: "Cookie"); r.setValue("application/json", forHTTPHeaderField: "Content-Type")
    guard let (_, a) = try? await Self.http.data(for: r), (a as? HTTPURLResponse)?.statusCode == 200 else { return false }
    for g in groups.indices { for k in groups[g].takes.indices where groups[g].takes[k].id == id { groups[g].takes[k].meta = m } }
    return true
  }

  nonisolated static func cookies(_ header: String) -> [HTTPCookie] {
    header.components(separatedBy: "; ").compactMap { pair in
      guard let cut = pair.firstIndex(of: "="), let host = CloudStream.origin.host else { return nil }
      return HTTPCookie(properties: [.name: String(pair[..<cut]), .value: String(pair[pair.index(after: cut)...]), .domain: host, .path: "/", .secure: "TRUE"])
    }
  }

  // ---- última lista, por conta
  private struct Saved: Codable { var owner: String; var at: Date; var data: Data }
  nonisolated private static var savedFile: URL {
    let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CowboyNuvem")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u.appendingPathComponent("lista.json")
  }
  nonisolated private static func keep(_ d: Data, _ owner: String) {
    if let j = try? JSONEncoder().encode(Saved(owner: owner, at: Date(), data: d)) { try? j.write(to: savedFile, options: .atomic) }
  }
  nonisolated private static func saved(_ owner: String) -> (groups: [CloudGroup], at: Date)? {
    guard let j = try? Data(contentsOf: savedFile), let s = try? JSONDecoder().decode(Saved.self, from: j), s.owner == owner, let g = parse(s.data) else { return nil }
    return (g, s.at)
  }

  // ---- resposta de /api/rec/list
  nonisolated static func parse(_ d: Data) -> [CloudGroup]? {
    guard let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let list = j["sessions"] as? [[String: Any]] else { return nil }
    return list.compactMap { s -> CloudGroup? in
      guard let sid = s["id"] as? String, let takes = s["takes"] as? [[String: Any]], !takes.isEmpty else { return nil }
      let title = (s["title"] as? String) ?? "Gravação", auto = (s["auto_title"] as? Bool) ?? false
      let out = takes.enumerated().compactMap { n, k in take(k, sid: sid, title: title, auto: auto, number: takes.count > 1 ? n + 1 : 0) }
      return out.isEmpty ? nil : CloudGroup(id: sid, title: title, takes: out)
    }
  }
  nonisolated private static func link(_ v: Any?) -> URL? {
    guard let t = v as? String, !t.isEmpty else { return nil }
    return URL(string: t, relativeTo: CloudStream.origin)?.absoluteURL
  }
  nonisolated private static func take(_ k: [String: Any], sid: String, title: String, auto: Bool, number: Int) -> CloudTake? {
    guard let id = k["id"] as? String else { return nil }
    let ai = ((k["ai"] as? [String: Any])?["title"] as? String) ?? ""
    let base = auto && !ai.isEmpty ? ai : title
    var t = CloudTake(id: id, name: number > 0 ? "\(base) · \(number)" : base, detail: (k["label"] as? String) ?? "")
    t.ms = (k["duration_ms"] as? NSNumber)?.intValue ?? 0
    t.bytes = (k["bytes"] as? NSNumber)?.int64Value ?? 0
    t.photo = (k["kind"] as? String) == "photo"
    t.phase = (k["phase"] as? String) ?? ""
    if let f = ((k["media"] as? [String: Any])?["fps"] as? NSNumber)?.doubleValue, f >= 1, f <= 480 { t.fps = f }
    if let h = k["hls"] as? [String: Any] { t.state = (h["state"] as? String) ?? ""; t.pct = (h["pct"] as? NSNumber)?.intValue ?? 0 }
    let side = (k["side"] as? [String: Any]) ?? [:]
    t.thumb = link(side["thumb"]); t.hls = link(side["hls"])
    if let f = k["file"] as? String, let e = f.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.~"))) { t.wake = link("/api/rec/hls/\(sid)/\(e)/master.m3u8") }
    t.meta = meta(k)
    return t
  }
  nonisolated private static func meta(_ k: [String: Any]) -> CloudStream.Meta {
    var m = CloudStream.Meta()
    m.good = k["good"] as? Bool; m.scene = k["scene"] as? String; m.note = k["note"] as? String
    m.shot = (k["shot"] as? NSNumber)?.intValue
    if let l = k["marks"] as? [[String: Any]] {
      let marks = l.compactMap { x -> CloudStream.Mark? in
        guard let at = (x["at"] as? NSNumber)?.doubleValue else { return nil }
        return CloudStream.Mark(at: at, k: (x["k"] as? String) ?? "marca", text: x["text"] as? String)
      }
      if !marks.isEmpty { m.marks = marks }
    }
    return m
  }
  #if targetEnvironment(simulator)
  func demo(_ json: String, message m: String = "", old: Date? = nil) { frozen = true; groups = Self.parse(Data(json.utf8)) ?? []; message = m; oldFrom = old }
  #endif
}

// ------------------------------------------------------------------ o que dá pra fazer com uma tomada do iPhone
enum TakeAct: String, Identifiable {
  case play, star, plain, first, pause, go, retry, drop
  var id: String { rawValue }
  var title: String {
    switch self {
    case .play: return "Assistir"
    case .star: return "Marcar como boa"
    case .plain: return "Tirar a estrela"
    case .first: return "Subir primeiro"
    case .pause: return "Pausar o envio"
    case .go: return "Continuar o envio"
    case .retry: return "Tentar de novo"
    case .drop: return "Apagar do iPhone"
    }
  }
  var icon: String {
    switch self {
    case .play: return "play.fill"
    case .star: return "star"
    case .plain: return "star.slash"
    case .first: return "arrow.up.to.line"
    case .pause: return "pause.fill"
    case .go: return "arrow.up"
    case .retry: return "arrow.clockwise"
    case .drop: return "trash"
    }
  }
  /// só o que funciona agora (com tudo pausado, pausar ou adiantar uma não muda nada)
  static func list(_ r: CloudStream.Row, allPaused: Bool, signed: Bool) -> [TakeAct] {
    var out: [TakeAct] = r.playable ? [.play] : []
    out.append(r.meta.good == true ? .plain : .star)
    let open = r.phase == .sending || r.phase == .waiting || r.phase == .paused
    if open, !allPaused {
      if !r.first { out.append(.first) }
      out.append(r.phase == .paused ? .go : .pause)
    }
    // de outra conta: quem envia é ela, reenviar daqui mandaria a filmagem pra conta errada
    if r.phase == .kept, signed, !r.why.hasPrefix("gravada na conta") { out.append(.retry) }
    if r.phase != .recording { out.append(.drop) }
    return out
  }
}

// ------------------------------------------------------------------ peças
private enum TakeText {
  private static func f(_ p: String) -> DateFormatter { let d = DateFormatter(); d.locale = Locale(identifier: "pt_BR"); d.dateFormat = p; return d }
  private static let hour = f("HH:mm"), day = f("dd/MM HH:mm")
  static func when(_ d: Date) -> String { Calendar.current.isDateInToday(d) ? hour.string(from: d) : day.string(from: d) }
  static func facts(_ ms: Int, _ bytes: Int64) -> String {
    var l: [String] = []
    if ms > 0 { l.append(takeClockText(Double(ms) / 1000, fine: false)) }
    if bytes > 0 { l.append(Kit.size(bytes)) }
    return l.joined(separator: " · ")
  }
}
private struct TakeThumb: View {
  let key: String, playable: Bool
  let load: () async -> UIImage?
  @State private var image: UIImage?
  init(key: String, playable: Bool, load: @escaping () async -> UIImage?) {
    self.key = key; self.playable = playable; self.load = load
    _image = State(initialValue: TakeThumbs.ready(key))
  }
  var body: some View {
    ZStack {
      Color(white: 0.16)
      if let image { Image(uiImage: image).resizable().scaledToFill() } else { Image(systemName: "film").font(.system(size: 20)).foregroundStyle(.white.opacity(0.35)) }
      if playable { Image(systemName: "play.fill").font(.system(size: 15, weight: .bold)).foregroundStyle(.white).shadow(color: .black, radius: 4) }
    }
    .frame(width: 62, height: 84).clipShape(RoundedRectangle(cornerRadius: 10))
    .task(id: key + (playable ? "1" : "0")) { if let i = await load() { image = i } }
  }
}
/// estrela, cena e número (só o que existe)
private struct TakeTags: View {
  let meta: CloudStream.Meta
  private var place: String { [meta.scene ?? "", meta.shot.map(String.init) ?? ""].filter { !$0.isEmpty }.joined(separator: " / ") }
  var body: some View {
    HStack(spacing: 6) {
      if meta.good == true { Image(systemName: "star.fill").foregroundStyle(Kit.gold).accessibilityLabel("Tomada boa") }
      if !place.isEmpty { HStack(spacing: 3) { Image(systemName: "film"); Text(verbatim: place).lineLimit(1) }.foregroundStyle(.white.opacity(0.7)) }
      if !(meta.note ?? "").isEmpty { Image(systemName: "text.bubble").foregroundStyle(.white.opacity(0.7)).accessibilityLabel("Tem anotação") }
    }.font(.system(size: 12, weight: .semibold))
  }
}

/// uma tomada do iPhone; só se refaz se ELA mudar (a lista inteira muda ~2x por segundo enquanto sobe)
private struct PhoneCell: View, Equatable {
  let row: CloudStream.Row, allPaused: Bool, signed: Bool
  let run: (TakeAct) -> Void
  nonisolated static func == (a: PhoneCell, b: PhoneCell) -> Bool { a.row == b.row && a.allPaused == b.allPaused && a.signed == b.signed }
  private var part: Double { row.bytes > 0 ? min(1, Double(row.sent) / Double(row.bytes)) : 0 }
  private var look: (icon: String, text: String, color: Color) {
    switch row.phase {
    case .recording: return ("record.circle", "gravando", Kit.red)
    case .sending: return ("arrow.up.circle.fill", "subindo \(Int(part * 100))%", .white)
    case .waiting: return ("clock", row.why.isEmpty ? "esperando" : row.why, .white.opacity(0.8))
    case .paused: return ("pause.circle.fill", "pausada", .white.opacity(0.8))
    case .kept: return ("exclamationmark.triangle.fill", "guardada só no iPhone", Kit.gold)
    case .done: return ("checkmark.icloud.fill", "na nuvem", Color(red: 0.35, green: 0.85, blue: 0.45))
    }
  }
  private var name: String { row.title.hasPrefix("iPhone ") ? TakeText.when(row.created) : row.title }
  private var reason: String { row.phase == .waiting ? "" : row.why }
  var body: some View {
    HStack(spacing: 12) {
      HStack(spacing: 12) {
        TakeThumb(key: row.id, playable: row.playable) { await TakeThumbs.local(row.id, whole: row.playable) }
        info
      }
      .contentShape(Rectangle()).onTapGesture { if row.playable { run(.play) } }
      .accessibilityElement(children: .combine).accessibilityAddTraits(row.playable ? .isButton : [])
      Menu {
        ForEach(TakeAct.list(row, allPaused: allPaused, signed: signed)) { a in
          Button(role: a == .drop ? .destructive : nil) { run(a) } label: { Label(a.title, systemImage: a.icon) }
        }
      } label: { Image(systemName: "ellipsis").font(.system(size: 17, weight: .bold)).foregroundStyle(.white).frame(width: 46, height: 64).contentShape(Rectangle()) }
      .accessibilityLabel("Opções da tomada")
    }
  }
  private var info: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) { Text(name).font(.system(size: 16, weight: .bold)).lineLimit(1); TakeTags(meta: row.meta) }
      Text(TakeText.facts(row.ms, row.bytes)).font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(.white.opacity(0.65))
      HStack(spacing: 5) {
        Image(systemName: look.icon); Text(look.text).lineLimit(2).monospacedDigit().layoutPriority(1)
        if row.first, row.phase == .sending || row.phase == .waiting { Image(systemName: "arrow.up.to.line").foregroundStyle(Kit.gold).accessibilityLabel("Sobe primeiro") }
      }.font(.system(size: 13, weight: .semibold)).foregroundStyle(look.color)
      if row.phase != .done, row.phase != .recording { TakeBar(part: part, color: row.phase == .sending ? Kit.gold : .white.opacity(0.5)) }
      if !reason.isEmpty { Text(reason).font(.system(size: 12)).foregroundStyle(.white.opacity(0.7)).lineLimit(3).fixedSize(horizontal: false, vertical: true) }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}
private struct TakeBar: View {
  let part: Double, color: Color
  var body: some View {
    GeometryReader { g in
      ZStack(alignment: .leading) { Capsule().fill(.white.opacity(0.15)); Capsule().fill(color).frame(width: g.size.width * CGFloat(part)) }
    }.frame(height: 4).accessibilityHidden(true)
  }
}

// ------------------------------------------------------------------ aba "No iPhone"
private struct PhonePane: View {
  let owner: String?
  let play: (TakeSource) -> Void
  @ObservedObject private var stream = CloudStream.shared
  @ObservedObject private var device = DeviceStatus.shared
  @State private var wifiOnly = CloudStream.wifiOnly
  @State private var paused = CloudStream.pausedAll
  @State private var freeing = false
  @State private var drop: CloudStream.Row?
  @State private var dropSafe = false      // o título não muda enquanto o aviso fecha
  init(owner: String?, play: @escaping (TakeSource) -> Void) { self.owner = owner; self.play = play }

  private var left: Int64 { stream.rows.reduce(Int64(0)) { $0 + ($1.phase == .done ? 0 : max(0, $1.bytes - $1.sent)) } }
  private var safe: [CloudStream.Row] { stream.rows.filter { $0.phase == .done } }
  private var safeBytes: Int64 { safe.reduce(Int64(0)) { $0 + $1.bytes } }
  private var moving: Bool { stream.rows.contains { $0.phase == .sending } }
  private var mbps: Double {
    #if targetEnvironment(simulator)
    if let d = Demo.mbps { return d }
    #endif
    return stream.uploadMbps
  }
  var body: some View {
    VStack(spacing: 8) {
      if !stream.notice.isEmpty { KitBanner(level: .warn, text: stream.notice, close: { stream.notice = "" }).padding(.horizontal, 12) }
      stats
      switches
      if stream.rows.isEmpty { empty } else { list }
    }
    .alert("Liberar espaço?", isPresented: $freeing) {
      Button("Liberar") { let ids = safe.map(\.id); CloudStream.shared.freeUp(); ids.forEach { TakeThumbs.forget($0) } }
      Button("Cancelar", role: .cancel) {}
    } message: { Text(freeText) }
    .alert(dropSafe ? "Apagar do iPhone?" : "Apagar e perder a gravação?", isPresented: dropping, presenting: drop) { r in
      Button(dropSafe ? "Apagar do iPhone" : "Apagar e perder", role: .destructive) { CloudStream.shared.discard(r.id); TakeThumbs.forget(r.id) }
      Button("Cancelar", role: .cancel) {}
    } message: { r in Text(warning(r)) }
  }
  private var dropping: Binding<Bool> { Binding(get: { drop != nil }, set: { if !$0 { drop = nil } }) }
  private var freeText: String {
    let n = safe.count, many = n == 1 ? "1 tomada" : "\(n) tomadas"
    return "Saem do iPhone até \(Kit.size(safeBytes)), de \(many). A nuvem já confirmou que recebeu tudo por inteiro. O que ainda não subiu fica."
  }
  private func warning(_ r: CloudStream.Row) -> String {
    let long = takeClockText(Double(r.ms) / 1000, fine: false)
    if r.phase == .done { return "Some só a cópia deste iPhone (\(Kit.size(r.bytes))). A nuvem já tem esta tomada inteira." }
    if r.phase != .kept, r.sent > 0 { return "Esta tomada de \(long) ainda NÃO está inteira na nuvem: chegaram \(Kit.size(r.sent)) de \(Kit.size(r.bytes)). Apagando agora, o resto se perde e não tem volta." }
    return "Esta tomada de \(long) (\(Kit.size(r.bytes))) NÃO está inteira na nuvem. Apagando daqui, a gravação se perde e não tem volta."
  }
  private func stat(_ icon: String, _ text: String, _ label: String, _ color: Color = .white) -> some View {
    HStack(spacing: 5) { Image(systemName: icon).foregroundStyle(.white.opacity(0.65)); Text(text).monospacedDigit().foregroundStyle(color) }
      .font(.system(size: 15, weight: .bold)).lineLimit(1).fixedSize().accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue(text)
  }
  private var stats: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 16) {
        if device.freeGB > 0 { stat("internaldrive", Kit.size(Int64(device.freeGB * 1e9)), "Espaço livre no iPhone", device.freeGB < 10 ? Kit.red : .white) }
        if left > 0 { stat("icloud.and.arrow.up", Kit.size(left), "Falta subir") }
        if moving, left > 0, mbps > 0.5 {
          stat("speedometer", String(format: "%.0f Mb/s", mbps), "Velocidade")
          stat("clock", CloudStream.short(Double(left) * 8 / (mbps * 1e6)), "Tempo estimado")
        }
        Spacer(minLength: 0)
      }
      if !stream.line.isEmpty { Text(stream.line).font(.system(size: 13)).foregroundStyle(.white.opacity(0.7)).lineLimit(2) }
    }.padding(.horizontal, 16).frame(maxWidth: .infinity, alignment: .leading)
  }
  private var switches: some View {
    HStack(spacing: 8) {
      KitPill(text: "Só Wi-Fi", icon: "wifi", on: wifiOnly) { Kit.tap(); wifiOnly.toggle(); CloudStream.wifiOnly = wifiOnly }
        .accessibilityValue(wifiOnly ? "ligado" : "desligado")
      KitPill(text: paused ? "Envios pausados" : "Pausar envios", icon: "pause.fill", on: paused) { Kit.tap(); paused.toggle(); CloudStream.pausedAll = paused }
      if !safe.isEmpty { KitPill(text: "Liberar espaço", icon: "sparkles") { freeing = true } }
      Spacer(minLength: 0)
    }.lineLimit(1).minimumScaleFactor(0.8).padding(.horizontal, 12)
  }
  private var empty: some View {
    VStack(spacing: 10) {
      Image(systemName: "film.stack").font(.system(size: 38)).foregroundStyle(.white.opacity(0.4))
      Text("Nenhuma tomada neste iPhone").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }
  private var list: some View {
    List {
      ForEach(stream.rows) { r in
        PhoneCell(row: r, allPaused: paused, signed: owner != nil) { act($0, r) }.equatable()
          .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 6)).listRowBackground(Color.clear).listRowSeparatorTint(.white.opacity(0.14))
          .swipeActions(edge: .trailing, allowsFullSwipe: false) { swipe(r, [.drop, .retry]) }
          .swipeActions(edge: .leading, allowsFullSwipe: false) { swipe(r, [.first, .pause, .go]) }
      }
    }.listStyle(.plain).scrollContentBackground(.hidden)
  }
  @ViewBuilder private func swipe(_ r: CloudStream.Row, _ want: [TakeAct]) -> some View {
    let can = TakeAct.list(r, allPaused: paused, signed: owner != nil)
    ForEach(want.filter { can.contains($0) }) { a in
      Button { act(a, r) } label: { Label(a.title, systemImage: a.icon) }.tint(shade(a))
    }
  }
  private func shade(_ a: TakeAct) -> Color {
    switch a {
    case .drop: return Kit.red
    case .first, .retry: return Color.orange
    default: return Color.gray
    }
  }
  private func act(_ a: TakeAct, _ r: CloudStream.Row) {
    let s = CloudStream.shared
    switch a {
    case .play: play(.local(r))
    case .star: Kit.tap(.medium); s.setMeta(r.id) { $0.good = true }
    case .plain: Kit.tap(); s.setMeta(r.id) { $0.good = false }
    case .first: Kit.tap(); s.prioritize(r.id)
    case .pause: Kit.tap(); s.setPaused(r.id, true)
    case .go: Kit.tap(); s.setPaused(r.id, false)
    case .retry: if let owner { Kit.tap(); s.retry(r.id, owner: owner) }
    case .drop: dropSafe = r.phase == .done; drop = r
    }
  }
}

// ------------------------------------------------------------------ aba "Na nuvem"
private struct CloudCell: View {
  let take: CloudTake, playable: Bool, waking: Bool, offline: Bool
  let tap: () -> Void
  private var status: String {
    if waking { return "pedindo pra nuvem preparar" }
    if playable { return take.hls == nil || offline ? "toca a cópia do iPhone" : take.status }
    return offline && (take.hls != nil || take.asleep) ? "precisa de internet" : take.status
  }
  var body: some View {
    Button(action: tap) {
      HStack(spacing: 12) {
        TakeThumb(key: "nuvem-" + take.id, playable: playable) { if let u = take.thumb { return await TakeThumbs.cloud(take.id, u) }; return nil }
        VStack(alignment: .leading, spacing: 4) {
          Text(take.name).font(.system(size: 15, weight: .bold)).lineLimit(2).multilineTextAlignment(.leading)
          Text(TakeText.facts(take.ms, take.bytes)).font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(.white.opacity(0.65))
          TakeTags(meta: take.meta)
          if !status.isEmpty { Text(status).font(.system(size: 13, weight: .semibold)).monospacedDigit().foregroundStyle(.white.opacity(0.8)) }
          if take.preparing, take.pct > 0 { TakeBar(part: Double(min(100, take.pct)) / 100, color: Kit.gold) }
        }.frame(maxWidth: .infinity, alignment: .leading)
        if take.asleep, !playable, !offline { Image(systemName: "arrow.clockwise").font(.system(size: 16, weight: .bold)).foregroundStyle(Kit.gold).frame(width: 40) }
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).disabled(!playable && (offline || !take.asleep || waking))
  }
}
private struct CloudPane: View {
  let play: (TakeSource) -> Void
  let openGallery: () -> Void
  @ObservedObject private var shelf = CloudShelf.shared
  @ObservedObject private var device = DeviceStatus.shared
  @State private var here: [String: CloudStream.Row] = [:]   // tomada da nuvem que ainda está inteira neste iPhone
  @State private var waking = ""
  init(play: @escaping (TakeSource) -> Void, openGallery: @escaping () -> Void) { self.play = play; self.openGallery = openGallery }

  private var note: String {
    guard let d = shelf.oldFrom else { return shelf.message }
    return shelf.message + " Esta é a última lista guardada, de \(TakeText.when(d))."
  }
  var body: some View {
    VStack(spacing: 8) {
      if !shelf.message.isEmpty { notice }
      if shelf.groups.isEmpty { empty } else { list }
      gallery
    }
    .task {
      await refresh()
      while !Task.isCancelled {   // só enquanto a nuvem está preparando alguma
        try? await Task.sleep(nanoseconds: 6_000_000_000)
        if !Task.isCancelled, shelf.busy { await refresh() }
      }
    }
  }
  private func refresh() async {
    var mine: [String: CloudStream.Row] = [:]
    for r in CloudStream.shared.list() where r.playable { if let t = r.take { mine[t] = r } }
    here = mine
    await shelf.load()
  }
  private var notice: some View {
    HStack(spacing: 10) {
      Image(systemName: device.net == .none ? "wifi.slash" : "exclamationmark.icloud").font(.system(size: 16, weight: .bold)).foregroundStyle(Kit.gold)
      Text(note).font(.system(size: 13, weight: .semibold)).frame(maxWidth: .infinity, alignment: .leading)
      Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise").font(.system(size: 15, weight: .bold)).frame(width: 46, height: 46).contentShape(Rectangle()) }
        .buttonStyle(.plain).disabled(shelf.loading).accessibilityLabel("Tentar de novo")
    }.padding(.leading, 12).background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 14)).padding(.horizontal, 12)
  }
  private var empty: some View {
    VStack(spacing: 10) {
      if shelf.loading { ProgressView().tint(.white) }
      else {
        Image(systemName: "icloud").font(.system(size: 38)).foregroundStyle(.white.opacity(0.4))
        Text(shelf.message.isEmpty ? "Nenhuma tomada na nuvem" : "Ainda não há lista guardada neste iPhone").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }
  private var list: some View {
    List {
      ForEach(shelf.groups) { g in
        ForEach(g.takes) { t in
          CloudCell(take: t, playable: here[t.id] != nil || t.hls != nil && device.net != .none, waking: waking == t.id, offline: device.net == .none) { tap(t) }
            .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)).listRowBackground(Color.clear).listRowSeparatorTint(.white.opacity(0.14))
        }
      }
    }.listStyle(.plain).scrollContentBackground(.hidden).refreshable { await refresh() }
  }
  private var gallery: some View {
    HStack(spacing: 10) {
      KitPill(text: "Galeria completa", icon: "square.grid.2x2.fill") { openGallery() }.disabled(device.net == .none).opacity(device.net == .none ? 0.4 : 1)
      Text(device.net == .none ? "precisa de internet" : "compartilhar, renomear, lixeira").font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).lineLimit(1).minimumScaleFactor(0.8)
      Spacer(minLength: 0)
    }.padding(.horizontal, 12)
  }
  private func tap(_ t: CloudTake) {
    if let r = here[t.id], t.hls == nil || device.net == .none { play(.local(r)); return }
    if t.hls != nil { play(.cloud(t)); return }
    guard t.asleep, waking.isEmpty else { return }
    waking = t.id
    Task { await shelf.wake(t); waking = "" }
  }
}

// ------------------------------------------------------------------ tela
struct TakesView: View {
  enum Tab { case phone, cloud }
  let owner: String?
  let openGallery: () -> Void
  let close: () -> Void
  @State private var tab: Tab
  @State private var playing: TakeSource?
  init(owner: String?, tab: Tab = .phone, openGallery: @escaping () -> Void, close: @escaping () -> Void) {
    self.owner = owner; self.openGallery = openGallery; self.close = close
    _tab = State(initialValue: tab)
  }
  var body: some View {
    VStack(spacing: 8) {
      HStack(spacing: 6) {
        KitRound(icon: "xmark", label: "Voltar à câmera", action: close)
        KitPill(text: "No iPhone", icon: "iphone", on: tab == .phone) { tab = .phone }
        KitPill(text: "Na nuvem", icon: "icloud.fill", on: tab == .cloud) { tab = .cloud }
        Spacer(minLength: 0)
      }.padding(.horizontal, 6)
      switch tab {
      case .phone: PhonePane(owner: owner) { playing = $0 }
      case .cloud: CloudPane(play: { playing = $0 }, openGallery: openGallery)
      }
    }
    .padding(.top, 4).foregroundStyle(.white).background(Color.black.ignoresSafeArea())
    .preferredColorScheme(.dark).statusBarHidden(true)
    .fullScreenCover(item: $playing) { s in TakePlayerView(source: s) { playing = nil } }
  }
}

#if targetEnvironment(simulator)
// ------------------------------------------------------------------ fotos do CI
private final class DemoParts: @unchecked Sendable {
  private let lock = NSLock()
  private var all: [(data: Data, seconds: Double)] = []
  func add(_ d: Data, _ s: Double) { lock.lock(); all.append((d, s)); lock.unlock() }
  var list: [(data: Data, seconds: Double)] { lock.lock(); defer { lock.unlock() }; return all }
}
/// grava uma tomada curta de verdade e abre o tocador nela
private struct DemoTakeHost: View {
  let flat: Bool, full: Bool, raw: Bool, list: Bool
  @State private var row: CloudStream.Row?
  @State private var proof = "gravando a tomada de teste"
  init(flat: Bool, full: Bool, raw: Bool, list: Bool) { self.flat = flat; self.full = full; self.raw = raw; self.list = list }
  var body: some View {
    ZStack(alignment: .bottom) {
      Color.black.ignoresSafeArea()
      if let row {
        if list { TakesView(owner: "demo@cowboy", openGallery: {}, close: {}) } else { TakePlayerView(source: .local(row), full: full, raw: raw) {} }
      } else { ProgressView().tint(.white).frame(maxHeight: .infinity) }
      Text(proof).font(.system(size: 9)).foregroundStyle(.green).offset(y: 14).allowsHitTesting(false)
    }
    .task {
      TakeDeck.demoLoop = true
      let made = await Demo.makeTake(flat: flat)
      guard let r = made.row, let p = CloudStream.shared.localPieces(r.id), p.count > 1 else { proof = "FALHOU: " + made.how; return }
      row = r
      let id = r.id
      let file = await Task.detached { TakeFrame.join(p[0].url, p[1].url, name: "prova-" + id) }.value
      var opens = false
      if let file { opens = await TakeOpener.opens(file) }
      let broken = await TakeOpener.opens(p[1].url)   // sem cabeçalho não pode abrir
      proof = "\(made.how) · \(p.count) pedaços · abre=\(opens ? "sim" : "NAO") · sem cabeçalho=\(broken ? "ABRIU?" : "não abre")"
    }
  }
}
/// repete o estado de mentira: o app ligando pode trocar a lista pela de verdade (vazia)
private struct DemoHold: View {
  let content: AnyView
  let again: @MainActor () -> Void
  init(_ content: AnyView, again: @escaping @MainActor () -> Void) { self.content = content; self.again = again }
  var body: some View {
    content.task { for _ in 0..<12 { again(); try? await Task.sleep(nanoseconds: 500_000_000) } }
  }
}

extension Demo {
  nonisolated(unsafe) static var mbps: Double?

  /// fila do iPhone com todos os estados
  @MainActor static func tomadasLista() -> AnyView {
    mbps = 86
    let now = Date(), gb = 1_000_000_000.0
    func row(_ id: String, _ min: Double, _ ms: Int, _ size: Double, _ sent: Double, _ p: CloudStream.Phase, _ why: String = "", _ m: CloudStream.Meta = CloudStream.Meta(), first: Bool = false, title: String? = nil) -> CloudStream.Row {
      let n = ms / 1000 + 2, made = now.addingTimeInterval(-min * 60)
      return CloudStream.Row(id: id, title: title ?? "iPhone 01/01 14:32", created: made, ms: ms, bytes: Int64(size * gb), sent: Int64(size * sent * gb), pieces: n, got: Int(Double(n) * sent), phase: p, why: why, meta: m, playable: p != .recording, take: nil, first: first)
    }
    let star = CloudStream.Meta(good: true, scene: "3", shot: 2, note: "refazer a fala final", marks: nil)
    let rows: [CloudStream.Row] = [
      row("demo-1", 0, 12_000, 0.14, 0, .recording),
      row("demo-2", 4, 154_000, 1.84, 0.43, .sending, "", star, first: true),
      row("demo-3", 11, 42_000, 0.51, 0, .waiting, "na fila"),
      row("demo-4", 25, 63_000, 0.74, 0.2, .paused, "", CloudStream.Meta(good: nil, scene: "3", shot: 1, note: nil, marks: nil)),
      row("demo-5", 1500, 754_000, 9.1, 0.3, .kept, "a tomada foi apagada na nuvem antes de subir inteira"),
      row("demo-6", 1600, 55_000, 0.66, 1, .done, "", star),
      row("demo-7", 1700, 312_000, 3.7, 1, .done, "", CloudStream.Meta(), title: "Recuperada 31/12 10:04"),
    ]
    for (n, r) in rows.enumerated() where n > 0 {   // passa pela conta de cor de verdade: Log cinza aqui = erro
      guard let pb = chart(640, 360, step: n * 9) else { continue }
      tag(pb)
      var i = TakeInfo(); i.rotation = 90; i.width = 640; i.height = 360; i.source = .appleLog; i.cooked = false
      if let d = TakeColor.jpeg(pb, i, side: 360), let u = UIImage(data: d) { TakeThumbs.put(r.id, u) }
    }
    let view = AnyView(TakesView(owner: "demo@cowboy", openGallery: {}, close: {}))
    return AnyView(DemoHold(view) {
      DeviceStatus.shared.demo(freeGB: 41.2, battery: 64, charging: false, heat: 0, net: .wifi)
      CloudStream.shared.demo(health: .ok, line: "Subindo 3 tomadas, 1 guardada no iPhone", pendingMB: 8900, diskMB: 16000, rows: rows)
    })
  }

  /// aba da nuvem, pela resposta do servidor no formato de verdade
  @MainActor static func tomadasNuvem(offline: Bool = false) -> AnyView {
    let json = """
    {"sessions":[
     {"id":"ra","title":"Entrega da Hilux","auto_title":false,"created":"2027-01-01T17:32:00.000Z","takes":[
       {"id":"ra.t1","label":"24 mm","file":"t1.mp4","bytes":1840000000,"duration_ms":154000,"kind":"video","status":"done","phase":"pronta","hls":{"state":"pronto"},"media":{"fps":30},"good":true,"scene":"3","shot":2,"url":"/api/rec/file/ra/t1.mp4","side":{"hls":"/api/rec/hls/ra/t1.mp4/master.m3u8"}},
       {"id":"ra.t2","label":"13 mm","file":"t2.mp4","bytes":510000000,"duration_ms":42000,"kind":"video","status":"done","phase":"pronta","hls":{"state":"gerando","pct":62},"url":"/api/rec/file/ra/t2.mp4","side":{}}]},
     {"id":"rb","title":"Carlos · 31/12 10:04","auto_title":true,"created":"2026-12-31T13:04:00.000Z","takes":[
       {"id":"rb.t1","label":"24 mm","file":"t1.mp4","bytes":9100000000,"duration_ms":754000,"kind":"video","status":"recording","phase":"esperando","hls":null,"url":"","side":{}}]},
     {"id":"rc","title":"Depoimento na loja","auto_title":false,"created":"2026-12-20T13:04:00.000Z","takes":[
       {"id":"rc.t1","label":"48 mm","file":"t1.mp4","bytes":2300000000,"duration_ms":201000,"kind":"video","status":"done","phase":"pronta","hls":{"state":"liberado"},"note":"melhor fala","url":"","side":{}},
       {"id":"rc.t2","label":"foto","file":"f.jpg","bytes":4300000,"kind":"photo","status":"done","url":"","side":{}}]}]}
    """
    let old: Date? = offline ? Date().addingTimeInterval(-5400) : nil
    CloudShelf.shared.demo(json, message: offline ? "Sem internet." : "", old: old)
    let view = AnyView(TakesView(owner: "demo@cowboy", tab: .cloud, openGallery: {}, close: {}))
    return AnyView(DemoHold(view) { DeviceStatus.shared.demo(freeGB: 41.2, battery: 64, charging: false, heat: 0, net: offline ? .none : .wifi) })
  }
  /// tocador numa tomada gravada agora, em Log, com relógio na imagem (duas fotos = prova de que anda)
  @MainActor static func tomadaTocador(raw: Bool = false) -> AnyView { AnyView(DemoTakeHost(flat: false, full: false, raw: raw, list: false)) }
  /// tomada deitada em tela cheia: a imagem tem de estar girada, enchendo a tela
  @MainActor static func tomadaCheia() -> AnyView { AnyView(DemoTakeHost(flat: true, full: true, raw: false, list: false)) }
  /// lista com a tomada de verdade: a miniatura sai do pedaço local
  @MainActor static func tomadasMiniatura() -> AnyView { AnyView(DemoTakeHost(flat: false, full: false, raw: false, list: true)) }

  // ---- tomada de verdade: SegmentWriter + CloudStream, 1280x720, 24 qps, 6 s
  static func tag(_ pb: CVPixelBuffer) {
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
  }
  static func makeTake(flat: Bool) async -> (row: CloudStream.Row?, how: String) {
    for hevc in [true, false] {
      guard let parts = await film(hevc: hevc, flat: flat, seconds: 6) else { continue }
      let settings: [String: Any] = ["width": 1280, "height": 720, "frameRate": 24, "codec": hevc ? "hvc1" : "avc1", "color_profile": "applelog", "rotation": flat ? 0 : 90]
      let body: [String: Any] = ["label": "24 mm", "mime": "video/mp4", "settings": settings, "look": NSNull()]
      let s = CloudStream.shared, cid = s.begin(owner: "demo@cowboy", title: "iPhone 01/01 14:32", body: body)
      s.setPaused(cid, true)   // não tenta mandar nada
      var ms = 0.0
      for p in parts { ms += p.seconds * 1000; s.push(cid, p.data, durationMs: Int(ms), seconds: p.seconds) }
      s.close(cid, durationMs: Int(ms))
      s.setMeta(cid) { $0 = CloudStream.Meta(good: true, scene: "3B", shot: 2, note: "refazer a fala final", marks: [CloudStream.Mark(at: 2, k: "marca", text: "boa fala"), CloudStream.Mark(at: 4.5, k: "microfone", text: "AirPods")]) }
      return (s.list().first { $0.id == cid }, hevc ? "HEVC 10 bits" : "H.264 8 bits")
    }
    return (nil, "o simulador não gravou")
  }
  private static func film(hevc: Bool, flat: Bool, seconds: Double) async -> [(data: Data, seconds: Double)]? {
    await withCheckedContinuation { (c: CheckedContinuation<[(data: Data, seconds: Double)]?, Never>) in
      let once = TakeOnce<[(data: Data, seconds: Double)]?> { c.resume(returning: $0) }
      DispatchQueue.global().asyncAfter(deadline: .now() + 25) { once.run(nil) }
      DispatchQueue.global(qos: .userInitiated).async {
        let w = 1280, h = 720, fps = 24.0
        var compression: [String: Any] = [AVVideoAverageBitRateKey: 6_000_000, AVVideoMaxKeyFrameIntervalDurationKey: 1.0, AVVideoExpectedSourceFrameRateKey: 24]
        compression[AVVideoProfileLevelKey] = hevc ? (kVTProfileLevel_HEVC_Main10_AutoLevel as String) : AVVideoProfileLevelH264HighAutoLevel
        let video: [String: Any] = [AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h, AVVideoCompressionPropertiesKey: compression]
        let turn = CGAffineTransform(rotationAngle: flat ? 0 : CGFloat.pi / 2)
        guard let base = chart(w, h, step: 0), let writer = try? SegmentWriter.make(video: video, audio: nil, transform: turn, file: nil) else { once.run(nil); return }
        let box = DemoParts()
        writer.onSegment = { [unowned writer] d in box.add(d, writer.segSeconds) }
        for n in 0..<Int(seconds * fps) {
          // o relógio da câmera não começa em zero: a reprodução tem de aguentar
          let at = CMTime(value: CMTimeValue(1_234_500 + n * 25), timescale: 600)
          autoreleasepool { if let s = frame(base, n, at, ten: hevc, flat: flat, text: String(format: "%.2f s", Double(n) / fps)) { writer.appendVideo(s) } }
          if writer.failed != nil { break }
          usleep(18_000)
        }
        guard writer.failed == nil else { once.run(nil); return }
        writer.finish { ok in let l = box.list; once.run(ok && l.count > 2 ? l : nil); _ = writer.segs }
      }
    }
  }
  private static func frame(_ base: CVPixelBuffer, _ n: Int, _ at: CMTime, ten: Bool, flat: Bool, text: String) -> CMSampleBuffer? {
    let w = CVPixelBufferGetWidth(base), h = CVPixelBufferGetHeight(base)
    var made: CVPixelBuffer?
    let kind = ten ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    CVPixelBufferCreate(nil, w, h, kind, [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &made)
    guard let pb = made else { return nil }
    tag(pb)
    CVPixelBufferLockBaseAddress(base, .readOnly); CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []); CVPixelBufferUnlockBaseAddress(base, .readOnly) }
    for p in 0..<2 {
      guard let from = CVPixelBufferGetBaseAddressOfPlane(base, p), let to = CVPixelBufferGetBaseAddressOfPlane(pb, p) else { return nil }
      let fs = CVPixelBufferGetBytesPerRowOfPlane(base, p), ts = CVPixelBufferGetBytesPerRowOfPlane(pb, p), rows = CVPixelBufferGetHeightOfPlane(pb, p)
      let skip = !ten && p == 1 ? 2 : 1   // 4:2:2 -> 4:2:0: uma linha de cor sim, outra não
      for j in 0..<rows {
        let a = from.advanced(by: j * skip * fs), b = to.advanced(by: j * ts)
        if ten { memcpy(b, a, min(fs, ts)); continue }
        let a16 = a.assumingMemoryBound(to: UInt16.self), b8 = b.assumingMemoryBound(to: UInt8.self)
        for x in 0..<w { b8[x] = UInt8(a16[x] >> 8) }
      }
    }
    guard let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return nil }
    let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), y16 = y.assumingMemoryBound(to: UInt16.self), y8 = y.assumingMemoryBound(to: UInt8.self)
    func dot(_ sx: Int, _ sy: Int, _ code: Int) {
      guard sx >= 0, sy >= 0, sx < w, sy < h else { return }
      if ten { y16[sy * ys / 2 + sx] = UInt16(code << 6) } else { y8[sy * ys + sx] = UInt8(code >> 2) }
    }
    let bar = (n * 6) % w
    for j in 0..<h { for x in bar..<min(w, bar + 8) { dot(x, j, 720) } }
    // relógio desenhado em pé e girado pro sensor (deitado), como a câmera faz
    let tw = 480, th = 150, ink = letters(text, tw, th)
    let left = ((flat ? w : h) - tw) / 2, top = (flat ? h : w) / 2 - th / 2
    for v in 0..<th {
      for u in 0..<tw {
        let code = ink[v * tw + u] > 110 ? 760 : 200
        if flat { dot(left + u, top + v, code) } else { dot(top + v, h - 1 - (left + u), code) }
      }
    }
    var f: CMVideoFormatDescription?, s: CMSampleBuffer?
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &f)
    guard let f else { return nil }
    var t = CMSampleTimingInfo(duration: CMTime(value: 25, timescale: 600), presentationTimeStamp: at, decodeTimeStamp: .invalid)
    CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: f, sampleTiming: &t, sampleBufferOut: &s)
    return s
  }
  private static func letters(_ text: String, _ w: Int, _ h: Int) -> [UInt8] {
    var px = [UInt8](repeating: 0, count: w * h)
    px.withUnsafeMutableBytes { raw in
      guard let c = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
      c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: 1, y: -1)
      UIGraphicsPushContext(c)
      (text as NSString).draw(at: CGPoint(x: 30, y: 12), withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 104, weight: .bold), .foregroundColor: UIColor.white])
      UIGraphicsPopContext()
    }
    return px
  }
}
#endif

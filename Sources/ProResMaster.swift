import AVFoundation
import Foundation
import Network
import SwiftUI
import UIKit

// PRORES LOG EXTRA (0.13.0, operador 17/11): chave em Ajustes, LIGADA por padrão, que soma um mestre ProRes à gravação de
// sempre — desligada, o app é exatamente o 0.12.6 (nada da configuração dele muda). Sem SSD no celular, o mestre NÃO fica
// guardado no iPhone: sai em pedaços de 2 s (ProRes é todo quadro-chave: emenda perfeita, sem recodificar) e cada pedaço
// só é apagado do iPhone com o recibo de quem recebeu (sha256 conferido):
//   • EM CASA (PC achado na rede Wi-Fi) → direto pro receptor do PC (F:\CowboyRec\ProRes), 422 LT 4K30;
//   • FORA → VPS pela internet, 422 HQ (o máximo, pedido dele); o PC puxa da VPS sem parar e a VPS apaga.
// O iPhone só segura o ATRASO da rede (fora de casa, no 4G, o HQ acumula — o mestre para se o iPhone ficar com < 5 GB).
// Gravando a 60 qps o mestre vai a 30 (1 quadro sim, 1 não; limite da Apple sem SSD); a gravação de sempre fica a 60.

enum ProResPrefs {
  private static let d = UserDefaults.standard
  // 0.13.6: o mestre ProRes É o armazenamento (operador 24/11) — chave nova, ligada de fábrica; o "desligado" antigo
  // ("proresExtra", salvo na rua em 20/11) é ignorado. Desligar continua possível em Ajustes.
  static var enabled: Bool { get { d.object(forKey: "proresMestre") as? Bool ?? true } set { d.set(newValue, forKey: "proresMestre") } }
  static var home: ProResFlavor { get { ProResFlavor(rawValue: d.string(forKey: "proresHome") ?? "") ?? .hq } set { d.set(newValue.rawValue, forKey: "proresHome") } }
  static var away: ProResFlavor { get { ProResFlavor(rawValue: d.string(forKey: "proresAway") ?? "") ?? .hq } set { d.set(newValue.rawValue, forKey: "proresAway") } }
}

/// O PC de casa (receptor `C:\EvoOps\cowboy-rec-prores\receptor.py`): o PC publica endereço/porta/senha na VPS e o app lê
/// de lá com o login; "em casa" = o PC respondeu na rede local há pouco.
final class HomePC: @unchecked Sendable {
  static let shared = HomePC()
  struct Conf: Codable, Equatable { let ip: String; let port: Int; let token: String }
  private let lock = NSLock()
  private var okAt: Date?
  private(set) var conf: Conf? = (UserDefaults.standard.data(forKey: "homePC")).flatMap { try? JSONDecoder().decode(Conf.self, from: $0) }
  private lazy var http: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = 1.5; c.allowsCellularAccess = false; c.waitsForConnectivity = false
    return URLSession(configuration: c)
  }()
  var reachable: Bool { lock.lock(); defer { lock.unlock() }; return okAt.map { Date().timeIntervalSince($0) < 300 } ?? false }
  func lost() { lock.lock(); okAt = nil; lock.unlock() }
  var base: URL? { conf.flatMap { URL(string: "http://\($0.ip):\($0.port)/prores/") } }
  func refreshConf(cookie: String) async {
    var r = URLRequest(url: URL(string: "/api/rec/pc", relativeTo: ProResUploader.origin)!.absoluteURL)
    r.setValue(cookie, forHTTPHeaderField: "Cookie"); r.timeoutInterval = 15
    guard let (body, resp) = try? await URLSession.shared.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200,
      let j = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let ip = j["ip"] as? String, let port = j["port"] as? Int, let token = j["token"] as? String else { return }
    let c = Conf(ip: ip, port: port, token: token)
    if c != conf { conf = c; UserDefaults.standard.set(try? JSONEncoder().encode(c), forKey: "homePC"); Diag.step("prores-pc-conf", ["ip": ip, "porta": port], send: false) }
  }
  @discardableResult func probe() async -> Bool {
    guard let base, let token = conf?.token else { return false }
    var r = URLRequest(url: base.appendingPathComponent("ping")); r.setValue(token, forHTTPHeaderField: "X-Token")
    let ok = ((try? await http.data(for: r))?.1 as? HTTPURLResponse)?.statusCode == 200
    lock.lock(); okAt = ok ? Date() : nil; lock.unlock()
    return ok
  }
  func authorize(_ r: inout URLRequest) { if let t = conf?.token { r.setValue(t, forHTTPHeaderField: "X-Token") } }
}

/// Gravador do mestre em pedaços de 2 s (só na fila de quadros). Troca de pedaço sem parar: o próximo gravador é criado e
/// iniciado ANTES (fila própria); o áudio vai pro pedaço do seu horário (o anterior fica aberto 0,6 s pra receber o atrasado),
/// então cada amostra cai em exatamente um pedaço e a emenda no PC é contínua (sem buraco nem deriva).
final class ProResRecorder: @unchecked Sendable {
  let cid: String
  let dir: URL
  let flavor: ProResFlavor
  var streamCid: String?
  private let video: [String: Any], audio: [String: Any], transform: CGAffineTransform
  private let step: Int, fps: Double
  private let queue: DispatchQueue
  private let prep = DispatchQueue(label: "cowboy.prores.prep", qos: .userInitiated)
  private var cur: SegmentWriter?, curSeq = 0, curStart: Double?
  private var prev: (w: SegmentWriter, seq: Int, boundary: Double)?
  private var next: SegmentWriter?, preparing = false
  private var frameIndex = 0
  private var stopped: String?
  private var segs = 0, dropped = 0

  init(owner: String, flavor: ProResFlavor, home: Bool, video: [String: Any], audio: [String: Any], transform: CGAffineTransform, fps: Double, width: Int, height: Int, rotation: Double, title: String, queue: DispatchQueue) throws {
    cid = "pr" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(18).lowercased()
    dir = ProResUploader.root.appendingPathComponent(cid)
    self.flavor = flavor; self.video = video; self.audio = audio; self.transform = transform; self.queue = queue
    step = ProResPolicy.step(fps: fps); self.fps = ProResPolicy.masterFPS(fps)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let take = ProResUploader.Take(cid: cid, owner: owner, flavor: flavor.label, codec: flavor.rawValue, fps: self.fps, width: width, height: height, rotation: rotation, title: title,
      recordedAt: ISO8601DateFormatter().string(from: Date()), home: home, closed: false, count: 0)
    ProResUploader.shared.begin(take)
    do { cur = try make(0) } catch { try? FileManager.default.removeItem(at: dir); throw error }   // recusou: não deixa tomada vazia pra trás
    _ = cur?.prestart()
  }
  private func file(_ seq: Int) -> URL { dir.appendingPathComponent(String(format: "seg_%06d.mov", seq)) }
  private func make(_ seq: Int) throws -> SegmentWriter {
    try? FileManager.default.removeItem(at: file(seq))
    return try SegmentWriter.make(video: video, audio: audio, transform: transform, file: file(seq))
  }
  private func prepareNext() {
    guard !preparing, next == nil else { return }
    preparing = true
    let seq = curSeq + 1
    prep.async {
      let w = try? self.make(seq)
      if let w { _ = w.prestart() }
      self.queue.async { self.preparing = false; if self.stopped == nil { self.next = w } else if let w {
        // a gravação parou enquanto este pedaço era preparado: sem apagar, o arquivo vazio segurava a tomada inteira no iPhone
        let url = self.file(seq); w.finish { _ in try? FileManager.default.removeItem(at: url) }; try? FileManager.default.removeItem(at: url)
      } }
    }
  }
  /// 0.16.0: som de antes do toque (AudioRing) — o mestre também começa com som no 1º quadro
  func preload(_ samples: [CMSampleBuffer]) { cur?.preload(samples) }
  /// 0.16.0: larga o mestre desta tomada (memória ou espaço apertou); o arquivo principal segue com todos os quadros
  func abandon(_ why: String) { stop(why) }
  var running: Bool { stopped == nil }
  var onStop: ((String) -> Void)?   // o mestre parou sozinho no meio da tomada (fila dos quadros)
  func appendVideo(_ s: CMSampleBuffer) {
    guard stopped == nil else { return }
    frameIndex += 1
    if (frameIndex - 1) % step != 0 { return }
    let pts = CMSampleBufferGetPresentationTimeStamp(s).seconds
    if let st = curStart, pts - st >= ProResPolicy.segmentSeconds - 0.25 / fps { rotate(at: pts) }
    guard let w = cur, stopped == nil else { return }
    let before = w.dropped
    w.appendVideo(s)
    dropped += w.dropped - before
    if curStart == nil, w.firstVideoPTS != nil { curStart = pts }
    if let f = w.failed { stop("gravador ProRes: \(f)"); return }
    if let st = curStart, pts - st > 0.8 { prepareNext() }
    if let p = prev { p.w.flushHeld(); if pts - p.boundary > 0.6 { closePrev(p) } }
  }
  func appendAudio(_ s: CMSampleBuffer) {
    guard stopped == nil else { return }
    let pts = CMSampleBufferGetPresentationTimeStamp(s).seconds
    if let p = prev, pts < p.boundary { p.w.appendAudio(s) } else { cur?.appendAudio(s) }
  }
  private func rotate(at t: Double) {
    if let p = prev { closePrev(p) }
    guard let w = cur else { return }
    prev = (w, curSeq, t)
    curSeq += 1; curStart = nil
    if let n = next { cur = n; next = nil }
    else {
      do { cur = try make(curSeq) } catch { cur = nil; stop("não abriu o pedaço \(curSeq): \(error.localizedDescription)"); return }
      Diag.step("prores-pedaco-atrasado", ["seq": curSeq], send: false)
    }
    cur?.audioBefore = w   // o som continua de onde o pedaço anterior parar
    // 0.16.0: espaço medido fora daqui (a consulta ao iOS leva dezenas de ms e rodava na fila dos quadros a cada 2 s)
    if DeviceStatus.shared.freeBytes < ProResPolicy.minFreeBytes { stop("o iPhone ficou com menos de 5 GB livres") }
  }
  private func closePrev(_ p: (w: SegmentWriter, seq: Int, boundary: Double)) {
    prev = nil
    seal(p.w, seq: p.seq, end: p.boundary)
  }
  /// fecha um pedaço e grava a ficha dele (só então ele entra na fila de envio)
  private func seal(_ w: SegmentWriter, seq: Int, end: Double?) {
    let url = file(seq), fps = self.fps, cid = self.cid
    w.finish(fillTo: end) { ok in
      guard ok || FileManager.default.fileExists(atPath: url.path), let v0 = w.firstVideoPTS else {
        try? FileManager.default.removeItem(at: url); ProResUploader.shared.kick(); return
      }
      let vEnd = end ?? ((w.lastVideoPTS ?? v0) + 1 / fps)
      let meta = ProResUploader.Seg(seq: seq, frames: w.vOK, dropped: w.dropped, v0: v0, vEnd: vEnd, a0: w.firstAudioPTS, samples: w.aSamples, audioSkip: w.aSkip, ok: ok)
      ProResUploader.shared.sealed(cid: cid, seg: meta)
    }
    segs += 1
  }
  private func stop(_ why: String) {
    guard stopped == nil else { return }
    stopped = why
    Diag.step("prores-parou", ["por": why, "pedacos": segs, "drop": dropped])
    if let p = prev { closePrev(p) }
    if let w = cur { cur = nil; if w.started { seal(w, seq: curSeq, end: nil) } else { w.finish { _ in }; try? FileManager.default.removeItem(at: file(curSeq)) } }
    if let n = next { next = nil; n.finish { _ in }; try? FileManager.default.removeItem(at: file(curSeq + 1)) }
    ProResUploader.shared.close(cid: cid, count: segs, streamCid: streamCid, note: why)
    DispatchQueue.main.async { ProResUploader.shared.notice = why }
    onStop?(why)
  }
  /// parar a gravação: fecha tudo e marca o fim (o envio termina sozinho)
  func finish() {
    guard stopped == nil else { return }
    if let p = prev { closePrev(p) }
    let total = segs + ((cur?.started ?? false) ? 1 : 0)
    stopped = "fim"
    if let w = cur { cur = nil; if w.started { seal(w, seq: curSeq, end: nil) } else { w.finish { _ in }; try? FileManager.default.removeItem(at: file(curSeq)) } }
    if let n = next { next = nil; n.finish { _ in }; try? FileManager.default.removeItem(at: file(curSeq + 1)) }
    Diag.step("prores-fim", ["cid": cid, "pedacos": total, "drop": dropped, "sabor": flavor.label])
    ProResUploader.shared.close(cid: cid, count: total, streamCid: streamCid, note: nil)
  }
}

/// Fila de envio dos pedaços: cada pedaço vai pro PC (em casa) ou pra VPS; só sai do iPhone com recibo (sha256 igual).
final class ProResUploader: ObservableObject, @unchecked Sendable {
  static let shared = ProResUploader()
  static let origin = URL(string: "https://cowboy-editor.ybguyl.easypanel.host")!
  static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CowboyProRes")
  struct Take: Codable {
    var cid: String; var owner: String; var flavor: String; var codec: String; var fps: Double; var width: Int; var height: Int; var rotation: Double
    var title: String; var recordedAt: String; var home: Bool; var closed: Bool; var count: Int
    var streamCid: String? = nil; var take: String? = nil; var note: String? = nil; var doneTo: String? = nil
  }
  struct Seg: Codable { var seq: Int; var frames: Int; var dropped: Int; var v0: Double; var vEnd: Double; var a0: Double?; var samples: Int; var audioSkip: Int; var ok: Bool; var sha256: String? = nil }
  @Published var line = ""
  @Published var notice = ""
  @Published var pendingGB: Double = 0
  @Published var pcOnline = false
  var cookieProvider: (() async -> String?)?
  private let lock = NSLock()
  private var running = false
  private var started = false
  private var mine = Set<String>()   // tomadas criadas por ESTA abertura do app (a recuperação não mexe nelas)
  private let monitor = NWPathMonitor()
  private var wifi = false
  private var hidden = false         // app fora da tela: quem sobe é o iOS
  private var rough = 0              // rede caindo: uma parte por vez até firmar
  private var noParts = Date.distantPast
  private let http: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.httpShouldSetCookies = false; c.timeoutIntervalForRequest = 300; c.timeoutIntervalForResource = 3600
    c.allowsCellularAccess = true; c.allowsExpensiveNetworkAccess = true; c.allowsConstrainedNetworkAccess = true
    return URLSession(configuration: c, delegate: CowboyNoRedirect(), delegateQueue: nil)
  }()

  func start() {
    guard !started else { wake(); return }
    started = true
    for d in [Self.root, Self.partDir] { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); CloudStream.noBackup(d) }
    DeviceStatus.shared.watchNetwork { [weak self] _, now in if now == .cell { self?.kick() } }   // Wi-Fi já passa pelo monitor daqui
    monitor.pathUpdateHandler = { [weak self] path in
      guard let self else { return }
      let w = path.status == .satisfied && path.usesInterfaceType(.wifi)
      self.lock.lock(); let changed = w != self.wifi; self.wifi = w; self.lock.unlock()
      if changed { if !w { HomePC.shared.lost() }; self.wake() }
    }
    monitor.start(queue: DispatchQueue(label: "cowboy.prores.net"))
    Task.detached(priority: .utility) { [weak self] in await self?.recoverOrphans(); self?.hashPending(); self?.wake() }
  }
  /// o app fechou no meio de uma tomada: fecha a tomada e dá ficha aos pedaços que ficaram sem (nada fica pra trás)
  private func recoverOrphans() async {
    let dirs = (try? FileManager.default.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
    for d in dirs {
      guard var t = load(d.lastPathComponent) else { continue }
      lock.lock(); let own = mine.contains(t.cid); lock.unlock()
      if own { continue }
      let files = (try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []
      // tomada já fechada também passa aqui: pedaço sem ficha (ou ficha ilegível) segurava a tomada pra sempre
      for f in files.filter({ $0.hasPrefix("seg_") && $0.hasSuffix(".json") }) {
        let j = d.appendingPathComponent(f)
        if !files.contains(f.replacingOccurrences(of: ".json", with: ".mov")) || (try? JSONDecoder().decode(Seg.self, from: Data(contentsOf: j))) == nil { try? FileManager.default.removeItem(at: j) }
      }
      var n = 0, fixed = 0
      for f in files.filter({ $0.hasPrefix("seg_") && $0.hasSuffix(".mov") }).sorted() {
        n = max(n, (Int(f.dropFirst(4).dropLast(4)) ?? 0) + 1)
        let json = d.appendingPathComponent(f.replacingOccurrences(of: ".mov", with: ".json"))
        if FileManager.default.fileExists(atPath: json.path) { continue }
        let url = d.appendingPathComponent(f), seq = Int(f.dropFirst(4).dropLast(4)) ?? 0
        var dur = (try? await AVURLAsset(url: url).load(.duration)).map { $0.seconds } ?? 0
        if !(dur > 0) { try? await Task.sleep(nanoseconds: 1_000_000_000); dur = (try? await AVURLAsset(url: url).load(.duration)).map { $0.seconds } ?? 0 }   // pode ser só o iOS ocupado
        fixed += 1
        if !(dur > 0) { setAside(url, cid: t.cid); continue }
        let seg = Seg(seq: seq, frames: Int((dur * t.fps).rounded()), dropped: 0, v0: 0, vEnd: dur, a0: nil, samples: 0, audioSkip: 0, ok: false)
        if let data = try? JSONEncoder().encode(seg) { try? data.write(to: json, options: .atomic) }
      }
      if t.closed { if fixed > 0 { Diag.step("prores-ficha-refeita", ["cid": t.cid, "pedacos": fixed]) }; continue }
      t.closed = true; t.count = max(t.count, n); t.note = "app fechou gravando — recuperado até o último pedaço salvo"
      save(t)
      Diag.step("prores-recuperado", ["cid": t.cid, "pedacos": n])
    }
  }
  /// o app fechou no meio de um pedaço do mestre: ele não abre, mas tem até 2 s de imagem. Sai da tomada (senão ela nunca fecha) e fica
  /// guardado até a pessoa exportar ou apagar em Ajustes. Gravador preparado e não usado (só o cabeçalho) não tem o que guardar.
  static let brokenDir = root.deletingLastPathComponent().appendingPathComponent("CowboyProResQuebrados")
  static func broken() -> [URL] { ((try? FileManager.default.contentsOfDirectory(at: brokenDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent } }
  static func size(_ u: URL) -> Int64 { Int64(((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0) }
  private func setAside(_ url: URL, cid: String) {
    let bytes = Self.size(url)
    guard bytes >= 1_000_000 else { try? FileManager.default.removeItem(at: url); return }
    try? FileManager.default.createDirectory(at: Self.brokenDir, withIntermediateDirectories: true); CloudStream.noBackup(Self.brokenDir)
    try? FileManager.default.moveItem(at: url, to: Self.brokenDir.appendingPathComponent("\(cid)_\(url.lastPathComponent)"))
    Diag.step("prores-pedaco-quebrado", ["cid": cid, "pedaco": url.lastPathComponent, "mb": bytes / 1_000_000])
  }
  /// reconfere o PC de casa e solta a fila (abrir o app, voltar o Wi-Fi, fim de tomada)
  func wake() {
    Task.detached(priority: .utility) { [weak self] in
      guard let self else { return }
      if let cookie = await self.cookieProvider?(), !cookie.isEmpty { await HomePC.shared.refreshConf(cookie: cookie) }
      self.lock.lock(); let w = self.wifi; self.lock.unlock()
      let ok = w ? await HomePC.shared.probe() : false
      if !w { HomePC.shared.lost() }
      DispatchQueue.main.async { self.pcOnline = ok }
      self.kick()
    }
  }

  // ---- fichas (disco)
  private func takeURL(_ cid: String) -> URL { Self.root.appendingPathComponent(cid).appendingPathComponent("take.json") }
  func begin(_ t: Take) { lock.lock(); mine.insert(t.cid); lock.unlock(); save(t) }
  func save(_ t: Take) { if let d = try? JSONEncoder().encode(t) { try? d.write(to: takeURL(t.cid), options: .atomic) } }
  func load(_ cid: String) -> Take? { (try? Data(contentsOf: takeURL(cid))).flatMap { try? JSONDecoder().decode(Take.self, from: $0) } }
  private func update(_ cid: String, _ fn: (inout Take) -> Void) { lock.lock(); defer { lock.unlock() }; guard var t = load(cid) else { return }; fn(&t); save(t) }
  func sealed(cid: String, seg: Seg) {
    let meta = Self.root.appendingPathComponent(cid).appendingPathComponent(String(format: "seg_%06d.json", seg.seq))
    if let d = try? JSONEncoder().encode(seg) { try? d.write(to: meta, options: .atomic) }
    // 0.16.0: a impressão digital (sha256) do pedaço NÃO é mais calculada gravando. Eram ~190 MB relidos do disco a cada 2 s, em blocos
    // de 8 MB que só soltavam a memória no fim: foi daí que saíram os avisos de memória (7 na 0.13.3, 12 na 0.13.4) e os quadros sem
    // buffer. Agora sai ao parar (hashPending), ao enviar ou ao sair do app.
    if RecGate.recording { return }
    hashPending(); kick()
  }
  private var hashing = false
  /// calcula o que falta, um pedaço por vez, e larga na hora se começar a gravar
  func hashPending() {
    lock.lock(); if hashing { lock.unlock(); return }; hashing = true; lock.unlock()
    DispatchQueue.global(qos: .utility).async {
      defer { self.lock.lock(); self.hashing = false; self.lock.unlock() }
      for d in (try? FileManager.default.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? [] {
        for f in ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []).filter({ $0.hasPrefix("seg_") && $0.hasSuffix(".json") }).sorted() {
          if RecGate.recording { return }
          autoreleasepool { _ = self.hashed(d.appendingPathComponent(f)) }
        }
      }
    }
  }
  /// ficha do pedaço com a impressão digital pronta (nil = ficha ou vídeo ilegível, ou a gravação começou)
  private func hashed(_ meta: URL) -> Seg? {
    guard var s = (try? Data(contentsOf: meta)).flatMap({ try? JSONDecoder().decode(Seg.self, from: $0) }) else { return nil }
    if s.sha256 != nil { return s }
    guard let h = FileHash.sha256(meta.deletingPathExtension().appendingPathExtension("mov"), cancel: { RecGate.recording }) else { return nil }
    s.sha256 = h
    if FileManager.default.fileExists(atPath: meta.path) { try? JSONEncoder().encode(s).write(to: meta, options: .atomic) }
    return s
  }
  func close(cid: String, count: Int, streamCid: String?, note: String?) {
    update(cid) { t in t.closed = true; t.count = count; t.streamCid = streamCid; t.note = note; if t.take == nil, let s = streamCid { t.take = CloudStream.shared.takeID(s) } }
    wake()
  }
  func linkTake(streamCid: String, take: String) {
    let dirs = (try? FileManager.default.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
    for d in dirs { if let t = load(d.lastPathComponent), t.streamCid == streamCid, t.take == nil { update(t.cid) { $0.take = take } } }
  }

  // ---- envio
  func kick() {
    // modo mestre gravando: nada sobe nem lê o disco; RecGate.end() chama de novo
    if RecGate.holdsAll || CloudStream.pausedAll || !BGUpload.shared.settled { return }
    lock.lock(); if running || hidden { lock.unlock(); return }; running = true; lock.unlock()
    Task.detached(priority: .utility) { [weak self] in await self?.run() }
  }
  /// para o que está subindo agora (começou a gravar, saiu do app): o que já chegou na VPS em partes não se perde
  func hush() { http.getAllTasks { $0.forEach { $0.cancel() } } }
  private struct Wait: Error { let text: String; let seconds: Double }
  private func run() async {
    defer { lock.lock(); running = false; lock.unlock() }
    var backoff = 2.0
    while true {
      if RecGate.holdsAll { setLine("Mestre ProRes guardado no iPhone enquanto grava — sobe sozinho ao parar"); return }
      if sync({ hidden }) { return }
      if CloudStream.pausedAll { setLine("Mestre ProRes: envios pausados (fica no iPhone)"); return }
      let work = scan()
      publishCounters(work)
      guard let (cid, item) = work.next else { if work.total == 0 { setLine("") }; return }
      // 0.13.5: gravando, o mestre não disputa com a câmera — na rua espera parar; em casa só com o aparelho frio
      if !RecGate.allowsProRes(toPC: destination() != nil) {
        setLine("Mestre ProRes guardado no iPhone enquanto grava — sobe sozinho ao parar")
        try? await Task.sleep(nanoseconds: 2_000_000_000); continue
      }
      if destination() == nil {
        let net = DeviceStatus.shared.network
        if net == .none { setLine("Mestre ProRes espera a internet (fica no iPhone)"); return }
        if net == .cell, CloudStream.wifiOnly { setLine("Mestre ProRes espera o Wi-Fi (fica no iPhone)"); return }
        // a gravação da galeria sobe primeiro: em 01/01 um pedaço dela, de 2 MB, levou 39 s brigando com um do mestre
        if CloudStream.shared.working { setLine("Mestre ProRes espera a gravação da galeria subir"); try? await Task.sleep(nanoseconds: 2_000_000_000); continue }
      }
      guard let cookie = await cookieProvider?(), !cookie.isEmpty else { setLine("Mestre ProRes espera o login na conta Cowboy (fica no iPhone)"); return }
      do {
        switch item {
        case .seg(let seg): try await send(cid: cid, seg: seg, cookie: cookie)
        case .done(let t): try await done(t, cookie: cookie)
        }
        backoff = 2
      } catch let w as Wait {
        setLine(w.text)
        if w.seconds <= 0 { return }
        try? await Task.sleep(nanoseconds: UInt64(w.seconds * 1e9))
      } catch let e as URLError where e.code == .cancelled {   // começou a gravar ou saiu do app: sem castigo
      } catch {
        HomePC.shared.lost()
        setLine("Mestre ProRes: sem rede (\(error.localizedDescription)) — fica no iPhone e tenta de novo")
        try? await Task.sleep(nanoseconds: UInt64(backoff * 1e9)); backoff = min(backoff * 2, 60)
      }
    }
  }
  private enum Item { case seg(Seg), done(Take) }
  private func scan() -> (next: (String, Item)?, total: Int, bytes: Int64) {
    let dirs = ((try? FileManager.default.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
    var first: (String, Item)?, total = 0, bytes: Int64 = 0
    for d in dirs {
      guard let t = load(d.lastPathComponent) else { continue }
      let files = (try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []
      let segs = files.filter { $0.hasPrefix("seg_") && $0.hasSuffix(".json") }.sorted()
      for f in files where f.hasSuffix(".mov") { bytes += Int64((try? d.appendingPathComponent(f).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
      total += segs.count + (t.closed && t.doneTo == nil ? 1 : 0)
      guard first == nil else { continue }
      // ficha ilegível não segura as outras: pula e a próxima abertura do app refaz
      let free = segs.lazy.filter { f in Int(f.dropFirst(4).dropLast(5)).map { !BGUpload.shared.busy("prores|\(t.cid)|\($0)") && !BGUpload.shared.busy(prefix: "parte|\(t.cid)|\($0)|") } ?? true }
      if let s = free.compactMap({ f in (try? Data(contentsOf: d.appendingPathComponent(f))).flatMap({ try? JSONDecoder().decode(Seg.self, from: $0) }) }).first { first = (t.cid, .seg(s)) }
      // só fecha a tomada quando não sobrou pedaço gravado sem ficha (o último ainda pode estar fechando)
      else if t.closed && t.doneTo == nil && !files.contains(where: { $0.hasSuffix(".mov") }) { first = (t.cid, .done(t)) }
    }
    return (first, total, bytes)
  }
  private func destination() -> (URL, String)? {
    if HomePC.shared.reachable, let b = HomePC.shared.base { return (b, "pc") }
    return nil
  }
  private func send(cid: String, seg: Seg, cookie: String) async throws {
    let dir = Self.root.appendingPathComponent(cid)
    let mov = dir.appendingPathComponent(String(format: "seg_%06d.mov", seg.seq)), meta = dir.appendingPathComponent(String(format: "seg_%06d.json", seg.seq))
    guard let size = (try? mov.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap({ $0 }), size > 0 else {
      try? FileManager.default.removeItem(at: meta); return   // ficha sem vídeo (pedaço vazio): nada a mandar
    }
    guard BGUpload.shared.claim("prores|\(cid)|\(seg.seq)") else { throw Wait(text: "Mestre ProRes: o iPhone já está enviando este pedaço", seconds: 4) }
    defer { BGUpload.shared.release("prores|\(cid)|\(seg.seq)") }
    guard let s = hashed(meta) else { throw Wait(text: RecGate.recording ? "Mestre ProRes espera a gravação terminar" : "Mestre ProRes: pedaço \(seg.seq) ilegível agora — tenta de novo", seconds: RecGate.recording ? 2 : 15) }
    let t = load(cid)
    let toPC = destination()
    // fora de casa a banda é de quem grava ao vivo: o mestre espera a fila da gravação de sempre esvaziar
    if toPC == nil, CloudStream.shared.liveBacklog > 3 { throw Wait(text: "Mestre ProRes cede a rede pra gravação ao vivo (fica no iPhone)", seconds: 3) }
    let where_ = toPC != nil ? "PC" : "VPS"
    setLine(String(format: "Mestre ProRes → %@: pedaço %d (%.0f MB)", where_, seg.seq, Double(size) / 1e6))
    var code = 404, j: [String: Any] = [:]
    if toPC == nil, Date() > sync({ noParts }) { (code, j) = try await sendParts(mov, size: size, cid: cid, seg: s, take: t, cookie: cookie) }
    if toPC != nil || code == 404 {   // rede de casa, ou VPS ainda sem a rota de partes: o pedaço inteiro
      if toPC == nil { sync { noParts = Date().addingTimeInterval(600) } }
      let (body, resp) = try await http.upload(for: request(cid: cid, seg: s, take: t, toPC: toPC, cookie: cookie), fromFile: mov)
      code = (resp as? HTTPURLResponse)?.statusCode ?? 0
      j = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]) ?? [:]
    }
    switch code {
    case 200..<300:
      guard j["sha256"] as? String == s.sha256 else { throw Wait(text: "\(where_) não confirmou o pedaço \(seg.seq) (sha256) — reenviando", seconds: 3) }
      // RECIBO: só agora o pedaço sai do iPhone
      try? FileManager.default.removeItem(at: mov); try? FileManager.default.removeItem(at: meta)
      if seg.seq % 30 == 0 { Diag.step("prores-recibo", ["cid": cid, "seq": seg.seq, "destino": where_, "mb": size / 1_000_000], send: false) }
    case 507: throw Wait(text: "VPS sem espaço pro mestre ProRes — fica no iPhone; o PC puxa e libera (tenta de novo em 1 min)", seconds: 60)
    case 401, 403:
      if toPC != nil { HomePC.shared.lost(); throw Wait(text: "PC recusou a senha — usando a VPS", seconds: 1) }
      throw Wait(text: "Login venceu — entre de novo; o mestre espera no iPhone", seconds: 0)
    default:
      if toPC != nil { HomePC.shared.lost() }
      throw Wait(text: "\(where_) respondeu \(code) no pedaço \(seg.seq) — tenta de novo", seconds: 10)
    }
  }
  /// pra VPS o pedaço vai em partes de 4 MB (PartUpload): queda no meio não joga fora o que já chegou
  private func sendParts(_ mov: URL, size: Int, cid: String, seg s: Seg, take t: Take?, cookie: String) async throws -> (Int, [String: Any]) {
    let base = partRequest(cid: cid, seg: s, take: t, size: size, cookie: cookie), sent = Tally(), total = Double(size)
    let wide = sync { () -> Int in let w = rough > 0 ? 1 : 3; rough = max(0, rough - 1); return w }
    do {
      let r = try await PartUpload.send(mov, bytes: size, width: wide, http: http, request: { Self.at($0, base) }) { n in
        self.setLine(String(format: "Mestre ProRes → VPS: pedaço %d · %.0f%% de %.0f MB", s.seq, min(100, Double(sent.add(n)) / total * 100), total / 1e6))
      }
      return (r.code, r.json)
    } catch { if (error as? URLError)?.code != .cancelled { sync { rough = 3 } }; throw error }
  }
  private final class Tally: @unchecked Sendable { private let lock = NSLock(); private var n = 0; func add(_ k: Int) -> Int { lock.lock(); defer { lock.unlock() }; n += k; return n } }
  private func partRequest(cid: String, seg s: Seg, take t: Take?, size: Int, cookie: String) -> URLRequest {
    var r = request(cid: cid, seg: s, take: t, toPC: nil, cookie: cookie)
    r.url = URL(string: "/api/rec/prores/part?cid=\(cid)&seq=\(s.seq)&size=\(size)&off=", relativeTo: Self.origin)!.absoluteURL
    r.timeoutInterval = 120
    return r
  }
  private static func at(_ off: Int, _ r: URLRequest) -> URLRequest { var q = r; q.url = URL(string: r.url!.absoluteString + String(off))!; return q }
  private func request(cid: String, seg s: Seg, take t: Take?, toPC: (URL, String)?, cookie: String) -> URLRequest {
    var url = toPC.map { $0.0.appendingPathComponent("seg") } ?? URL(string: "/api/rec/prores/seg", relativeTo: Self.origin)!.absoluteURL
    var c = URLComponents(url: url, resolvingAgainstBaseURL: true)!
    c.queryItems = [URLQueryItem(name: "cid", value: cid), URLQueryItem(name: "seq", value: String(s.seq))]
    url = c.url!
    var r = URLRequest(url: url); r.httpMethod = "PUT"; r.timeoutInterval = 600
    if toPC != nil { HomePC.shared.authorize(&r) } else { r.setValue(cookie, forHTTPHeaderField: "Cookie") }
    r.allowsCellularAccess = !CloudStream.wifiOnly
    r.setValue("video/quicktime", forHTTPHeaderField: "Content-Type")
    r.setValue(s.sha256, forHTTPHeaderField: "X-Sha256")
    if let d = try? JSONEncoder().encode(s) { r.setValue(d.base64EncodedString(), forHTTPHeaderField: "X-Seg") }
    if let t, let d = try? JSONEncoder().encode(t) { r.setValue(d.base64EncodedString(), forHTTPHeaderField: "X-Take") }
    return r
  }

  // ---- 0.13.4: envio em 2º plano do mestre (20/11: 5 tomadas HQ na rua ficaram no iPhone — o mestre só andava com o app aberto, um pedaço
  // de ~190 MB por vez). Ao sair do app os pedaços viram uploads do iOS (prioridade baixa: a gravação de sempre passa na frente).
  // 0.16.0: pra VPS eles vão em partes de 4 MB. O iOS só sobe arquivo inteiro, então cada parte vira uma cópia pequena no disco, em levas de
  // até ~1 GB; quando a leva termina o iOS acorda o app, que entrega a próxima (relay). O pedaço original só sai com o recibo dele inteiro.
  static let partDir = root.deletingLastPathComponent().appendingPathComponent("CowboyProResPartes")
  static let window: Int64 = 1_200_000_000
  @discardableResult private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
  private static func partFile(_ cid: String, _ seq: Int, _ off: Int) -> URL { partDir.appendingPathComponent("\(cid)_\(seq)_\(off)") }
  func handOff() {
    sync { hidden = true }
    DispatchQueue.main.async {
      var id = UIBackgroundTaskIdentifier.invalid
      let end = { if id != .invalid { UIApplication.shared.endBackgroundTask(id); id = .invalid } }
      id = UIApplication.shared.beginBackgroundTask(withName: "cowboy-mestre", expirationHandler: end)
      Task.detached(priority: .utility) {
        self.hush()
        for _ in 0..<40 where self.sync({ self.running }) { try? await Task.sleep(nanoseconds: 50_000_000) }
        await self.relay()
        DispatchQueue.main.async(execute: end)
      }
    }
  }
  /// de volta à tela: o envio normal reassume
  func resumeFront() { sync { hidden = false }; cleanParts(); wake() }
  /// cópias de partes sem tarefa no iOS (canceladas, ou de uma abertura anterior)
  private func cleanParts() {
    guard BGUpload.shared.settled else { return }
    DispatchQueue.global(qos: .utility).async {
      for n in (try? FileManager.default.contentsOfDirectory(atPath: Self.partDir.path)) ?? [] where !BGUpload.shared.busy("parte|" + n.replacingOccurrences(of: "_", with: "|")) {
        try? FileManager.default.removeItem(at: Self.partDir.appendingPathComponent(n))
      }
    }
  }
  func relay() async {
    if CloudStream.shared.onScreen { kick(); return }
    sync { hidden = true }
    // saiu do app gravando: a tomada fecha na fila dos quadros; a impressão digital só é calculada com a gravação parada
    for _ in 0..<40 where RecGate.recording { try? await Task.sleep(nanoseconds: 100_000_000) }
    guard !CloudStream.pausedAll, let cookie = await cookieProvider?(), !cookie.isEmpty else { return }
    // sem internet: a campainha acorda o app quando ela voltar (antes só tocava se a gravação da galeria também estivesse esperando)
    guard DeviceStatus.shared.network != .none else { if scan().total > 0 { BGUpload.shared.bell(cookie: cookie) }; return }
    let toPC = destination(), fm = FileManager.default
    var dark = false
    try? fm.createDirectory(at: Self.partDir, withIntermediateDirectories: true)
    let used = ((try? fm.contentsOfDirectory(at: Self.partDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []).reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    var room = min(Self.window, DeviceStatus.shared.freeBytes / 3) - used, n = 0, gb = 0.0
    takes: for d in ((try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
      guard let t = load(d.lastPathComponent) else { continue }
      let files = (try? fm.contentsOfDirectory(atPath: d.path)) ?? []
      for f in files.filter({ $0.hasPrefix("seg_") && $0.hasSuffix(".json") }).sorted() {
        guard !Task.isCancelled, sync({ hidden }), room > 0 else { break takes }
        let meta = d.appendingPathComponent(f), mov = d.appendingPathComponent(f.replacingOccurrences(of: ".json", with: ".mov"))
        guard let seq = Int(f.dropFirst(4).dropLast(5)), !BGUpload.shared.busy("prores|\(t.cid)|\(seq)"), !BGUpload.shared.busy(prefix: "parte|\(t.cid)|\(seq)|"),
              let size = (try? mov.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap({ $0 }), size > 0, let s = autoreleasepool(invoking: { self.hashed(meta) }) else { continue }
        var there: (offs: Set<Int>, done: Bool)?
        if toPC == nil { do { there = try await partsThere(cid: t.cid, seg: s, size: size, cookie: cookie) } catch { dark = true; break takes } }
        if toPC == nil, let there {
          if there.done { _ = receipt(cid: t.cid, seq: seq, sha: s.sha256!); continue }
          let base = partRequest(cid: t.cid, seg: s, take: t, size: size, cookie: cookie)
          guard let h = try? FileHandle(forReadingFrom: mov) else { continue }
          for off in stride(from: 0, to: size, by: PartUpload.size) where !there.offs.contains(off) {
            autoreleasepool {
              guard (try? h.seek(toOffset: UInt64(off))) != nil, let part = try? h.read(upToCount: min(PartUpload.size, size - off)), (try? part.write(to: Self.partFile(t.cid, seq, off))) != nil else { return }
              var r = Self.at(off, base); r.setValue(FileHash.sha256(part), forHTTPHeaderField: "X-Part-Sha256")
              BGUpload.shared.upload(request: r, file: Self.partFile(t.cid, seq, off), desc: "parte|\(t.cid)|\(seq)|\(off)", low: true)
              room -= Int64(part.count); gb += Double(part.count) / 1e9
            }
          }
          try? h.close()
        } else {
          BGUpload.shared.upload(request: request(cid: t.cid, seg: s, take: t, toPC: toPC, cookie: cookie), file: mov, desc: "prores|\(t.cid)|\(seq)|\(s.sha256!)|\(toPC != nil ? "pc" : "vps")", low: true)
          gb += Double(size) / 1e9
        }
        n += 1
      }
      if t.closed, t.doneTo == nil, !files.contains(where: { $0.hasPrefix("seg_") }) { try? await done(t, cookie: cookie) }
    }
    if dark { BGUpload.shared.bell(cookie: cookie) }   // a VPS não respondeu: tenta de novo mais tarde
    if n > 0 { Diag.step("prores-2o-plano", ["pedacos": n, "gb": String(format: "%.2f", gb), "destino": toPC != nil ? "pc" : "vps"]) }
  }
  /// o que a VPS já tem deste pedaço (nil = servidor sem a rota de partes)
  private func partsThere(cid: String, seg s: Seg, size: Int, cookie: String) async throws -> (offs: Set<Int>, done: Bool)? {
    var r = URLRequest(url: URL(string: "/api/rec/prores/part?cid=\(cid)&seq=\(s.seq)&size=\(size)&sha=\(s.sha256 ?? "")", relativeTo: Self.origin)!.absoluteURL)
    r.timeoutInterval = 10; r.setValue(cookie, forHTTPHeaderField: "Cookie")
    let (body, resp) = try await http.data(for: r), code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    let j = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    if code == 404, j != nil { return nil }   // só isto é servidor antigo. Rede fraca, login vencido ou VPS reiniciando não: o pedaço de ~190 MB iria inteiro, e o proxy corta aos 60 s
    guard code == 200, let got = j, let offs = got["offs"] as? [Int] else { throw Wait(text: "Mestre ProRes: a VPS não respondeu agora (\(code))", seconds: 10) }
    return (Set(offs), got["done"] as? Bool == true && got["sha256"] as? String == s.sha256)
  }
  /// RECIBO do pedaço inteiro (impressão digital igual): só agora ele sai do iPhone
  private func receipt(cid: String, seq: Int, sha: String) -> Bool {
    let dir = Self.root.appendingPathComponent(cid), meta = dir.appendingPathComponent(String(format: "seg_%06d.json", seq))
    guard let s = (try? Data(contentsOf: meta)).flatMap({ try? JSONDecoder().decode(Seg.self, from: $0) }), s.sha256 == sha else { return false }
    try? FileManager.default.removeItem(at: dir.appendingPathComponent(String(format: "seg_%06d.mov", seq)))
    try? FileManager.default.removeItem(at: meta)
    return true
  }
  /// resultado de um pedaço (ou parte) do mestre enviado pelo iOS
  func bgDone(desc: String, code: Int, json: [String: Any]) {
    let p = desc.split(separator: "|").map(String.init), ok = (200..<300).contains(code)
    guard p.count >= 4, let seq = Int(p[2]) else { return }
    if p[0] == "parte" {
      if let off = Int(p[3]) { try? FileManager.default.removeItem(at: Self.partFile(p[1], seq, off)) }   // a cópia; o pedaço continua inteiro aqui
      if ok, json["done"] as? Bool == true, let sha = json["sha256"] as? String { _ = receipt(cid: p[1], seq: seq, sha: sha) }
    } else if ok, json["sha256"] as? String == p[3] { _ = receipt(cid: p[1], seq: seq, sha: p[3]) }
    else if p.last == "pc" && code != 0 { HomePC.shared.lost() }
    if CloudStream.shared.onScreen { kick() }
  }
  private func done(_ t0: Take, cookie: String) async throws {
    var t = t0
    if t.take == nil, let s = t.streamCid { t.take = CloudStream.shared.takeID(s) }
    let body = try JSONEncoder().encode(t)
    var r: URLRequest
    let toPC = destination()
    if let dest = toPC { r = URLRequest(url: dest.0.appendingPathComponent("done")); HomePC.shared.authorize(&r) }
    else { r = URLRequest(url: URL(string: "/api/rec/prores/done", relativeTo: Self.origin)!.absoluteURL); r.setValue(cookie, forHTTPHeaderField: "Cookie") }
    r.httpMethod = "POST"; r.httpBody = body; r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.timeoutInterval = 60
    let (_, resp) = try await http.data(for: r)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(code) else { if toPC != nil { HomePC.shared.lost() }; throw Wait(text: "Fim do mestre não confirmado (\(code)) — tenta de novo", seconds: 10) }
    // tudo entregue com recibo: some a pasta da tomada no iPhone
    try? FileManager.default.removeItem(at: Self.root.appendingPathComponent(t.cid))
    Diag.step("prores-entregue", ["cid": t.cid, "pedacos": t.count, "destino": toPC != nil ? "pc" : "vps", "take": t.take ?? ""])
    setLine("Mestre ProRes entregue (\(t.count) pedaços) — o PC emenda no F:\\CowboyRec\\ProRes")
  }
  private func setLine(_ s: String) { DispatchQueue.main.async { self.line = s } }
  private func publishCounters(_ w: (next: (String, Item)?, total: Int, bytes: Int64)) { let gb = Double(w.bytes) / 1e9; DispatchQueue.main.async { self.pendingGB = gb } }
}

/// Ajustes › ProRes Log extra (soma à gravação de sempre; desligado = o app como era)
struct ProResSettingsSection: View {
  let recording: Bool
  var onMaster: ((Bool) -> Void)? = nil
  @ObservedObject var up = ProResUploader.shared
  @State private var on = ProResPrefs.enabled
  @State private var home = ProResPrefs.home
  @State private var away = ProResPrefs.away
  @State private var broken = ProResUploader.broken()
  @State private var askDelete = false
  private var brokenText: String {
    let n = broken.count, bytes: Int64 = broken.reduce(0) { $0 + ProResUploader.size($1) }
    let what = n == 1 ? "1 pedaço do mestre ficou incompleto" : "\(n) pedaços do mestre ficaram incompletos"
    return "O app fechou gravando e \(what) (\(Kit.size(bytes))). A gravação normal tem esse trecho. Fica aqui até você decidir."
  }
  var body: some View {
    Section("Mestre ProRes (armazenamento)") {
      Toggle("Gravar mestre ProRes (Apple Log 10 bits)", isOn: $on).disabled(recording)
        .onChange(of: on) { _, v in if let onMaster { onMaster(v) } else { ProResPrefs.enabled = v }; if v { ProResUploader.shared.wake() } }
      if on { Text("MODO MESTRE (trabalho pesado): câmera a 30 qps no mesmo 4K (o mestre é 30), tela sem atraso em Log cru, e gravando: sem conversão, sem efeitos, sem envio (sobe ao parar) e áudio cru. Desligar volta o formato que você escolheu.").font(.caption2) }
      if !on { Text("DESLIGADO: só a gravação de sempre (HEVC). Ligue para guardar o mestre de cinema.").font(.caption).foregroundStyle(.orange) }
      if on {
        let free = Double(DeviceStatus.shared.freeBytes - ProResPolicy.minFreeBytes) / 1e9, rate = ProResPolicy.gbPerMinute(away, width: 3840, height: 2160, fps: 30)
        Text(String(format: "iPhone com espaço pra ~%.0f min de mestre %@ 4K (%.1f GB/min) antes de parar com 5 GB livres.", max(0, free) / max(0.1, rate), away.label, rate)).font(.caption)
          .foregroundStyle(free / max(0.1, rate) < 5 ? .orange : .secondary)
      }
      if on {
        Picker("Em casa (Wi-Fi → PC)", selection: $home) { ForEach(ProResFlavor.allCases, id: \.self) { Text($0.label).tag($0) } }
          .disabled(recording).onChange(of: home) { _, v in ProResPrefs.home = v }
        Picker("Fora (internet → VPS)", selection: $away) { ForEach(ProResFlavor.allCases, id: \.self) { Text($0.label).tag($0) } }
          .disabled(recording).onChange(of: away) { _, v in ProResPrefs.away = v }
        Text(up.pcOnline ? "PC de casa achado na rede: o mestre vai direto pro F:\\CowboyRec (\(home.label))." : "PC de casa fora de alcance: o mestre vai pra VPS (\(away.label)) e o PC puxa de lá.").font(.caption)
          .foregroundStyle(up.pcOnline ? .green : .secondary)
        Text(String(format: "4K30: %@ ≈ %.1f GB/min · %@ ≈ %.1f GB/min. Gravando a 60, o mestre sai a 30 (sem SSD é o limite da Apple); a gravação de sempre continua igual. Cada pedaço de 2 s só sai do iPhone com recibo; o iPhone guarda só o que a rede ainda não levou. Fora de casa, no 4G, o HQ acumula no iPhone (sobe depois sozinho); com menos de 5 GB livres o mestre para e a gravação de sempre segue.",
          home.label, ProResPolicy.gbPerMinute(home, width: 3840, height: 2160, fps: 30), away.label, ProResPolicy.gbPerMinute(away, width: 3840, height: 2160, fps: 30))).font(.caption2)
      }
      if up.pendingGB > 0.01 { Text(String(format: "Mestre no iPhone esperando envio: %.1f GB", up.pendingGB)).font(.caption) }
      if !up.line.isEmpty { Text(up.line).font(.caption2) }
      if !up.notice.isEmpty { Text(up.notice).font(.caption2).foregroundStyle(.orange) }
      Button("Procurar o PC / retomar envio") { ProResUploader.shared.wake() }
      if !broken.isEmpty {
        Text(brokenText).font(.caption)
        ForEach(broken, id: \.self) { u in ShareLink("Exportar \(u.lastPathComponent.suffix(14))", item: u) }
        Button("Apagar do iPhone", role: .destructive) { askDelete = true }
          .confirmationDialog("Apagar os pedaços incompletos?", isPresented: $askDelete, titleVisibility: .visible) {
            Button("Apagar de vez", role: .destructive) { for u in broken { try? FileManager.default.removeItem(at: u) }; broken = ProResUploader.broken(); DeviceStatus.shared.refresh() }
            Button("Cancelar", role: .cancel) {}
          }
      }
    }
    .onAppear { ProResUploader.shared.wake() }
  }
}

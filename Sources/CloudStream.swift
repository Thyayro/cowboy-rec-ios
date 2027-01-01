import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#endif

// FILMAR DIRETO NA VPS: o gravador entrega um pedaço de MP4 fragmentado por segundo (init + fragmentos). A VPS remonta o arquivo,
// converte Log/HLG e gera o reprodutor.
//
// NUNCA PERDER FILMAGEM (regra do operador, 01/11). 0.16.0 — o que mudou depois do caso de 09/12 (55 pedaços presos no iPhone sem o
// pedaço 0, que já tinha saído com recibo antes de a nuvem apagar a tomada):
//  1. TODO pedaço fica no iPhone até a nuvem confirmar o ARQUIVO INTEIRO (stop = "done", com o total de bytes). Apagaram a tomada na
//     nuvem no meio do envio? O iPhone cria outra e manda tudo de novo, desde o começo.
//  2. Cada pedaço nasce com impressão digital (sha256) feita na memória, antes de ir pro disco: a nuvem confere na chegada.
//  3. Vários pedaços sobem ao mesmo tempo (a nuvem aceita fora de ordem). Um pedaço ruim não segura a fila, uma tomada ruim não segura
//     as outras, e a volta da rede retoma na hora. Nada de laço perguntando 8× por segundo: só anda quando há o que fazer.
//  4. Tomada já confirmada fica de cópia no iPhone pra assistir sem internet, enquanto houver espaço de sobra (trimCache).
final class CloudStream: ObservableObject, @unchecked Sendable {
  static let shared = CloudStream()
  static var origin = URL(string: "https://cowboy-editor.ybguyl.easypanel.host")!
  enum Health: String { case idle, ok, slow, offline, error }
  enum Phase: String { case recording = "gravando", sending = "subindo", waiting = "esperando", paused = "pausada", kept = "guardada", done = "pronta" }
  struct Mark: Codable, Equatable { var at: Double; var k: String; var text: String? }
  struct Meta: Codable, Equatable {
    var good: Bool? = nil, scene: String? = nil, shot: Int? = nil, note: String? = nil, marks: [Mark]? = nil
    var isEmpty: Bool { self == Meta() }
    var json: [String: Any] { (try? JSONEncoder().encode(self)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:] }
  }
  /// uma tomada deste iPhone, do jeito que a tela mostra
  struct Row: Identifiable, Equatable {
    let id: String
    var title: String, created: Date, ms: Int, bytes: Int64, sent: Int64, pieces: Int, got: Int
    var phase: Phase, why: String, meta: Meta, playable: Bool, take: String?, first: Bool
  }
  struct Kept: Identifiable { let id: String; let title: String; let mb: Double; let why: String }
  @Published private(set) var health = Health.idle
  @Published private(set) var line = ""
  @Published private(set) var pendingMB: Double = 0   // ainda sem confirmação da nuvem
  @Published private(set) var diskMB: Double = 0      // tudo que está no iPhone, com as cópias já confirmadas
  @Published private(set) var rows: [Row] = []
  @Published private(set) var kept: [Kept] = []       // a nuvem recusou: fica no iPhone até o operador reenviar ou apagar
  @Published var notice = ""                          // aviso que a tela mostra até o operador tocar

  struct Manifest: Codable {
    var cid: String
    var owner: String
    var created: Date
    var session: String?
    var take: String?
    var produced: Int
    var closed: Bool
    var durationMs: Int
    var body: Data
    var title: String
    var dead: String?
    var a0: Double? = nil   // relógio da câmera (s) da 1ª amostra de som entregue ao gravador
    var v0: Double? = nil   // idem, 1º quadro — o servidor alinha o áudio por eles
    // 0.16.0 (fichas antigas não têm: tudo opcional)
    var done: Date? = nil       // a nuvem confirmou o arquivo inteiro: o que está aqui é cópia
    var keep: Bool? = nil       // esta cópia só sai do iPhone à mão (tomada resgatada)
    var meta: Meta? = nil
    var metaSent: Bool? = nil
    var sides: [String]? = nil  // acompanhantes já entregues
    var renew: Int? = nil       // quantas vezes a tomada foi recriada na nuvem
    var paused: Bool? = nil
    var cut: String? = nil      // a gravação não terminou pelo botão (o app fechou)
    var late: [String]? = nil   // acompanhantes grandes que ainda faltam (a tomada fechou em 2º plano sem eles)
    var freed: Int? = nil       // último pedaço que já saiu do iPhone com recibo da nuvem (faltou espaço, ou ficha da 0.15.0)
  }
  private struct Piece { var bytes: Int; var ms: Int; var sha: String? }
  private final class Take {
    var m: Manifest
    let dir: URL
    /// fechada na nuvem, mas ainda devendo uma anotação ou um acompanhante
    var owes: Bool { m.done != nil && (m.metaSent == false || !(m.late ?? []).isEmpty) }
    /// cópia que pode sair do iPhone
    var spare: Bool { m.done != nil && m.keep != true && !owes }
    var info: [Int: Piece] = [:]   // tudo que a tomada produziu
    var local = Set<Int>()         // no disco do iPhone
    var mem: [Int: Data] = [:]     // só quando o disco recusou a escrita
    var next: Int?                 // a nuvem tem tudo ANTES deste; nil = perguntar a ela
    var held = Set<Int>()          // a nuvem guardou fora de ordem
    var flying = Set<Int>()        // subindo agora, por aqui
    var busy = false               // registrando ou fechando (um por vez)
    var holdUntil = Date.distantPast, fails = 0, rounds = 0
    var note = "", live = false
    var told: Meta?                // a anotação que foi junto com o último "terminou"
    let ink = NSLock()             // índice no disco
    init(m: Manifest, dir: URL) { self.m = m; self.dir = dir }
    func has(_ s: Int) -> Bool { local.contains(s) || mem[s] != nil }
    /// dá pra mandar a tomada inteira de novo? (pedaço de 0 byte = trecho que já se sabia perdido)
    var whole: Bool { (0..<m.produced).allSatisfy { has($0) || info[$0]?.bytes == 0 } }
    var total: Int64 { info.values.reduce(0) { $0 + Int64($1.bytes) } }
    var localBytes: Int64 { info.reduce(0) { $0 + (local.contains($1.key) ? Int64($1.value.bytes) : 0) } }
  }
  private enum Job {
    case open(Take), piece(Take, Int), finish(Take), meta(Take)
    var take: Take { switch self { case .open(let t), .piece(let t, _), .finish(let t), .meta(let t): return t } }
  }
  private enum Fail: Error { case login, full(String), gone(String), http(Int, String), again(Double, String), stuck(String) }

  static var smallPart = 1 << 20
  static var pace = 1.0                       // o teste no Mac acelera as esperas
  static let sideKinds = ["thumb", "gcsv", "space", "cube", "fx", "cam"]
  static let emptySha = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  var cookieProvider: (() async -> String?)?
  var ownerProvider: (() async -> String?)?   // conta lembrada (o iOS pode abrir o app escondido, sem tela)
  /// confere que o vídeo abre (cabeçalho + 1º pedaço num arquivo temporário) antes de mandar uma tomada resgatada
  var opens: ((URL) async -> Bool)?
  private let lock = NSLock()
  private let io = DispatchQueue(label: "cowboy.stream.disk", qos: .utility)
  private let root: URL
  private var takes: [Take] = []
  private var owner: String?
  private var workers = 0, bgMode = false, loaded = false
  private var netHold = Date.distantPast, netFails = 0, netFailAt = Date.distantPast, lastTry = Date.distantPast
  private var loginHold = Date.distantPast, needLogin = false
  private var wakeAt: Date?
  private var first: String?            // "enviar primeiro"
  private var samples: [(at: Date, bytes: Int)] = []
  private var diskFail = 0, touched = false, handing = false, handAgain = false
  private var rescuing = Set<String>()  // tomadas sendo consertadas agora
  private var noParts = Date.distantPast // servidor sem a rota de partes: até quando mandar inteiro
  private var cutAt = Date.distantPast   // o caminho derrubou um pedaço inteiro: por 10 min os grandes vão em partes
  private var calm = 0                  // rede caindo: um pedaço por vez até 3 chegarem seguidos (4 juntos em rede ruim = nenhum termina)
  #if canImport(UIKit)
  private var background: UIBackgroundTaskIdentifier = .invalid
  #endif
  private let http: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.httpShouldSetCookies = false; c.timeoutIntervalForRequest = 90; c.allowsCellularAccess = true
    c.allowsExpensiveNetworkAccess = true; c.allowsConstrainedNetworkAccess = true
    c.httpMaximumConnectionsPerHost = 4; c.urlCache = nil
    return URLSession(configuration: c, delegate: CowboyNoRedirect(), delegateQueue: nil)
  }()

  /// só no Wi-Fi (desligado de fábrica: o operador quer que suba pelo celular também) e pausar tudo
  static var wifiOnly: Bool { get { UserDefaults.standard.bool(forKey: "enviarSoWifi") } set { UserDefaults.standard.set(newValue, forKey: "enviarSoWifi"); shared.kick() } }
  static var pausedAll: Bool { get { UserDefaults.standard.bool(forKey: "enviosPausados") } set { UserDefaults.standard.set(newValue, forKey: "enviosPausados"); if newValue { shared.hush() }; shared.kick() } }

  init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CowboyStream")) {
    self.root = root
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    Self.noBackup(root)
    // mexeram no relógio do iPhone: as esperas são por hora, e uma hora que não chega mais travaria a fila
    NotificationCenter.default.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: nil) { [weak self] _ in
      guard let self else { return }
      self.sync {
        self.netHold = .distantPast; self.loginHold = .distantPast; self.lastTry = .distantPast; self.noParts = .distantPast; self.cutAt = .distantPast; self.wakeAt = nil
        for t in self.takes { t.holdUntil = .distantPast }
      }
      self.kick()
    }
    #if canImport(UIKit)
    NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in
      guard let self else { return }
      let mb = self.sync { self.takes.reduce(0) { $0 + $1.mem.values.reduce(0) { $0 + $1.count } } } / 1_048_576
      self.io.async { self.spillAll() }
      Diag.step("memoria-aviso", ["fila_ram_mb": mb, "gravando": RecGate.recording])
    }
    #endif
    // a rede voltou ou mudou: nada de esperar a próxima tentativa
    DeviceStatus.shared.watchNetwork { [weak self] _, now in
      guard let self, now != .none else { return }
      self.sync { self.netHold = .distantPast; self.netFails = 0; self.lastTry = .distantPast }
      self.kick()
    }
  }
  /// vídeo não entra no backup do iPhone (iCloud/computador): são dezenas de GB que já vão pra nuvem do Cowboy
  static func noBackup(_ url: URL) { var u = url, v = URLResourceValues(); v.isExcludedFromBackup = true; try? u.setResourceValues(v) }

  @discardableResult private func sync<T>(_ f: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try f() }
  private func find(_ cid: String) -> Take? { takes.first { $0.m.cid == cid } }   // trava presa
  private func pieceURL(_ dir: URL, _ s: Int) -> URL { dir.appendingPathComponent(String(format: "%06d.m4s", s)) }
  func sideFile(_ cid: String, kind: String) -> URL { root.appendingPathComponent(cid).appendingPathComponent("side." + kind) }

  // ------------------------------------------------------------------ gravação (chamado pela câmera)
  func begin(owner: String, title: String, body: [String: Any]) -> String {
    let cid = "ios" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20).lowercased()
    let dir = root.appendingPathComponent(cid)
    let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
    let t = Take(m: Manifest(cid: cid, owner: owner, created: Date(), produced: 0, closed: false, durationMs: 0, body: data, title: title), dir: dir)
    t.live = true
    // na lista ANTES de a pasta existir: a leitura da fila (abrir o app e já gravar) apagava pasta vazia que não conhecia
    sync { takes.append(t); if self.owner == nil { self.owner = owner } }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    save(t)
    if DeviceStatus.shared.freeBytes < 30_000_000_000 { io.async { self.trimCache(all: true) } }   // vai precisar do espaço
    return cid
  }
  /// salvamento imediato: o pedaço está no disco (com fsync) antes de qualquer envio; memória só se o iPhone recusar a escrita
  func push(_ cid: String, _ data: Data, durationMs: Int, seconds: Double = 0) {
    guard let (t, seq) = sync({ () -> (Take, Int)? in
      guard let t = find(cid) else { return nil }
      let s = t.m.produced; t.m.produced += 1; t.m.durationMs = max(t.m.durationMs, durationMs); return (t, s)
    }) else { Diag.step("pedaco-sem-tomada", ["cid": cid, "bytes": data.count]); return }
    let sha = FileHash.sha256(data), url = pieceURL(t.dir, seq)
    var ok = Self.write(data, to: url)
    if !ok { relieve(); ok = Self.write(data, to: url) }   // disco cheio: cópias já confirmadas saem primeiro
    let fails = sync { () -> Int in
      t.info[seq] = Piece(bytes: data.count, ms: Int((seconds * 1000).rounded()), sha: sha)
      if ok { t.local.insert(seq) } else { t.mem[seq] = data; diskFail += 1 }
      return ok ? 0 : diskFail
    }
    if ok { note(t, seq) } else if fails == 1 || fails % 60 == 0 { Diag.step("stream-disco-recusou", ["pedaco": seq, "falhas": fails, "erro": String(cString: strerror(errno))]) }
    if seq == 0 { io.async { TakeHeader.keep(data, body: t.m.body, root: self.root) } }
    if !RecGate.holdsAll { kick() }
  }
  func side(_ cid: String, kind: String, data: Data) { try? data.write(to: sideFile(cid, kind: kind), options: .atomic) }
  /// relógio do 1º quadro e do 1º som, já na ficha: se o app cair no meio, a nuvem ainda sincroniza certo
  func mark(_ cid: String, a0: Double, v0: Double) {
    guard let t = sync({ () -> Take? in let t = find(cid); t?.m.a0 = a0; t?.m.v0 = v0; return t }) else { return }
    io.async { self.save(t) }
  }
  func addMark(_ cid: String, at: Double, kind: String, text: String? = nil) {
    setMeta(cid) { $0.marks = ($0.marks ?? []) + [Mark(at: (at * 10).rounded() / 10, k: kind, text: text)] }
  }
  func close(_ cid: String, durationMs: Int, a0: Double? = nil, v0: Double? = nil) {
    guard let t = sync({ () -> Take? in
      guard let t = find(cid) else { return nil }
      t.m.closed = true; t.live = false; t.m.durationMs = durationMs > 0 ? durationMs : t.m.durationMs
      t.m.a0 = a0 ?? t.m.a0; t.m.v0 = v0 ?? t.m.v0
      return t
    }) else { return }
    if sync({ t.m.produced <= 1 && t.m.take == nil }) {   // só o cabeçalho, nenhum quadro: não há o que guardar nem mandar
      sync { takes.removeAll { $0 === t } }
      try? FileManager.default.removeItem(at: t.dir)
      Diag.step("tomada-vazia", ["cid": cid]); touch(); return
    }
    spill(t); save(t)
    // a câmera fecha a tomada DEPOIS de o app ir pro fundo: o resto (e o "terminou") vai pro iOS de novo
    if sync({ bgMode }) { handOff() } else { kick() }
    touch()
  }
  /// número da tomada no servidor (se já foi registrada) — o mestre ProRes leva junto pra o PC achar a tomada da galeria
  func takeID(_ cid: String) -> String? {
    if let t = sync({ find(cid) }) { return sync { t.m.take } }
    return manifest(root.appendingPathComponent(cid))?.take
  }

  // ------------------------------------------------------------------ disco
  /// grava e só dá por gravado depois do fsync: bateria acabando não leva o pedaço
  static func write(_ data: Data, to url: URL) -> Bool {
    let tmp = url.path + ".tmp", fd = Darwin.open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard fd >= 0 else { return false }
    let wrote = data.withUnsafeBytes { raw -> Bool in
      var p = 0
      while p < raw.count {
        let n = Darwin.write(fd, raw.baseAddress! + p, raw.count - p)
        if n < 0 { if errno == EINTR { continue }; return false }
        p += n
      }
      return true
    }
    let ok = wrote && fsync(fd) == 0
    Darwin.close(fd)
    guard ok, rename(tmp, url.path) == 0 else { unlink(tmp); return false }
    return true
  }
  /// índice da tomada: uma linha por pedaço (a ficha inteira não é mais regravada a cada segundo)
  private func note(_ t: Take, _ s: Int) {
    guard let p = sync({ t.info[s] }) else { return }
    let data = Data("\(s) \(p.bytes) \(p.ms) \(p.sha ?? "-")\n".utf8), url = t.dir.appendingPathComponent("index.txt")
    t.ink.lock(); defer { t.ink.unlock() }
    let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o644); guard fd >= 0 else { return }
    _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
    Darwin.close(fd)
  }
  private func save(_ t: Take) {
    guard let data = sync({ try? JSONEncoder().encode(t.m) }) else { return }
    t.ink.lock(); defer { t.ink.unlock() }
    _ = Self.write(data, to: t.dir.appendingPathComponent("take.json"))
  }
  private func manifest(_ dir: URL) -> Manifest? { (try? Data(contentsOf: dir.appendingPathComponent("take.json"))).flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) } }
  private func spill(_ t: Take) {
    for (s, d) in sync({ t.mem }) where Self.write(d, to: pieceURL(t.dir, s)) { sync { t.mem[s] = nil; t.local.insert(s) }; note(t, s) }
  }
  func spillAll() { for t in sync({ takes }) { spill(t) } }
  private func load(_ dir: URL) -> Take? {
    guard let m = manifest(dir) else { return nil }
    let t = Take(m: m, dir: dir), fm = FileManager.default
    if let text = try? String(contentsOf: dir.appendingPathComponent("index.txt"), encoding: .utf8) {
      for row in text.split(separator: "\n") {
        let p = row.split(separator: " "); guard p.count >= 4, let s = Int(p[0]), let b = Int(p[1]), let ms = Int(p[2]) else { continue }
        t.info[s] = Piece(bytes: b, ms: ms, sha: p[3] == "-" ? nil : String(p[3]))
      }
    }
    for n in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
      if n.hasSuffix(".tmp") { try? fm.removeItem(at: dir.appendingPathComponent(n)); continue }
      guard n.hasSuffix(".m4s"), let s = Int(n.dropLast(4)) else { continue }
      let b = ((try? fm.attributesOfItem(atPath: dir.appendingPathComponent(n).path))?[.size] as? NSNumber)?.intValue ?? 0
      if b == 0 || b < t.info[s]?.bytes ?? 0 { Diag.step("pedaco-cortado", ["cid": m.cid, "pedaco": s, "bytes": b]); continue }
      t.local.insert(s)
      if t.info[s]?.bytes != b { t.info[s] = Piece(bytes: b, ms: t.info[s]?.ms ?? 1000, sha: nil) }   // ficha antiga, sem índice
    }
    // 0.15.0: o pedaço saía do iPhone com o recibo. O que falta no começo está na nuvem, não perdido
    let lo = t.local.min() ?? m.produced
    if lo > 0, t.info[0] == nil { t.m.freed = max(m.freed ?? -1, lo - 1) }
    let top = max(t.local.max() ?? -1, t.info.keys.max() ?? -1) + 1
    if top > 0, !m.closed || top > m.produced { t.m.produced = top }
    return t
  }
  /// ficha ilegível (bateria acabou no meio da escrita?): a filmagem está ali, então a ficha é refeita
  private func rebuild(_ dir: URL, _ owner: String) -> Take? {
    guard ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains(where: { $0.hasSuffix(".m4s") }) else { return nil }
    let made = ((try? FileManager.default.attributesOfItem(atPath: dir.path))?[.creationDate] as? Date) ?? Date(), f = DateFormatter()
    f.dateFormat = "dd/MM HH:mm"
    let body = (try? JSONSerialization.data(withJSONObject: ["label": "Câmera do iPhone", "mime": "video/mp4", "convert": "none"])) ?? Data("{}".utf8)
    let m = Manifest(cid: dir.lastPathComponent, owner: owner, created: made, produced: 0, closed: false, durationMs: 0, body: body, title: "Recuperada \(f.string(from: made))")
    guard let d = try? JSONEncoder().encode(m), Self.write(d, to: dir.appendingPathComponent("take.json")) else { return nil }
    Diag.step("ficha-refeita", ["cid": m.cid])
    return load(dir)
  }
  /// abre o app (ou entra na conta): tudo que está no iPhone volta pra fila. Roda fora da thread da tela.
  func resume(owner: String) {
    sync { self.owner = owner; needLogin = false; loginHold = .distantPast }
    io.async {
      self.loadQueue(owner)
      // primeiro vê o que o iOS ainda está subindo sozinho
      BGUpload.shared.settle { hidden in
        if hidden { self.sync { self.bgMode = true }; self.handOff() } else { self.kick() }
      }
    }
  }
  /// acordado pelo iOS: entrega a ele o que ainda falta (o processo pode ser novo, sem a fila na memória)
  func relay() async {
    if onScreen { kick(); return }
    if !sync({ loaded }) {
      guard let o = await ownerProvider?() else { return }
      sync { owner = o; bgMode = true }
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in io.async { self.loadQueue(o); c.resume() } }
    }
    await handOver()
  }
  private func loadQueue(_ owner: String) {   // fila do disco
    var fresh: [Take] = [], saved: [String] = []
    for dir in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
      guard sync({ find(dir.lastPathComponent) == nil }), let t = load(dir) ?? rebuild(dir, owner) else { continue }
      if t.m.produced == 0 { try? FileManager.default.removeItem(at: dir); continue }
      if !t.m.closed {   // o app fechou gravando: a tomada termina no último pedaço salvo
        t.m.closed = true; t.m.cut = "o app fechou gravando"
        t.m.durationMs = max(t.m.durationMs, t.info.values.reduce(0) { $0 + $1.ms })
        save(t)
        if t.m.produced > 1 { saved.append("\(t.m.title) (\(CameraLive.clock(t.m.durationMs / 1000)))") }
        Diag.step("tomada-recuperada", ["cid": t.m.cid, "pedacos": t.m.produced, "ms": t.m.durationMs])
      }
      fresh.append(t)
    }
    sync {
      let have = Set(takes.map { $0.m.cid })
      takes += fresh.filter { !have.contains($0.m.cid) }
      takes.sort { $0.m.created < $1.m.created }
    }
    if !saved.isEmpty { let s = saved.joined(separator: ", "); DispatchQueue.main.async { self.notice = "O app fechou no meio da gravação. Está salvo: \(s)." } }
    if sync({ () -> Bool in let f = loaded; loaded = true; return !f || !fresh.isEmpty }) { reportQueue() }
    trimCache()
    rescue()
    touch()
  }

  // ------------------------------------------------------------------ cópias no iPhone (espaço)
  static let cacheMax: Int64 = 4_000_000_000, cacheFloor: Int64 = 15_000_000_000
  /// tomada confirmada na nuvem fica aqui pra assistir sem internet só enquanto sobra espaço; a mais antiga sai primeiro
  private func trimCache(all: Bool = false) {
    guard all || !RecGate.recording else { return }
    let free = DeviceStatus.shared.freeBytes
    var drop: [Take] = []
    sync {
      let done = takes.filter(\.spare).sorted { $0.m.done! > $1.m.done! }
      var sum: Int64 = 0
      for (i, t) in done.enumerated() {
        let b = t.localBytes; sum += b
        let last = i == 0 && free > 8_000_000_000 && b < 1_000_000_000   // a última fica pra rever, mesmo com menos folga
        if all || (!last && (free < Self.cacheFloor || sum > Self.cacheMax)) { drop.append(t) }
      }
      takes.removeAll { t in drop.contains { $0 === t } }
    }
    for t in drop { try? FileManager.default.removeItem(at: t.dir) }
    if !drop.isEmpty { Diag.step("copia-liberada", ["tomadas": drop.count, "livre_gb": Double(free) / 1e9]); touch(); DeviceStatus.shared.refresh() }
  }
  /// espaço no fim, gravando: saem as cópias confirmadas e, só quando o disco já recusou gravar, os pedaços que a nuvem já tem (nunca o pedaço 0)
  func relieve(pieces: Bool = true) {
    var urls: [URL] = [], dirs: [URL] = []
    sync {
      for t in takes where t.spare { dirs.append(t.dir) }
      takes.removeAll(where: \.spare)
      if dirs.isEmpty, pieces {
        // guardada = a nuvem perdeu a tomada: o recibo antigo não vale mais, e o que está aqui é tudo que existe
        for t in takes where t.m.dead == nil && t.m.take != nil { for s in t.local.sorted() where s > 0 && s < (t.next ?? 0) { urls.append(pieceURL(t.dir, s)); t.local.remove(s); t.m.freed = max(t.m.freed ?? -1, s) } }
      }
    }
    if !urls.isEmpty { for t in sync({ takes.filter { $0.m.freed != nil } }) { save(t) } }   // primeiro a ficha, depois o arquivo
    for u in dirs + urls { try? FileManager.default.removeItem(at: u) }
    if !dirs.isEmpty || !urls.isEmpty { Diag.step("espaco-aliviado", ["copias": dirs.count, "pedacos": urls.count]); touch() }
  }
  /// botão "liberar espaço": tira do iPhone só o que a nuvem confirmou inteiro
  func freeUp() {
    io.async {
      let gone = self.sync { () -> [URL] in let ok: (Take) -> Bool = { $0.m.done != nil && !$0.owes }, d = self.takes.filter(ok).map { $0.dir }; self.takes.removeAll(where: ok); return d }
      for u in gone { try? FileManager.default.removeItem(at: u) }
      Diag.step("copia-liberada-mao", ["tomadas": gone.count]); self.touch(); DeviceStatus.shared.refresh()
    }
  }

  // ------------------------------------------------------------------ o que o operador manda
  /// Reenviar: volta pra fila do começo — sessão e tomada novas no servidor, com todos os pedaços guardados.
  func retry(_ cid: String, owner: String) {
    Task.detached { [weak self] in
      guard let self, let t = self.sync({ self.find(cid) }) else { return }
      if self.sync({ !t.has(0) && t.info[0]?.bytes != 0 && !t.local.isEmpty }), !(await self.repair(t)) {
        // mandar sem o cabeçalho = arquivo que não abre: fica guardada até ter de onde tirar um
        DispatchQueue.main.async { self.notice = "Falta o começo do arquivo desta gravação. Grave uma tomada curta no mesmo formato (câmera, 4K e qps iguais) e toque em Reenviar de novo: o app usa o começo dela pra consertar. Nada foi apagado." }
        return
      }
      self.sync { t.m.owner = owner; t.m.paused = nil; self.renewed(t); t.m.renew = (t.m.renew ?? 0) + 1; t.m.dead = nil }
      self.save(t); Diag.step("stream-reenviar", ["cid": cid]); self.touch(); self.kick()
    }
  }
  /// Apagar do iPhone: SÓ por ação manual do operador (confirmada na tela)
  func discard(_ cid: String) {
    guard let t = sync({ () -> Take? in guard let t = find(cid), t.m.closed else { return nil }; takes.removeAll { $0 === t }; return t }) else { return }
    Diag.step("stream-apagado-manual", ["cid": cid, "na_nuvem": t.m.done != nil, "pedacos": t.local.count])
    io.async { try? FileManager.default.removeItem(at: t.dir); self.touch(); DeviceStatus.shared.refresh() }
  }
  func setPaused(_ cid: String, _ on: Bool) {
    guard let t = sync({ () -> Take? in let t = find(cid); t?.m.paused = on ? true : nil; t?.holdUntil = .distantPast; return t }) else { return }
    io.async { self.save(t) }; touch(); kick()
  }
  /// esta sobe antes das outras
  func prioritize(_ cid: String) {
    guard let t = sync({ () -> Take? in first = cid; let t = find(cid); t?.m.paused = nil; t?.holdUntil = .distantPast; return t }) else { return }
    io.async { self.save(t) }; touch(); kick()
  }
  /// "tomada boa", cena, número, anotação: vai junto no fim do envio, ou na hora se a tomada já está na nuvem
  func setMeta(_ cid: String, _ change: (inout Meta) -> Void) {
    guard let t = sync({ () -> Take? in
      guard let t = find(cid) else { return nil }
      var m = t.m.meta ?? Meta(); change(&m); t.m.meta = m; t.m.metaSent = false; return t
    }) else { return }
    io.async { self.save(t) }; touch(); if !RecGate.recording { kick() }
  }
  func meta(_ cid: String) -> Meta { sync { find(cid)?.m.meta ?? Meta() } }
  /// pedaços locais em ordem, pra assistir sem internet (nil = a tomada não está inteira aqui)
  func localPieces(_ cid: String) -> [(url: URL, seconds: Double)]? {
    sync {
      guard let t = find(cid), t.m.closed, t.whole, t.m.produced > 1 else { return nil }
      return (0..<t.m.produced).compactMap { s in t.local.contains(s) ? (pieceURL(t.dir, s), Double(t.info[s]?.ms ?? 1000) / 1000) : nil }
    }
  }

  // ------------------------------------------------------------------ envio
  /// para o que está subindo agora (começou a gravar, pausou): o pedaço volta pra fila inteiro
  func hush() { http.getAllTasks { $0.forEach { $0.cancel() } } }
  func kick() {
    lock.lock()
    while !bgMode, BGUpload.shared.settled, workers < width, let j = pick() {
      workers += 1
      Task.detached(priority: .utility) { [weak self] in await self?.work(j) }
    }
    arm()
    lock.unlock()
    if !RecGate.holdsAll { touch() }
  }
  private func work(_ start: Job) async {
    var job: Job? = start
    while let j = job {
      await run(j)
      job = sync { () -> Job? in
        let n = !bgMode && workers <= width ? pick() : nil
        if n == nil { workers -= 1 }
        return n
      }
      kick()
    }
  }
  /// quantos ao mesmo tempo: o protocolo limita cada fluxo em rede distante, então 3–4 juntos enchem a rede
  private var width: Int {   // trava presa
    if RecGate.recording || calm > 0 { return 1 }
    if RecGate.isHot { return 2 }
    return DeviceStatus.shared.network == .wifi ? 4 : 3
  }
  private func rank(_ t: Take) -> Int { t.live ? 0 : t.m.cid == first ? 1 : t.m.meta?.good == true ? 2 : 3 }
  private func ready(_ t: Take) -> Bool { t.m.dead == nil && t.m.paused != true && (owner == nil || t.m.owner == owner) && RecGate.allows(stream: t.m.cid) }
  private func pick() -> Job? {   // trava presa
    let now = Date()
    guard now >= netHold, now >= loginHold, !Self.pausedAll else { return nil }
    let net = DeviceStatus.shared.network
    if net == .cell, Self.wifiOnly { return nil }
    if net == .none, now.timeIntervalSince(lastTry) < 30 { return nil }
    for t in takes.filter(ready).sorted(by: { rank($0) != rank($1) ? rank($0) < rank($1) : $0.m.created < $1.m.created }) where t.holdUntil <= now && !t.busy {
      if t.m.done != nil {
        if t.owes, t.m.take != nil, !RecGate.recording { t.busy = true; lastTry = now; return .meta(t) }
        continue
      }
      let n = t.m.produced
      if t.m.take == nil || t.next == nil {
        guard t.flying.isEmpty, n > 1 || t.m.closed else { continue }   // só registra na nuvem quando já existe imagem
        t.busy = true; lastTry = now; return .open(t)
      }
      if let s = (t.next!..<max(t.next!, n)).prefix(400).first(where: { s in
        !t.flying.contains(s) && (s == t.next! || !t.held.contains(s)) && (t.has(s) || t.m.closed) && !BGUpload.shared.busy("\(t.m.cid)|\(s)")
      }) { t.flying.insert(s); lastTry = now; return .piece(t, s) }
      if t.m.closed, t.flying.isEmpty, t.next! >= n { t.busy = true; lastTry = now; return .finish(t) }
    }
    return nil
  }
  /// um único despertador: o primeiro horário em que alguma espera acaba
  private func arm() {   // trava presa
    let now = Date()
    var at = takes.filter { $0.m.dead == nil && ($0.m.done == nil || $0.owes) }.map { max($0.holdUntil, max(netHold, loginHold)) }.filter { $0 > now }
    if DeviceStatus.shared.network == .none, takes.contains(where: { $0.m.dead == nil && $0.m.done == nil }) { at.append(max(now, lastTry).addingTimeInterval(30)) }
    guard let next = at.min() else { return }
    if let w = wakeAt, w > now, w <= next { return }
    wakeAt = next
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + next.timeIntervalSince(now) + 0.05) { [weak self] in
      guard let self, self.sync({ () -> Bool in if self.wakeAt == next { self.wakeAt = nil; return true }; return false }) else { return }
      self.kick()
    }
  }
  private func run(_ job: Job) async {
    let t = job.take
    func letGo() { if case .piece(_, let s) = job { t.flying.remove(s) } else { t.busy = false } }   // trava presa
    guard let cookie = await cookieProvider?(), !cookie.isEmpty else {
      sync { letGo(); needLogin = true; loginHold = after(15) }; touch(); return
    }
    do {
      switch job {
      case .open: try await register(t, cookie)
      case .piece(_, let s): try await send(t, s, cookie)
      case .finish: try await finish(t, cookie)
      case .meta: try await sendMeta(t, cookie)
      }
      sync { letGo(); needLogin = false; netFails = 0 }
    } catch { sync { letGo() }; failed(t, error) }
  }
  private func after(_ s: Double) -> Date { Date().addingTimeInterval(s * Self.pace) }
  private func failed(_ t: Take, _ error: Error) {
    let now = Date()
    if let e = error as? URLError, e.code == .cancelled || sync({ bgMode }) { return }   // gravação começou, pausou ou saiu do app: volta pra fila sem castigo
    guard let f = error as? Fail else {
      // rede: espera curta que cresce, valendo pra todas; a volta da rede zera (watchNetwork)
      let n = sync { () -> Int in
        calm = 3
        if now.timeIntervalSince(netFailAt) > Self.pace { netFails += 1; netFailAt = now }
        netHold = after(min(20, pow(2, Double(min(netFails, 5))) / 2))
        return netFails
      }
      if n == 1 || n % 20 == 0 { Diag.step("envio-sem-rede", ["vez": n, "erro": error.localizedDescription]) }
      touch(); return
    }
    switch f {
    case .login: sync { needLogin = true; loginHold = after(20) }
    case .full(let why):
      let n = sync { () -> Int in t.fails += 1; t.holdUntil = after(t.fails > 10 ? 300 : 60); t.note = "a nuvem está sem espaço"; return t.fails }
      if n == 1 || n % 10 == 0 { Diag.step("stream-nuvem-cheia", ["cid": t.m.cid, "err": why, "vez": n]) }
    case .gone(let why): renewOrKeep(t, why)
    case .stuck(let why): dead(t, why)
    case .again(let s, let why): sync { t.fails += 1; t.holdUntil = after(s); t.note = why }
    case .http(let code, let why):
      let (n, left) = sync { () -> (Int, Int) in
        t.fails += 1; t.holdUntil = after(min(120, pow(2, Double(min(t.fails, 7))))); t.note = "o servidor respondeu \(code)"
        if [408, 413, 502, 504].contains(code) { cutAt = now }
        return (t.fails, t.m.produced - (t.next ?? 0))
      }
      if n == 1 || n % 10 == 0 { Diag.step("stream-erro-http", ["cid": t.m.cid, "take": t.m.take ?? "", "http": code, "erro": why, "pedaco": t.next ?? -1, "falhas": n, "na_fila": left]) }
    }
    touch()
  }
  private func check(_ code: Int, _ j: [String: Any]) throws {
    let why = j["error"] as? String
    switch code {
    case 200..<300: return
    case 401, 403: throw Fail.login
    case 404, 410:
      // só vale se quem respondeu foi o NOSSO servidor: com ele reiniciando, quem devolve 404 é o proxy — e isso já "guardou" tomada à toa
      if let why { throw Fail.gone(why) }
      throw Fail.http(code, "sem o servidor")
    case 507: throw Fail.full(why ?? "")
    default: throw Fail.http(code, why ?? "")
    }
  }
  /// registra na nuvem e pergunta o que ela já tem
  private func register(_ t: Take, _ cookie: String) async throws {
    let id = sync { t.m.cid + ((t.m.renew ?? 0) > 0 ? "r\(t.m.renew!)" : "") }
    if sync({ t.m.session == nil }) {
      let (c, j) = try await call("/api/rec/session", "POST", json: ["cid": "s" + id, "title": t.m.title, "device": "Cowboy Rec iOS (nativo, direto na nuvem)", "source": ["type": "iphone", "model": "iPhone", "method": "native-stream"]], cookie: cookie)
      try check(c, j)
      guard let s = j["session"] as? String else { throw Fail.http(c, "sessão sem número") }
      sync { t.m.session = s }; save(t)
    }
    if sync({ t.m.take == nil }) {
      var body = ((try? JSONSerialization.jsonObject(with: t.m.body)) as? [String: Any]) ?? [:]
      body["session"] = sync { t.m.session! }; body["cid"] = id
      let (c, j) = try await call("/api/rec/take", "POST", json: body, cookie: cookie)
      if c == 404, j["error"] != nil { sync { t.m.session = nil }; save(t); throw Fail.again(2, "a sessão sumiu da nuvem") }
      try check(c, j)
      guard let k = j["take"] as? String else { throw Fail.http(c, "tomada sem número") }
      sync { t.m.take = k }; save(t)
      ProResUploader.shared.linkTake(streamCid: t.m.cid, take: k)   // o mestre ProRes leva o número desta tomada
    }
    let (c, j) = try await call("/api/rec/take-status?take=\(sync { t.m.take! })", cookie: cookie)
    try check(c, j)
    guard let next = j["next"] as? Int ?? j["chunks"] as? Int else { throw Fail.http(c, "sem recibo") }
    let n = sync { () -> Int in
      t.next = next; t.held = Set(j["have"] as? [Int] ?? []).filter { $0 > next }; t.note = ""
      // ficha da 0.15.0 sem nenhum pedaço aqui: o que a nuvem tem é tudo que existe
      if t.m.closed, t.local.isEmpty, t.mem.isEmpty, next > 0, next < t.m.produced { t.m.produced = next }
      return t.m.produced
    }
    if j["status"] as? String == "done", next < n { throw Fail.gone("a nuvem fechou a tomada com \(next) de \(n) pedaços") }
  }
  private func send(_ t: Take, _ s: Int, _ cookie: String) async throws {
    guard let take = sync({ t.m.take }) else { return }
    guard BGUpload.shared.claim("\(t.m.cid)|\(s)") else { return }
    defer { BGUpload.shared.release("\(t.m.cid)|\(s)") }
    let url = pieceURL(t.dir, s), ram = sync { t.mem[s] }
    var data = ram, sha = sync { t.info[s]?.sha }
    if ram == nil {
      if sync({ !t.local.contains(s) }) || !FileManager.default.fileExists(atPath: url.path) {
        if s <= sync({ t.m.freed ?? -1 }) { throw Fail.stuck("a nuvem perdeu pedaços que já tinham saído do iPhone com recibo") }
        if s == 0 { throw Fail.stuck("falta o começo do arquivo") }   // rescue() conserta com o cabeçalho de outra tomada igual
        // pedaço que sumiu do iPhone: vai um pedaço VAZIO no lugar. O MP4 em fragmentos toca e só pula aquele segundo; renumerar o resto
        // (como até a 0.15.0) podia duplicar o que a nuvem já tinha guardado fora de ordem.
        data = Data(); sha = Self.emptySha
        sync { t.local.remove(s); t.info[s] = Piece(bytes: 0, ms: 0, sha: Self.emptySha) }; note(t, s)
        Diag.step("stream-buraco", ["cid": t.m.cid, "take": take, "pedaco": s, "de": t.m.produced])
      } else if sha == nil, let h = FileHash.sha256(url) { sha = h; sync { t.info[s]?.sha = h } }
    }
    let query = "take=\(take)&seq=\(s)&dur=\(sync { t.m.durationMs })", size = sync { t.info[s]?.bytes ?? 0 }
    var c = 404, j: [String: Any] = [:]
    // rede ruim e pedaço grande: em partes (o proxy da VPS corta pedido de mais de 60 s). Servidor antigo não tem a rota: vai inteiro
    if data == nil, let sha, size > 2 * Self.smallPart, sync({ Date() > noParts && (calm > 0 || Date().timeIntervalSince(cutAt) < 600 || (speed > 0 && Double(size) / speed > 20)) }) {
      var base = URLRequest(url: URL(string: "/api/rec/chunk-part?\(query)&size=\(size)", relativeTo: Self.origin)!.absoluteURL)
      base.httpMethod = "PUT"; base.setValue(cookie, forHTTPHeaderField: "Cookie"); base.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type"); base.setValue(sha, forHTTPHeaderField: "X-Sha256")
      let plain = base, root = base.url!.absoluteString
      (c, j) = try await PartUpload.send(url, bytes: size, part: Self.smallPart, width: sync { calm > 0 } ? 1 : 2, http: http) { off in var r = plain; r.url = URL(string: root + "&off=\(off)")!; return r }
      if (300..<400).contains(c) { c = 401 }
      if c == 404, j.isEmpty || (j["error"] as? String)?.hasPrefix("rota") == true { j = [:]; sync { noParts = Date().addingTimeInterval(600) } }
    }
    if c == 404, j.isEmpty {
      (c, j) = try await call("/api/rec/chunk?" + query, "PUT", data: data, file: data == nil ? url : nil, cookie: cookie, sha: sha)
    }
    switch c {
    case 409:   // fechada lá, ou longe demais da vez: pergunta de novo o que ela tem
      sync { t.next = nil }; throw Fail.again(2, "a nuvem pediu pra conferir")
    case 422:
      // estragou no caminho (manda de novo) ou no próprio iPhone (a conta não bate nem aqui): aí vai como está, sem a conferência
      if data == nil, let want = sha, FileHash.sha256(url) != want {
        sync { t.info[s]?.sha = nil }; Diag.step("pedaco-estragado-no-iphone", ["cid": t.m.cid, "pedaco": s])
      }
      throw Fail.again(1, "um pedaço chegou estragado e vai de novo")
    default: try check(c, j)
    }
    guard j["ok"] as? Bool == true else { throw Fail.http(c, "resposta estranha") }
    sync { received(t, s, j) }
    touch()
  }
  private func received(_ t: Take, _ s: Int, _ j: [String: Any]) {   // trava presa
    if j["held"] as? Bool == true { t.held.insert(s) }
    if let now = t.next, let n = j["next"] as? Int, n > now { t.next = n; t.held = t.held.filter { $0 > n } }
    calm = max(0, calm - 1)
    t.fails = 0; t.note = j["lixeira"] as? Bool == true ? "está na lixeira da galeria" : ""
    samples.append((Date(), t.info[s]?.bytes ?? 0)); if samples.count > 400 { samples.removeFirst(200) }
  }
  /// bytes/s dos últimos 15 s
  private var speed: Double {   // trava presa
    let now = Date(), s = samples.filter { now.timeIntervalSince($0.at) < 15 }
    guard let a = s.first?.at else { return 0 }
    return Double(s.reduce(0) { $0 + $1.bytes }) / max(3, now.timeIntervalSince(a))
  }
  var uploadMbps: Double { sync { speed } * 8 / 1_000_000 }

  private func finish(_ t: Take, _ cookie: String) async throws {
    guard let take = sync({ t.m.take }) else { return }
    for kind in Self.sideKinds where sync({ !(t.m.sides ?? []).contains(kind) }) {
      let url = sideFile(t.m.cid, kind: kind)
      guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue, size > 0 else { continue }
      do { try await sendSide(take, kind, url, size, cookie); sync { t.m.sides = (t.m.sides ?? []) + [kind] }; save(t) }
      catch let f as Fail {
        // acompanhante com defeito não pode segurar a filmagem: depois de 3 tentativas a tomada fecha sem ele (o arquivo fica no iPhone)
        guard case .http(let code, _) = f, sync({ t.fails >= 2 }) else { throw f }
        Diag.step("acompanhante-recusado", ["cid": t.m.cid, "tipo": kind, "http": code, "kb": size / 1024])
      }
    }
    let (c, j) = try await call("/api/rec/stop", "POST", json: stopBody(t), cookie: cookie)
    try check(c, j)
    let status = j["status"] as? String ?? "?", n = sync { t.m.produced }, got = j["chunks"] as? Int ?? n
    if status == "done", got >= n { confirmed(t); return }
    // a nuvem diz que falta alguma coisa: pergunta de onde, e os pedaços (que ainda estão aqui) vão de novo
    let round = sync { () -> Int in t.next = nil; t.rounds += 1; return t.rounds }
    Diag.step("stream-nao-fechou", ["cid": t.m.cid, "take": take, "status": status, "na_nuvem": got, "pedacos": n, "vez": round])
    if round >= 6 { throw Fail.gone("a nuvem não confirmou o arquivo inteiro (\(got) de \(n) pedaços)") }
    throw Fail.again(Double(min(30, 2 * round)), "a nuvem ainda está conferindo")
  }
  private func confirmed(_ t: Take) {
    // anotou enquanto o "terminou" estava no caminho: a anotação nova ainda tem de ir
    sync { t.m.done = Date(); t.m.dead = nil; t.m.metaSent = t.m.meta == t.told; t.note = ""; if first == t.m.cid { first = nil } }
    save(t)
    Diag.step("tomada-na-nuvem", ["cid": t.m.cid, "take": t.m.take ?? "", "pedacos": t.m.produced, "mb": t.total / 1_000_000, "mbps": String(format: "%.1f", uploadMbps)])
    io.async { self.trimCache() }
    touch(); if sync({ t.owes }) { kick() }
  }
  /// arquivo de acompanhamento em partes de até 8 MB (giroscópio de uma hora passa do limite do servidor)
  private func sendSide(_ take: String, _ kind: String, _ url: URL, _ size: Int, _ cookie: String) async throws {
    let type = kind == "thumb" ? "image/jpeg" : "text/plain; charset=utf-8", part = 8 << 20, path = "/api/rec/side?take=\(take)&kind=\(kind)"
    guard size > part else {
      let (c, j) = try await call(path, "PUT", file: url, cookie: cookie, type: type)
      if c != 400 { try check(c, j) }   // 400 = este servidor não conhece o tipo
      return
    }
    let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
    var first = true
    while let d = try h.read(upToCount: part), !d.isEmpty {
      let (c, j) = try await call(path + (first ? "" : "&append=1"), "PUT", data: d, cookie: cookie, type: type)
      if c == 400 { return }
      try check(c, j); first = false
    }
  }
  private func stopBody(_ t: Take) -> [String: Any] {
    sync {
      var b: [String: Any] = ["take": t.m.take ?? "", "chunks": t.m.produced, "duration_ms": t.m.durationMs, "reason": t.m.cut ?? "iPhone nativo — direto na nuvem"]
      if let a = t.m.a0 { b["a0"] = a }; if let v = t.m.v0 { b["v0"] = v }
      if t.info.count == t.m.produced { b["bytes"] = t.total }   // ficha antiga (0.15.0) não sabe o total: a nuvem confere só os pedaços
      t.told = t.m.meta
      if let m = t.m.meta, !m.isEmpty { b["meta"] = m.json }
      return b
    }
  }
  private func sendMeta(_ t: Take, _ cookie: String) async throws {
    guard let take = sync({ t.m.take }) else { return }
    for kind in sync({ t.m.late ?? [] }) {
      let url = sideFile(t.m.cid, kind: kind)
      if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue, size > 0 {
        do { try await sendSide(take, kind, url, size, cookie) } catch Fail.gone { }   // apagada de propósito na galeria: nada a completar (nem a mandar de novo)
      }
      sync { t.m.late?.removeAll { $0 == kind }; t.m.sides = (t.m.sides ?? []) + [kind] }; save(t)
    }
    guard sync({ t.m.metaSent == false }) else { return }
    var b = sync { t.m.meta ?? Meta() }.json; b["take"] = take
    let (c, j) = try await call("/api/rec/take", "PATCH", json: b, cookie: cookie)
    if ![404, 405, 410].contains(c) { try check(c, j) }   // apagada de propósito lá, ou servidor antigo: nada a marcar
    sync { t.m.metaSent = true }; save(t)
  }
  /// a tomada não existe mais na nuvem: com todos os pedaços aqui, começa outra; senão fica guardada com o motivo
  private func renewOrKeep(_ t: Take, _ why: String) {
    let can = sync { () -> Bool in
      guard t.whole, (t.m.renew ?? 0) < 4 else { return false }
      renewed(t); t.m.renew = (t.m.renew ?? 0) + 1; t.holdUntil = after(2); t.note = "recomeçando o envio"; return true
    }
    if can { save(t); Diag.step("stream-recomeca", ["cid": t.m.cid, "por": why, "vez": t.m.renew ?? 0, "pedacos": t.m.produced]) } else { dead(t, why) }
  }
  private func renewed(_ t: Take) {   // trava presa
    t.m.session = nil; t.m.take = nil; t.m.sides = nil; t.m.late = nil; t.m.metaSent = nil; t.m.done = nil; t.next = nil; t.held = []; t.fails = 0; t.rounds = 0
  }
  /// recusa definitiva: a tomada sai da fila mas FICA no iPhone
  private func dead(_ t: Take, _ why: String) {
    spill(t)
    sync { t.m.dead = why; t.next = nil; t.held = [] }
    save(t)
    Diag.step("stream-guardada", ["cid": t.m.cid, "por": why, "pedacos": t.local.count, "memoria": t.mem.count])
    touch()
  }
  private func call(_ path: String, _ method: String = "GET", json: [String: Any]? = nil, data: Data? = nil, file: URL? = nil, cookie: String, type: String? = nil, sha: String? = nil) async throws -> (Int, [String: Any]) {
    var r = URLRequest(url: URL(string: path, relativeTo: Self.origin)!.absoluteURL)
    r.httpMethod = method
    r.setValue(cookie, forHTTPHeaderField: "Cookie")
    if method != "GET" { r.setValue(type ?? (json == nil ? "application/octet-stream" : "application/json"), forHTTPHeaderField: "Content-Type") }
    if let sha { r.setValue(sha, forHTTPHeaderField: "X-Sha256") }
    let got: (Data, URLResponse)
    if let file { got = try await http.upload(for: r, fromFile: file) }   // direto do disco: o pedaço não passa pela memória do app
    else if let d = try json.map({ try JSONSerialization.data(withJSONObject: $0) }) ?? data { got = try await http.upload(for: r, from: d) }
    else { got = try await http.data(for: r) }
    guard let h = got.1 as? HTTPURLResponse else { throw Fail.http(0, "sem resposta") }
    if (300..<400).contains(h.statusCode) { return (401, [:]) }
    return (h.statusCode, ((try? JSONSerialization.jsonObject(with: got.0)) as? [String: Any]) ?? [:])
  }

  // ------------------------------------------------------------------ resgate: tomada sem o pedaço 0 (cabeçalho do vídeo)
  /// 09/12: o pedaço 0 saiu do iPhone com recibo e a tomada foi apagada na nuvem. O cabeçalho só descreve o formato (não tem imagem nem
  /// som) e sai igual em toda tomada do mesmo formato, então o de outra serve. Só entra se o vídeo abrir de verdade.
  private func rescue() {
    let list = sync { takes.filter { $0.m.dead != nil && !$0.has(0) && $0.local.contains(1) } }
    for t in list {
      let key = "resgate-\(Diag.version)-\(t.m.cid)"
      guard !UserDefaults.standard.bool(forKey: key), sync({ rescuing.insert(t.m.cid).inserted }) else { continue }
      Task.detached { [weak self] in
        guard let self else { return }
        defer { self.sync { _ = self.rescuing.remove(t.m.cid) } }
        guard await self.repair(t) else { return }
        UserDefaults.standard.set(true, forKey: key)
        self.sync { self.renewed(t); t.m.renew = (t.m.renew ?? 0) + 1; t.m.dead = nil }
        self.save(t); self.touch(); self.kick()
        DispatchQueue.main.async { self.notice = "A gravação \(t.m.title), que estava presa no iPhone, foi consertada e está subindo. A cópia daqui continua guardada." }
      }
    }
  }
  private func repair(_ t: Take) async -> Bool {
    guard let p = sync({ t.has(0) ? nil : t.local.filter { $0 > 0 }.min() }) else { return false }
    for h in TakeHeader.candidates(t.m.body, root: root) {
      guard let p1 = try? Data(contentsOf: pieceURL(t.dir, p)) else { return false }
      let probe = FileManager.default.temporaryDirectory.appendingPathComponent("resgate-\(t.m.cid).mp4")
      defer { try? FileManager.default.removeItem(at: probe) }
      guard (try? (h + p1).write(to: probe)) != nil, await opens?(probe) == true else { continue }
      guard Self.write(h, to: pieceURL(t.dir, 0)) else { return false }
      // o que tinha saído do iPhone e a nuvem perdeu vira trecho vazio: o resto toca no lugar certo
      sync {
        t.local.insert(0); t.info[0] = Piece(bytes: h.count, ms: 0, sha: FileHash.sha256(h)); t.m.keep = true; t.m.freed = nil
        for i in 1..<max(1, p) { t.info[i] = Piece(bytes: 0, ms: 0, sha: Self.emptySha) }
      }
      for i in 0..<max(1, p) { note(t, i) }
      save(t)
      Diag.step("cabecalho-refeito", ["cid": t.m.cid, "pedacos": t.local.count])
      return true
    }
    Diag.step("cabecalho-sem-modelo", ["cid": t.m.cid, "formato": TakeHeader.key(t.m.body) ?? "?"])
    return false
  }

  // ------------------------------------------------------------------ app fora da tela: quem sobe é o iOS (BGUpload)
  func enterBackground() {
    sync { bgMode = true }; BGUpload.shared.fresh()
    #if canImport(UIKit)
    DispatchQueue.main.async {
      guard self.background == .invalid else { return }
      self.background = UIApplication.shared.beginBackgroundTask(withName: "cowboy-upload") { [weak self] in self?.endBackground() }
    }
    #endif
    handOff()
  }
  private func endBackground() {
    #if canImport(UIKit)
    DispatchQueue.main.async { if self.background != .invalid { UIApplication.shared.endBackgroundTask(self.background); self.background = .invalid } }
    #endif
  }
  /// registra cada tomada no servidor e entrega TODOS os pedaços que faltam ao iOS, que sobe com o iPhone bloqueado ou o app fechado
  private func handOff() {
    guard sync({ () -> Bool in if handing { handAgain = true; return false }; handing = true; return true }) else { return }
    Task.detached(priority: .userInitiated) { [weak self] in
      guard let self else { return }
      while true {
        await self.handOver()
        // saiu do app gravando: a câmera ainda está fechando a tomada
        for _ in 0..<80 where self.sync({ self.takes.contains { $0.live } && !self.handAgain && self.bgMode }) { try? await Task.sleep(nanoseconds: 100_000_000) }
        if self.sync({ () -> Bool in if self.handAgain { self.handAgain = false; return false }; self.handing = false; return true }) { break }
      }
      self.endBackground()
    }
  }
  private func handOver() async {
    spillAll()
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in self.http.getAllTasks { $0.forEach { $0.cancel() }; c.resume() } }
    for _ in 0..<20 where sync({ workers > 0 }) { try? await Task.sleep(nanoseconds: 50_000_000) }
    guard !Self.pausedAll, let cookie = await cookieProvider?(), !cookie.isEmpty else { return }
    let list = sync { takes.filter { $0.m.dead == nil && $0.m.done == nil && $0.m.paused != true && !$0.live && (owner == nil || $0.m.owner == owner) }.sorted { rank($0) != rank($1) ? rank($0) < rank($1) : $0.m.created < $1.m.created } }
    var queued = 0, n = 0, dark = false
    for t in list {
      guard sync({ bgMode }) else { return }   // voltou pra tela no meio: o laço normal assume
      if sync({ t.m.take == nil || t.next == nil }) {
        do { try await register(t, cookie) }
        catch let f as Fail { if case .gone(let why) = f { renewOrKeep(t, why) }; dark = true; continue }
        catch { dark = true; break }   // sem internet agora: a campainha acorda o app quando ela voltar
      }
      guard let take = sync({ t.m.take }) else { continue }
      let (cid, dur, seqs) = sync { (t.m.cid, t.m.durationMs, ((t.next ?? 0)..<max(t.next ?? 0, t.m.produced)).filter { t.local.contains($0) && !t.held.contains($0) }) }
      for s in seqs where !BGUpload.shared.busy("\(cid)|\(s)") {
        var r = plain("/api/rec/chunk?take=\(take)&seq=\(s)&dur=\(dur)", "PUT", cookie)
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if let h = sync({ t.info[s]?.sha }) { r.setValue(h, forHTTPHeaderField: "X-Sha256") }
        BGUpload.shared.upload(request: r, file: pieceURL(t.dir, s), desc: "\(cid)|\(s)", low: false); queued += 1
      }
      n += 1
      // tomada já fechada no iPhone: acompanhantes e o "terminou" também sobem pelo iOS (o servidor espera o último pedaço chegar)
      guard sync({ t.m.closed }) else { continue }
      for kind in Self.sideKinds where sync({ !(t.m.sides ?? []).contains(kind) }) && !BGUpload.shared.busy("side|\(cid)|\(kind)") {
        let f = sideFile(cid, kind: kind)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? NSNumber)?.intValue, size > 0 else { continue }
        // mais de 44 min de giroscópio não cabe num envio do iOS: vai em partes quando o app abrir, e a tomada fecha sem esperar por ele
        if size >= 16 << 20 { if sync({ () -> Bool in if (t.m.late ?? []).contains(kind) { return false }; t.m.late = (t.m.late ?? []) + [kind]; return true }) { save(t) }; continue }
        var r = plain("/api/rec/side?take=\(take)&kind=\(kind)", "PUT", cookie)
        r.setValue(kind == "thumb" ? "image/jpeg" : "text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        BGUpload.shared.upload(request: r, file: f, desc: "side|\(cid)|\(kind)", low: false)
      }
      if !BGUpload.shared.busy("stop|\(cid)"), let data = try? JSONSerialization.data(withJSONObject: stopBody(t)) {
        let f = t.dir.appendingPathComponent("stop.json")
        guard Self.write(data, to: f) else { continue }
        var r = plain("/api/rec/stop", "POST", cookie); r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        BGUpload.shared.upload(request: r, file: f, desc: "stop|\(cid)", low: false)
      }
    }
    if dark { BGUpload.shared.bell(cookie: cookie) }
    if n > 0 || dark { Diag.step("envio-2o-plano", ["pedacos": queued, "tomadas": n, "sem_rede": dark]) }
  }
  private func plain(_ path: String, _ method: String, _ cookie: String) -> URLRequest {
    var r = URLRequest(url: URL(string: path, relativeTo: Self.origin)!.absoluteURL)
    r.httpMethod = method; r.setValue(cookie, forHTTPHeaderField: "Cookie"); r.allowsCellularAccess = !Self.wifiOnly
    return r
  }
  /// voltou pra tela: o que o iOS já está mandando continua com ele; o resto volta pra cá, de onde a nuvem está
  func leaveBackground() {
    let was = sync { () -> Bool in let was = bgMode; bgMode = false; if was { for t in takes where t.m.done == nil { t.next = nil } }; return was }
    BGUpload.shared.takeOver { self.kick() }
    guard was else { return }
    endBackground()
    io.async { self.trimCache() }
  }
  /// pedaço enviado pelo iOS (o app pode ter acabado de acordar em 2º plano, sem a fila carregada: aí a próxima abertura pergunta à nuvem)
  /// app aberto na tela (com a fila carregada): falha do envio do iOS volta pro laço daqui em vez de esperar a vez lá
  var onScreen: Bool { sync { loaded && !bgMode } }
  func bgDone(cid: String, seq: Int, code: Int, json: [String: Any]) {
    if (200..<300).contains(code), json["ok"] as? Bool == true, let t = sync({ find(cid) }) {
      sync { received(t, seq, json) }
      // o "terminou" já tinha chegado e este era o pedaço que faltava: a nuvem fechou sozinha
      if json["fechada"] as? Bool == true, json["status"] as? String == "done", sync({ t.m.closed && t.m.done == nil && (t.next ?? 0) >= t.m.produced }) { confirmed(t) }
    }
    // recusado (login, tomada apagada lá): pergunta à nuvem antes de mandar qualquer pedaço de novo
    if (400..<500).contains(code), let t = sync({ find(cid) }) { sync { t.next = nil } }
    if !sync({ bgMode }) { kick() }
  }
  func bgMetaDone(desc: String, code: Int, json: [String: Any]) {
    let p = desc.split(separator: "|").map(String.init); guard p.count >= 2, (200..<300).contains(code) else { if !sync({ bgMode }) { kick() }; return }
    let t = sync { find(p[1]) }
    if p[0] == "side", p.count == 3, let t { sync { t.m.sides = (t.m.sides ?? []) + [p[2]] }; io.async { self.save(t) } }
    guard p[0] == "stop" else { return }
    let status = json["status"] as? String ?? "?"
    Diag.step("envio-2o-plano-terminou", ["cid": p[1], "status": status])
    guard status == "done" else { return }
    if let t { if (json["chunks"] as? Int ?? t.m.produced) >= t.m.produced { confirmed(t) } }
    else if var m = manifest(root.appendingPathComponent(p[1])), (json["chunks"] as? Int ?? Int.max) >= max(m.produced, 1) {
      m.done = Date(); m.metaSent = m.meta == nil   // com anotação, a próxima abertura confirma (o "terminou" pode ter saído antes dela)
      if let d = try? JSONEncoder().encode(m) { _ = Self.write(d, to: root.appendingPathComponent(p[1]).appendingPathComponent("take.json")) }
    }
  }

  // ------------------------------------------------------------------ tela e telemetria
  func list() -> [Row] { sync { takes.map(row) } }
  private func phase(_ t: Take) -> (Phase, String) {   // trava presa
    if t.live { return (.recording, "") }
    if let d = t.m.dead { return (.kept, d) }
    if t.m.done != nil { return (.done, t.m.cut ?? "") }
    if let o = owner, t.m.owner != o { return (.kept, "gravada na conta \(t.m.owner): entre nela pra enviar") }
    if t.m.paused == true || Self.pausedAll { return (.paused, "") }
    if needLogin { return (.waiting, "esperando o login") }
    if RecGate.recording { return (.waiting, "sobe quando parar de gravar") }
    if DeviceStatus.shared.network == .none || netFails > 0 { return (.waiting, "sem internet") }
    if Self.wifiOnly, DeviceStatus.shared.network == .cell { return (.waiting, "esperando o Wi-Fi") }
    if !t.flying.isEmpty || t.busy { return (.sending, t.note) }
    return (.waiting, t.note.isEmpty ? "na fila" : t.note)
  }
  private func row(_ t: Take) -> Row {   // trava presa
    let (p, why) = phase(t), n = t.next ?? 0, got = t.m.done != nil ? t.m.produced : min(t.m.produced, n + t.held.count)
    let sent = t.m.done != nil ? t.total : t.info.reduce(Int64(0)) { $0 + ($1.key < n || t.held.contains($1.key) ? Int64($1.value.bytes) : 0) }
    return Row(id: t.m.cid, title: t.m.title, created: t.m.created, ms: t.m.durationMs, bytes: t.total, sent: sent, pieces: t.m.produced, got: got, phase: p, why: why,
               meta: t.m.meta ?? Meta(), playable: t.m.closed && t.whole && t.m.produced > 1, take: t.m.take, first: t.m.cid == first)
  }
  /// junta os avisos pra tela (no máximo ~2 por segundo; gravando, 1 a cada 2 s)
  private func touch() {
    guard sync({ () -> Bool in if touched { return false }; touched = true; return true }) else { return }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (RecGate.recording ? 2 : 0.4)) {
      let (list, state) = self.sync { () -> ([Row], (Health, String)) in self.touched = false; let l = self.takes.map(self.row).sorted { $0.created > $1.created }; return (l, self.state(l)) }
      let wait = Double(list.filter { $0.phase != .done }.reduce(0) { $0 + $1.bytes - $1.sent }) / 1_048_576
      let disk = Double(self.sync { self.takes.reduce(Int64(0)) { $0 + $1.localBytes } }) / 1_048_576
      let dead = list.filter { $0.phase == .kept }.map { Kept(id: $0.id, title: $0.title, mb: Double($0.bytes) / 1_048_576, why: $0.why) }
      DispatchQueue.main.async {
        if self.rows != list { self.rows = list }
        if self.health != state.0 { self.health = state.0 }; if self.line != state.1 { self.line = state.1 }
        if abs(self.pendingMB - wait) > 0.5 || wait == 0 && self.pendingMB != 0 { self.pendingMB = wait }
        if abs(self.diskMB - disk) > 0.5 || disk == 0 && self.diskMB != 0 { self.diskMB = disk }
        if self.kept.map(\.id) != dead.map(\.id) || self.kept.map(\.why) != dead.map(\.why) { self.kept = dead }
      }
    }
  }
  private func state(_ l: [Row]) -> (Health, String) {   // trava presa
    let kept = l.filter { $0.phase == .kept }.count, all = Self.pausedAll, rest = l.filter { $0.phase != .done && $0.phase != .kept && $0.phase != .recording }
    let wait = all ? rest : rest.filter { $0.phase != .paused }, held = rest.count - wait.count   // pausada uma a uma não conta como subindo
    var extra = ""
    if held > 0 { extra += " · \(held) pausada\(held > 1 ? "s" : "")" }
    if kept > 0 { extra += " · \(kept) guardada\(kept > 1 ? "s" : "") no iPhone" }
    let n = wait.count, many = "\(n) tomada\(n == 1 ? "" : "s")"
    if l.contains(where: { $0.phase == .recording }) { return RecGate.holdsAll || n > 0 ? (.ok, "Gravando no iPhone: sobe ao parar") : (.ok, "Gravando direto na nuvem") }
    guard n > 0 else {
      if kept > 0 { return (.error, "\(kept) gravaç\(kept > 1 ? "ões guardadas" : "ão guardada") no iPhone: veja em Tomadas") }
      if held > 0 { return (.slow, "\(held) tomada\(held > 1 ? "s pausadas" : " pausada") no iPhone") }
      return (.idle, "Tudo na nuvem")
    }
    if all { return (.slow, "Envios pausados: \(many) no iPhone" + extra) }
    if needLogin { return (.error, "Entre na conta Cowboy: \(many) esperando no iPhone" + extra) }
    if DeviceStatus.shared.network == .none || netFails > 0 { return (.offline, "Sem internet: \(many) no iPhone, sobe sozinho quando voltar" + extra) }
    if Self.wifiOnly, DeviceStatus.shared.network == .cell { return (.slow, "Esperando o Wi-Fi: \(many) no iPhone" + extra) }
    let left = wait.reduce(Int64(0)) { $0 + $1.bytes - $1.sent }, v = speed
    if let w = wait.first(where: { $0.phase == .sending }) ?? wait.last, !wait.contains(where: { $0.phase == .sending }), !w.why.isEmpty, w.why != "na fila" { return (.slow, "Esperando: \(w.why)" + extra) }
    guard v > 1000 else { return (.ok, "Subindo \(many)" + extra) }
    return (.ok, String(format: "Subindo %@ · %.0f Mb/s · faltam %@", many, v * 8 / 1e6, Self.short(Double(left) / v)) + extra)
  }
  static func short(_ s: Double) -> String { s < 90 ? "\(max(1, Int(s))) s" : s < 5400 ? "\(Int((s / 60).rounded())) min" : String(format: "%.1f h", s / 3600) }
  /// a gravação de sempre está usando a rede agora (o mestre ProRes espera a vez: em 01/01 um pedaço de 2 MB levou 39 s brigando com ele)
  var working: Bool { sync { workers > 0 && calm == 0 || takes.contains { !$0.flying.isEmpty } } }
  /// pedaços da gravação ao vivo ainda não enviados (o mestre ProRes cede a rede quando > 3)
  var liveBacklog: Int { sync { takes.filter { $0.live }.reduce(0) { $0 + $1.m.produced - ($1.next ?? 0) - $1.held.count } } }
  /// fila inteira pro agente da VPS (contrato: live.queue)
  func queueInfo() -> [String: Any] {
    sync {
      let open = takes.filter { $0.m.done == nil }.map(row)
      let code: [Phase: String] = [.recording: "esperando", .sending: "subindo", .waiting: "esperando", .paused: "pausada", .kept: "guardada", .done: "subindo"]
      return ["takes": open.count, "chunks": open.reduce(0) { $0 + $1.pieces - $1.got }, "bytes": open.reduce(Int64(0)) { $0 + $1.bytes - $1.sent }, "bps": Int(speed * 8),
              "kept": open.filter { $0.phase == .kept }.count,
              "list": open.suffix(30).map { r -> [String: Any] in
                ["cid": r.id, "take": r.take ?? "", "next": r.got, "total": r.pieces, "bytesLeft": r.bytes - r.sent, "state": code[r.phase]!, "why": r.why, "stopped": r.phase != .recording] }]
    }
  }
  /// retrato da fila ao abrir o app (prova do que está no iPhone, sem precisar de print do operador)
  func reportQueue() {
    let (rows, kept, done) = sync { () -> ([String], Int, Int) in
      (takes.filter { $0.m.done == nil }.map { t in "\(t.m.title)|\(t.m.cid.suffix(6))|take=\(t.m.take ?? "-")|fech=\(t.m.closed ? 1 : 0)|prod=\(t.m.produced)|n=\(t.local.count)|min=\(t.local.min().map(String.init) ?? "-")|dead=\(t.m.dead ?? "")" },
       takes.filter { $0.m.dead != nil }.count, takes.filter { $0.m.done != nil }.count)
    }
    Diag.step("stream-fila", ["n": rows.count, "guardadas": kept, "copias": done, "fila": rows.prefix(12).joined(separator: " ; ")])
  }
}

/// CABEÇALHO DO VÍDEO (pedaço 0): formato, tamanho e giro, sem imagem nem som. Um de cada formato fica guardado pra consertar tomada que
/// tenha perdido o seu.
enum TakeHeader {
  static func key(_ body: Data) -> String? {
    guard let s = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["settings"] as? [String: Any],
          let w = s["width"] as? NSNumber, let h = s["height"] as? NSNumber, let c = s["codec"] as? String else { return nil }
    return "\(c)-\(w.intValue)x\(h.intValue)-r\((s["rotation"] as? NSNumber)?.intValue ?? 0)-\(s["color_profile"] as? String ?? "sdr")"
  }
  private static func file(_ k: String, _ root: URL) -> URL { root.deletingLastPathComponent().appendingPathComponent("CowboyCabecalhos").appendingPathComponent(k + ".mp4") }
  static func keep(_ data: Data, body: Data, root: URL) {
    guard data.count < 64 << 10, let k = key(body) else { return }
    let f = file(k, root)
    try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: f, options: .atomic)
  }
  static func candidates(_ body: Data, root: URL) -> [Data] {
    guard let k = key(body) else { return [] }
    return [try? Data(contentsOf: file(k, root)), known[k].flatMap { Data(base64Encoded: $0) }].compactMap { $0 }
  }
  /// 4K em pé, HEVC 10 bits, Apple Log: conferido byte a byte em duas tomadas do aparelho (22/12 e 01/01) — só mudam os carimbos de hora
  static let known = ["hvc1-3840x2160-r90-applelog": "AAAAHGZ0eXBpc281AAAAAWlzb21pc281aGxzZgAAAs9tb292AAAAbG12aGQAAAAA51zPQOdcz0EAALuAAAAAAAABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADAAACM3RyYWsAAABcdGtoZAAAAAHnXM9A51zPQQAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAD//wAAAAAAAAAAAAAAAAAAAAAAAEAAAAAPAAAACHAAAAAAAc9tZGlhAAAAIG1kaGQAAAAA51zPQOdcz0EAAAJYAAAAAFXEAAAAAAAxaGRscgAAAAAAAAAAdmlkZQAAAAAAAAAAAAAAAENvcmUgTWVkaWEgVmlkZW8AAAABdm1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAATZzdGJsAAAA6nN0c2QAAAAAAAAAAQAAANpodmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAADwAIcABIAAAASAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAGP//AAAAcWh2Y0MBAiAAAACwAAAAAACZ8AD8/fr6AAALA6AAAQAYQAEMAf//AiAAAAMAsAAAAwAAAwCZFcCQoQABACRCAQECIAAAAwCwAAADAAADAJmgAeAgAhxNiBXuRZVNQkCCQCCiAAEAB0QBwCy8FMkAAAATY29scm5jbHgACQACAAkAAAAAEHN0dHMAAAAAAAAAAAAAABBzdHNjAAAAAAAAAAAAAAAUc3RzegAAAAAAAAAAAAAAAAAAABBzdGNvAAAAAAAAAAAAAAAobXZleAAAACB0cmV4AAAAAAAAAAEAAAABAAAAAAAAAAAAAAAA"]
}

/// GRAVANDO, o envio não disputa com a câmera (rádio, CPU, memória e calor). Medido 20/11 (0.13.3, 4G, calor crítico): a tomada de 2:28
/// gravou 6.473 de ~8.866 quadros, com os buracos grandes junto dos avisos de memória, enquanto subiam as tomadas antigas e os pedaços
/// ProRes (~190 MB). Gravando, só a tomada ATUAL sobe e só com o aparelho frio; no modo mestre, nada.
enum RecGate {
  private static let lock = NSLock()
  private static var current: String?   // tomada gravando agora ("?" = gravando sem nuvem); nil = parado
  private static var hot = false        // calor ≥ quente ou pressão da câmera ≥ séria
  private static var strict = false     // modo mestre: gravando, nada sobe
  static func begin(_ cid: String?, strict s: Bool = false) {
    lock.lock(); current = cid ?? "?"; strict = s; lock.unlock()
    // 0.16.0: o que já estava subindo (inclusive pelo iOS) para na hora e volta pra fila; antes um pedaço de 190 MB seguia gravação adentro
    DispatchQueue.global(qos: .utility).async { CloudStream.shared.hush(); ProResUploader.shared.hush(); BGUpload.shared.hush() }
  }
  static func end() { lock.lock(); current = nil; lock.unlock(); CloudStream.shared.kick(); ProResUploader.shared.hashPending(); ProResUploader.shared.kick() }
  static func setHot(_ h: Bool) { lock.lock(); hot = h; lock.unlock() }
  static var recording: Bool { lock.lock(); defer { lock.unlock() }; return current != nil }
  /// gravando em modo mestre: nada sobe, nada relê o disco
  static var holdsAll: Bool { lock.lock(); defer { lock.unlock() }; return current != nil && strict }
  static var isHot: Bool { lock.lock(); defer { lock.unlock() }; return hot }
  /// pode subir pedaço da tomada `cid` agora?
  static func allows(stream cid: String) -> Bool { lock.lock(); defer { lock.unlock() }; guard let c = current else { return true }; return !strict && !hot && c == cid }
  /// mestre ProRes: gravando, só pro PC de casa (Wi-Fi) e com o aparelho frio; na rua espera parar
  static func allowsProRes(toPC: Bool) -> Bool { lock.lock(); defer { lock.unlock() }; return current == nil || (!strict && toPC && !hot) }
}

#if targetEnvironment(simulator)
extension CloudStream {   // fotos do CI (ver Demo.swift)
  @MainActor func demo(health h: Health, line l: String, pendingMB p: Double, diskMB d: Double, rows r: [Row] = [], notice n: String = "") { health = h; line = l; pendingMB = p; diskMB = d; rows = r; notice = n }
}
#endif

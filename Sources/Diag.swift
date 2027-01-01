import Foundation
import MetricKit
import UIKit

// DIÁRIO DO APARELHO. 0.16.0: cada passo vai pro disco e sobe em LOTE, com recibo — só sai do iPhone depois que a VPS gravou. Antes cada
// passo era um pedido de internet na hora (gravando também) e, sem rede, sumia. Junto vai o retrato do momento (bateria, calor, espaço,
// fila, som) pro assistente da VPS, que responde com recados pro operador. Gravando é um pedido pequeno a cada 10–30 s; com o iPhone
// quente, só quando algo importante acontece.
enum Diag {
  private static let lock = NSLock()
  private static var steps: [String] = []            // últimos passos, pro relatório de travamento
  private static let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
  private static var crashURL: URL { dir.appendingPathComponent("last_crash.txt") }
  static let version: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") + "(" + (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?") + ")"
  /// retrato do momento (thread principal)
  nonisolated(unsafe) static var live: (() -> [String: Any])?

  /// `send: false` = só na memória, pro relatório de travamento
  static func step(_ name: String, _ extra: [String: Any] = [:], send: Bool = true) {
    let at = Date()
    lock.lock(); steps.append("\(at.timeIntervalSince1970) \(name) \(extra.isEmpty ? "" : String(describing: extra).prefix(400).description)"); if steps.count > 40 { steps.removeFirst(steps.count - 40) }; lock.unlock()
    if send { Diary.shared.add(name, extra, at) }
  }
  // trecho da prévia (PreviewTap) — corpo grande, endpoint próprio; desligado de fábrica
  static func postClip(_ data: Data) {
    var r = URLRequest(url: CowboyCloud.origin.appendingPathComponent("api/rec-diag-clip"))
    r.httpMethod = "POST"; r.httpBody = data; r.setValue("text/plain", forHTTPHeaderField: "Content-Type")
    URLSession.shared.dataTask(with: r).resume()
  }
  static func model() -> String {
    var info = utsname(); uname(&info)
    return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
  }
  static func install() {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // travamento anterior: o motivo entra no diário (que já está no disco) e só então o arquivo sai
    if let text = try? String(contentsOf: crashURL, encoding: .utf8) {
      Diary.shared.add("crash", ["report": String(text.prefix(6000))], Date()); Diary.shared.save()
      try? FileManager.default.removeItem(at: crashURL)
    } else if UserDefaults.standard.bool(forKey: "diarioAberto") {
      // morreu na tela sem exceção nem sinal: o iPhone encerrou (memória, calor) ou o operador fechou arrastando
      let take = UserDefaults.standard.string(forKey: "diarioGravando") ?? ""
      step("fechou-sem-aviso", take.isEmpty ? [:] : ["gravando": take])
    }
    Metrics.shared.start()
    NSSetUncaughtExceptionHandler { e in
      Diag.writeCrash("EXCEÇÃO \(e.name.rawValue): \(e.reason ?? "")\n" + e.callStackSymbols.prefix(25).joined(separator: "\n"))
    }
    for s in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
      signal(s) { sig in
        Diag.writeCrash("SINAL \(sig)\n" + Thread.callStackSymbols.prefix(25).joined(separator: "\n"))
        signal(sig, SIG_DFL); raise(sig)
      }
    }
  }
  static func writeCrash(_ text: String) {
    if let previous = try? String(contentsOf: crashURL, encoding: .utf8), previous.hasPrefix("EXCEÇÃO") {
      try? (previous + "\n--- depois ---\n" + text.prefix(800)).write(to: crashURL, atomically: false, encoding: .utf8); return
    }
    let free = lock.try(), last = steps.joined(separator: "\n"); if free { lock.unlock() }   // travou segurando a trava: lê assim mesmo
    try? (text + "\n--- últimos passos ---\n" + last).write(to: crashURL, atomically: false, encoding: .utf8)
  }
  /// app na tela / fora dela
  static func onScreen(_ on: Bool) { UserDefaults.standard.set(on, forKey: "diarioAberto"); Diary.shared.screen(on) }
}

/// recados do assistente da VPS (bateria acabando, tomada sem som, fila parada...)
final class AgentInbox: ObservableObject, @unchecked Sendable {
  struct Note: Identifiable, Equatable { let id: String; let take: String?; let sev: String; let text: String; let at: Date }
  static let shared = AgentInbox()
  @Published private(set) var notes: [Note] = []
  fileprivate func show(_ n: [Note]) { DispatchQueue.main.async { if n != self.notes { self.notes = n } } }
  /// visto: some daqui e a VPS não manda de novo
  func dismiss(_ id: String) { notes.removeAll { $0.id == id }; Diary.shared.saw([id]) }
}

final class Diary: @unchecked Sendable {
  static let shared = Diary()
  private struct Event { let n: Int; let line: Data }
  private let q = DispatchQueue(label: "cowboy.diario", qos: .utility)
  private let root: URL, file: URL
  private let http: URLSession
  private var pending: [Event] = [], bytes = 0       // sem recibo ainda, em ordem
  private var saved = 0                              // quantos destes já estão no disco
  private var n = 0, stale = 0
  private var on = false, sending = false, fails = 0
  private var every = 20.0, wake = Date.distantFuture
  private var seen: [String] = []
  private var oldServer = Date.distantPast
  private let boot = String(UInt32.random(in: 0 ... .max), radix: 36)
  // estes não esperam o lote: mudam o que o assistente sabe na hora
  private static let urgent: Set<String> = ["record-start", "stop-stream", "stop-file", "session-interrupted", "session-resumed", "tomada-cortada", "volta-a-gravar", "camera-parada", "record-fail",
    "nao-gravou", "writer-error", "microfone-mudou", "memoria-aviso", "parou-sem-espaco", "prores-parou", "prores-sem-espaco", "stream-guardada", "crash", "fechou-sem-aviso", "tomada-na-nuvem"]
  static let dev: String = {
    if let d = UserDefaults.standard.string(forKey: "diarioAparelho") { return d }
    let d = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(12)); UserDefaults.standard.set(d, forKey: "diarioAparelho"); return d
  }()

  private init() {
    root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CowboyDiario")
    file = root.appendingPathComponent("eventos.ndjson")
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = 15; c.timeoutIntervalForResource = 30; c.httpMaximumConnectionsPerHost = 1; c.httpShouldSetCookies = false; c.waitsForConnectivity = false; c.networkServiceType = .background
    http = URLSession(configuration: c, delegate: CowboyNoRedirect(), delegateQueue: nil)
    q.async { self.load() }
    DeviceStatus.shared.watchNetwork { old, new in if old == .none, new != .none { self.q.async { self.fails = 0; self.plan(1) } } }
  }
  private func load() {
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); CloudStream.noBackup(root)
    let acked = UserDefaults.standard.integer(forKey: "diarioRecibo"); n = acked
    guard let d = try? Data(contentsOf: file) else { return }
    for l in d.split(separator: 10) {
      guard let j = (try? JSONSerialization.jsonObject(with: Data(l))) as? [String: Any], let k = j["n"] as? Int else { continue }   // linha cortada pelo desligamento
      n = max(n, k); if k > acked { pending.append(Event(n: k, line: Data(l))); bytes += l.count } else { stale += 1 }
    }
    saved = pending.count
  }

  func add(_ name: String, _ extra: [String: Any], _ at: Date) {
    q.async {
      self.n += 1
      let d = extra.mapValues { String("\($0)".prefix(name == "crash" ? 6000 : 900)) }
      guard let line = try? JSONSerialization.data(withJSONObject: ["n": self.n, "t": Int(at.timeIntervalSince1970 * 1000), "s": name, "d": d] as [String: Any]) else { self.n -= 1; return }
      self.pending.append(Event(n: self.n, line: line)); self.bytes += line.count
      // semanas sem internet: fica o mais novo
      if self.pending.count > 4000 || self.bytes > 2_000_000 { let k = min(500, self.pending.count / 2); self.bytes -= self.pending.prefix(k).reduce(0) { $0 + $1.line.count }; self.pending.removeFirst(k); self.saved = max(0, self.saved - k); self.rewrite() }
      // gravação aberta? (se o app morrer no meio, a próxima abertura conta)
      if name == "record-start" { UserDefaults.standard.set("desde " + ISO8601DateFormatter().string(from: at), forKey: "diarioGravando") }
      else if name == "stop-stream" || name == "stop-file" { UserDefaults.standard.removeObject(forKey: "diarioGravando") }
      self.plan(Self.urgent.contains(name) ? 0.4 : RecGate.recording ? 20 : 4)
    }
  }
  func save() { q.sync { self.flush() } }
  func saw(_ ids: [String]) { q.async { self.seen = (self.seen + ids).suffix(100); self.plan(1) } }
  func screen(_ on: Bool) {
    q.async {
      self.on = on
      if on { self.plan(1) } else { self.flush(); self.wake = .distantFuture; self.send(last: true) }   // saiu da tela: despede com o estado "em segundo plano"
    }
  }

  // ------------------------------------------------------------------ disco
  private func flush() {
    guard saved < pending.count else { return }
    var d = Data(); for e in pending[saved...] { d.append(e.line); d.append(10) }
    if let h = try? FileHandle(forWritingTo: file) { defer { try? h.close() }; guard (try? h.seekToEnd()) != nil, (try? h.write(contentsOf: d)) != nil else { return } }
    else if (try? d.write(to: file)) == nil { return }
    saved = pending.count
  }
  private func rewrite() {
    var d = Data(); for e in pending { d.append(e.line); d.append(10) }
    if (try? d.write(to: file, options: .atomic)) != nil { saved = pending.count; stale = 0 }
  }
  private func confirmed(_ upTo: Int) {
    var k = 0; while k < pending.count, pending[k].n <= upTo { bytes -= pending[k].line.count; k += 1 }
    guard k > 0 else { return }
    UserDefaults.standard.set(pending[k - 1].n, forKey: "diarioRecibo")
    pending.removeFirst(k); saved = max(0, saved - k); stale += k
    if pending.isEmpty { try? Data().write(to: file); stale = 0; saved = 0 } else if stale > 600 { rewrite() }
  }

  // ------------------------------------------------------------------ envio
  /// próximo envio daqui a no máximo `s` segundos (um despertador só)
  private func plan(_ s: Double) {
    let at = Date().addingTimeInterval(s); guard at < wake else { return }
    wake = at
    q.asyncAfter(deadline: .now() + s) { if self.wake <= Date().addingTimeInterval(0.05) { self.wake = .distantFuture; self.send() } }
  }
  private func rest() {   // espera até o próximo retrato
    guard on else { if !pending.isEmpty, fails < 3 { plan(30) }; return }
    if fails > 0 { plan(min(300, 5 * pow(2, Double(min(fails, 6))))); return }
    guard RecGate.recording else { plan(max(5, every)); return }
    let heat = DeviceStatus.heatNow
    plan(heat >= 2 ? 120 : DeviceStatus.shared.network == .cell ? max(30, every) : max(10, every))   // gravando: pouco, e quase nada com o iPhone quente
  }
  private func send(last: Bool = false) {
    flush()
    #if targetEnvironment(simulator)
    if Demo.on && !Demo.scene.hasPrefix("diario") { return }   // fotos de tela no CI: nada de diário de mentira na VPS
    #endif
    guard !sending, DeviceStatus.shared.network != .none else { return }   // sem rede: a volta dela chama
    sending = true
    DispatchQueue.main.async {
      var live = self.onLive(last)
      Task.detached(priority: .utility) {
        let cookie = await CloudStream.shared.cookieProvider?()
        self.q.async {
          if !live.isEmpty { live["queue"] = CloudStream.shared.queueInfo() }
          self.post(live, cookie)
        }
      }
    }
  }
  private func onLive(_ last: Bool) -> [String: Any] {
    var l = Diag.live?() ?? [:]
    if last || UIApplication.shared.applicationState == .background { l["state"] = "background" }
    return l
  }
  private func post(_ live: [String: Any], _ cookie: String?) {
    if Date() < oldServer { postOld(); return }
    var k = 0, size = 0
    while k < pending.count, k < 200, size < 180_000 { size += pending[k].line.count + 1; k += 1 }
    let batch = pending.prefix(k), sawNow = seen
    var head: [String: Any] = ["v": 1, "dev": Self.dev, "boot": boot, "app": Diag.version, "ios": UIDevice.current.systemVersion, "model": Diag.model(), "sent": Int(Date().timeIntervalSince1970 * 1000), "seen": sawNow]
    if !live.isEmpty { head["live"] = live }
    guard JSONSerialization.isValidJSONObject(head), var body = try? JSONSerialization.data(withJSONObject: head) else { sending = false; rest(); return }
    // os eventos já são JSON: entram prontos, sem refazer a conta de cada um
    body.removeLast(); body.append(Data(",\"events\":[".utf8))
    for (i, e) in batch.enumerated() { if i > 0 { body.append(44) }; body.append(e.line) }
    body.append(Data("]}".utf8))
    var r = URLRequest(url: CowboyCloud.origin.appendingPathComponent("api/rec/telemetry"))
    r.httpMethod = "POST"; r.httpBody = body; r.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let cookie, !cookie.isEmpty { r.setValue(cookie, forHTTPHeaderField: "Cookie") }
    http.dataTask(with: r) { data, resp, _ in
      let code = (resp as? HTTPURLResponse)?.statusCode ?? 0, j = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
      self.q.async {
        self.sending = false
        switch code {
        case 200 where j["ok"] as? Bool == true:
          self.fails = 0; self.seen.removeAll { sawNow.contains($0) }
          // o recibo cobre o que a VPS já gravou; o que foi neste pedido costuma vir confirmado no próximo
          if let a = j["ack"] as? Int { self.confirmed(a) }
          if let a = j["agent"] as? [String: Any] {
            if let e = a["every"] as? Double { self.every = max(5, min(120, e)) }
            let gone = Set(self.seen)
            AgentInbox.shared.show(((a["msgs"] as? [[String: Any]]) ?? []).compactMap { m in
              guard let id = m["id"] as? String, let t = m["text"] as? String, !gone.contains(id), !sawNow.contains(id) else { return nil }
              return AgentInbox.Note(id: id, take: m["take"] as? String, sev: m["sev"] as? String ?? "info", text: String(t.prefix(240)), at: Date(timeIntervalSince1970: ((m["t"] as? Double) ?? 0) / 1000))
            })
          }
          if self.pending.count > k { self.plan(2) }
        case 404, 401: self.oldServer = Date().addingTimeInterval(1800); self.plan(1); return   // servidor sem a rota nova
        default: self.fails += 1
        }
        self.rest()
      }
    }.resume()
  }
  /// servidor antigo: um passo por pedido, como até a 0.15.0
  private func postOld() {
    guard let e = pending.first, let j = (try? JSONSerialization.jsonObject(with: e.line)) as? [String: Any], let d = j["d"] as? [String: Any] else { sending = false; if !pending.isEmpty { confirmed(pending[0].n) }; rest(); return }
    var b = d; b["step"] = "ios-" + (j["s"] as? String ?? "?"); b["app"] = "cowboy-rec-ios " + Diag.version; b["ios"] = UIDevice.current.systemVersion; b["model"] = Diag.model()
    var r = URLRequest(url: CowboyCloud.origin.appendingPathComponent("api/rec-diag"))
    r.httpMethod = "POST"; r.httpBody = (try? JSONSerialization.data(withJSONObject: b))?.prefix(7900); r.setValue("text/plain", forHTTPHeaderField: "Content-Type")
    http.dataTask(with: r) { _, resp, _ in
      self.q.async {
        self.sending = false
        if (200..<300).contains((resp as? HTTPURLResponse)?.statusCode ?? 0) { self.fails = 0; self.confirmed(e.n); if !self.pending.isEmpty { self.plan(RecGate.recording ? 5 : 0.3); return } } else { self.fails += 1 }
        self.rest()
      }
    }.resume()
  }
}

/// O que só o iOS sabe: por que o app foi encerrado (memória, calor, demora), travadas de tela e disco escrito. Chega no dia seguinte.
final class Metrics: NSObject, MXMetricManagerSubscriber {
  static let shared = Metrics()
  func start() { MXMetricManager.shared.add(self) }
  func didReceive(_ payloads: [MXMetricPayload]) {
    for p in payloads {
      var d: [String: Any] = ["de": ISO8601DateFormatter().string(from: p.timeStampBegin), "ate": ISO8601DateFormatter().string(from: p.timeStampEnd)]
      if let e = p.applicationExitMetrics {
        let f = e.foregroundExitData, b = e.backgroundExitData
        d["frente_memoria"] = f.cumulativeMemoryResourceLimitExitCount; d["frente_travou"] = f.cumulativeAbnormalExitCount + f.cumulativeBadAccessExitCount + f.cumulativeIllegalInstructionExitCount
        d["frente_demorou"] = f.cumulativeAppWatchdogExitCount; d["frente_normal"] = f.cumulativeNormalAppExitCount
        d["fundo_memoria"] = b.cumulativeMemoryPressureExitCount + b.cumulativeMemoryResourceLimitExitCount; d["fundo_demorou"] = b.cumulativeAppWatchdogExitCount + b.cumulativeBackgroundTaskAssertionTimeoutExitCount
      }
      if let m = p.memoryMetrics { d["memoria_pico_mb"] = Int(m.peakMemoryUsage.converted(to: .megabytes).value) }
      if let c = p.cpuMetrics { d["cpu_s"] = Int(c.cumulativeCPUTime.converted(to: .seconds).value) }
      if let g = p.gpuMetrics { d["gpu_s"] = Int(g.cumulativeGPUTime.converted(to: .seconds).value) }
      if let i = p.diskIOMetrics { d["disco_gb"] = String(format: "%.1f", i.cumulativeLogicalWrites.converted(to: .gigabytes).value) }
      Diag.step("dia-do-app", d)
    }
  }
  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    for p in payloads {
      for c in p.crashDiagnostics ?? [] { Diag.step("ios-travamento", ["motivo": c.terminationReason ?? "", "sinal": c.signal?.intValue ?? -1, "tipo": c.exceptionType?.intValue ?? -1, "app": c.applicationVersion, "pilha": String(decoding: c.callStackTree.jsonRepresentation().prefix(800), as: UTF8.self)]) }
      for h in p.hangDiagnostics ?? [] { Diag.step("ios-tela-presa", ["s": String(format: "%.1f", h.hangDuration.converted(to: .seconds).value), "app": h.applicationVersion]) }
      for c in p.cpuExceptionDiagnostics ?? [] { Diag.step("ios-cpu-demais", ["cpu_s": Int(c.totalCPUTime.converted(to: .seconds).value), "de_s": Int(c.totalSampledTime.converted(to: .seconds).value)]) }
    }
  }
}

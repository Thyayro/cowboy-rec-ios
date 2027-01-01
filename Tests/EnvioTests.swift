import Foundation

// ENVIO (0.16.0): o CloudStream de verdade contra um servidor que falha de propósito (Tests/servidor_falso.py). A regra de ouro em todos
// os casos: o arquivo que chega é igual, byte a byte, ao gravado — e nada sai do iPhone antes de a nuvem confirmar o arquivo inteiro.

// ---- dublês do que só existe no iPhone
enum Diag {
  static let version = "teste"; static let lock = NSLock(); nonisolated(unsafe) static var names: [String] = []
  static let loud = CommandLine.arguments.contains("-v")
  static func step(_ n: String, _ e: [String: Any] = [:], send: Bool = true) { lock.lock(); names.append(n); lock.unlock(); if loud { print("      ·", n, e) } }
}
final class ProResUploader: @unchecked Sendable {
  static let shared = ProResUploader()
  func hashPending() {}; func kick() {}; func hush() {}; func linkTake(streamCid: String, take: String) {}
}
final class DeviceStatus: @unchecked Sendable {
  enum Net: String { case none, wifi, cell }
  static let shared = DeviceStatus()
  var network = Net.wifi, freeBytes: Int64 = 60_000_000_000
  func watchNetwork(_ f: @escaping (Net, Net) -> Void) {}
  func refresh() {}
}
final class CowboyNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest q: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}
/// faz o papel do iOS: sobe o que recebeu e devolve o resultado, como a sessão de 2º plano
final class BGUpload: @unchecked Sendable {
  static let shared = BGUpload()
  private let lock = NSLock(); private var claims = Set<String>()
  weak var phone: CloudStream?; var rang = 0, sent = 0
  var settled: Bool { true }
  func settle(_ d: @escaping @Sendable (Bool) -> Void) { d(false) }
  func takeOver(_ d: @escaping @Sendable () -> Void) { d() }
  func claim(_ k: String) -> Bool { lock.lock(); defer { lock.unlock() }; return claims.insert(k).inserted }
  func release(_ k: String) { lock.lock(); claims.remove(k); lock.unlock() }
  func busy(_ k: String) -> Bool { lock.lock(); defer { lock.unlock() }; return claims.contains(k) }
  func hush() {}
  func fresh() {}
  func bell(cookie: String) { rang += 1 }
  func upload(request r: URLRequest, file: URL, desc: String, low: Bool) {
    guard claim(desc) else { return }
    lock.lock(); sent += 1; lock.unlock()
    Task.detached {
      var code = 0, j: [String: Any] = [:]
      for _ in 0..<30 {
        if let (b, resp) = try? await URLSession.shared.upload(for: r, fromFile: file) { code = (resp as? HTTPURLResponse)?.statusCode ?? 0; j = ((try? JSONSerialization.jsonObject(with: b)) as? [String: Any]) ?? [:] }
        if (200..<300).contains(code) { break }
        try? await Task.sleep(nanoseconds: 20_000_000)
      }
      self.release(desc)
      if desc.hasPrefix("side|") || desc.hasPrefix("stop|") { self.phone?.bgMetaDone(desc: desc, code: code, json: j); return }
      let p = desc.split(separator: "|"); self.phone?.bgDone(cid: String(p[0]), seq: Int(p[1])!, code: code, json: j)
    }
  }
}

// ---- bancada
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "   ok  " : "   FALHOU ", what); if !ok { failures += 1 } }
@discardableResult func ctl(_ path: String, _ body: [String: Any] = [:]) async -> [String: Any] {
  var r = URLRequest(url: CloudStream.origin.appendingPathComponent(path)); r.httpMethod = "POST"
  r.httpBody = try? JSONSerialization.data(withJSONObject: body)
  for _ in 0..<50 {
    if let (d, _) = try? await URLSession.shared.data(for: r), let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] { return j }
    try? await Task.sleep(nanoseconds: 100_000_000)
  }
  return [:]
}
func server(_ cid: String) async -> [String: Any]? {   // a tomada no servidor: a mais nova deste iPhone
  let t = (await ctl("_estado"))["takes"] as? [String: [String: Any]] ?? [:]
  return t.filter { ($0.value["cid"] as? String ?? "").hasPrefix(cid) }.max { $0.key.count != $1.key.count ? $0.key.count < $1.key.count : $0.key < $1.key }?.value
}
let base = FileManager.default.temporaryDirectory.appendingPathComponent("envio-\(UUID().uuidString)")
func folder(_ n: String) -> URL { base.appendingPathComponent(n).appendingPathComponent("CowboyStream") }
func phone(_ root: URL) -> CloudStream {
  let c = CloudStream(root: root); c.cookieProvider = { "ce_sess=teste" }; c.ownerProvider = { "eu" }
  c.opens = { url in (try? Data(contentsOf: url))?.range(of: Data("hvc1".utf8)) != nil }
  BGUpload.shared.phone = c; return c
}
let settings: [String: Any] = ["label": "Traseira", "settings": ["width": 3840, "height": 2160, "codec": "hvc1", "rotation": 90, "color_profile": "applelog"]]
func blob(_ n: Int) -> Data { var d = Data(count: n); d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, n) }; return d }
func record(_ c: CloudStream, _ n: Int, kb: Int = 60, close: Bool = true, title: String = "Tomada") -> (cid: String, data: Data) {
  let cid = c.begin(owner: "eu", title: title, body: settings); var all = Data()
  for i in 0..<n { let d = blob(kb * 1024 + i * 37); all.append(d); c.push(cid, d, durationMs: (i + 1) * 1000, seconds: 1) }
  c.mark(cid, a0: 10.5, v0: 10.0)
  if close { c.close(cid, durationMs: n * 1000) }
  return (cid, all)
}
func until(_ s: Double, _ f: () async -> Bool) async -> Bool {
  let end = Date().addingTimeInterval(s)
  while Date() < end { if await f() { return true }; try? await Task.sleep(nanoseconds: 30_000_000) }
  return await f()
}
func done(_ c: CloudStream, _ cid: String, _ s: Double = 20) async -> Bool { await until(s) { c.list().first { $0.id == cid }?.phase == .done } }
func same(_ cid: String, _ d: Data, _ what: String) async {
  let t = await server(cid)
  check(t?["sha"] as? String == FileHash.sha256(d) && t?["status"] as? String == "done", "\(what): arquivo na nuvem igual ao gravado (\(d.count / 1024) KB)")
}
func kept(_ root: URL, _ cid: String) -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(cid).path)) ?? []).filter { $0.hasSuffix(".m4s") }.count }
/// deixa a tomada como a versão antiga deixou: sem estes pedaços, sem índice, marcada como guardada
func breakTake(_ dir: URL, lose: Range<Int>) {
  let fm = FileManager.default
  for s in lose { try? fm.removeItem(at: dir.appendingPathComponent(String(format: "%06d.m4s", s))) }
  try? fm.removeItem(at: dir.appendingPathComponent("index.txt"))
  let f = dir.appendingPathComponent("take.json")
  var m = (try! JSONSerialization.jsonObject(with: Data(contentsOf: f))) as! [String: Any]
  m["dead"] = "tomada não existe"; m["take"] = "apagada"; m["session"] = "apagada"; try! JSONSerialization.data(withJSONObject: m).write(to: f)
}
func quit(_ c: CloudStream) { c.cookieProvider = { nil }; c.hush() }   // "o app fechou": esta instância não fala mais com ninguém

@main struct EnvioTests {
  static func main() async {
    CloudStream.origin = URL(string: "http://127.0.0.1:\(ProcessInfo.processInfo.environment["PORTA"] ?? "8077")")!
    CloudStream.pace = 0.01
    let only = CommandLine.arguments.dropFirst().filter { $0 != "-v" }
    for (name, run) in all where only.isEmpty || only.contains(where: { name.hasPrefix($0) }) {
      await ctl("_zera"); let t0 = Date(); print("•", name)
      await run(folder(String(name.prefix(2))))
      print(String(format: "     %.1f s", Date().timeIntervalSince(t0)))
    }
    try? FileManager.default.removeItem(at: base)
    print(failures == 0 ? "ENVIO: tudo certo" : "ENVIO: \(failures) falha(s)"); exit(failures == 0 ? 0 : 1)
  }
  static let all: [(String, (URL) async -> Void)] = [
    ("01 normal, com acompanhantes", { root in
      let c = phone(root), cid = c.begin(owner: "eu", title: "Tomada", body: settings); var d = Data()
      c.side(cid, kind: "thumb", data: Data([0xff, 0xd8, 1, 2])); c.side(cid, kind: "cam", data: blob(20_000_000))
      let t0 = Date()
      for i in 0..<12 { let p = blob(200_000 + i); d.append(p); c.push(cid, p, durationMs: (i + 1) * 1000, seconds: 1) }
      let ms = Date().timeIntervalSince(t0) * 1000 / 12
      c.setMeta(cid) { $0.good = true; $0.scene = "3" }
      c.close(cid, durationMs: 12_000, a0: 10.5, v0: 10)
      check(await done(c, cid), "terminou"); await same(cid, d, "normal")
      let t = await server(cid), s = t?["sides"] as? [String: Int] ?? [:]
      check(s["thumb"] == 4 && s["cam"] == 20_000_000, "acompanhantes inteiros (relatório de 20 MB em partes)")
      check((t?["stop"] as? [String: Any])?["bytes"] as? Int == d.count && (t?["meta"] as? [String: Any])?["scene"] as? String == "3", "total de bytes e cena no fim")
      check(kept(root, cid) == 12 && c.localPieces(cid)?.count == 12, "cópia inteira continua no iPhone pra assistir sem internet")
      print(String(format: "     salvar um pedaço no disco: %.1f ms", ms))
      c.setMeta(cid) { $0.note = "depois" }
      check(await until(5) { (await server(cid)?["meta"] as? [String: Any])?["note"] as? String == "depois" }, "anotação feita depois também chega")
    }),
    ("02 rede ruim: 30% dos pedidos falham", { root in
      await ctl("_ctl", ["falha": 0.3]); let c = phone(root), (cid, d) = record(c, 30)
      check(await done(c, cid, 40), "terminou"); await same(cid, d, "rede ruim"); check(kept(root, cid) == 30, "nada saiu do iPhone antes da hora")
    }),
    ("03 filmagem offline, depois a internet volta", { root in
      await ctl("_ctl", ["fora": true]); let c = phone(root), a = record(c, 8), b = record(c, 6, title: "Segunda")
      try? await Task.sleep(nanoseconds: 600_000_000)
      check(kept(root, a.cid) == 8 && kept(root, b.cid) == 6, "as duas tomadas inteiras no iPhone")
      let h0 = (await ctl("_estado"))["hits"] as? Int ?? 0
      check(h0 < 80, "sem martelar a rede (\(h0) tentativas)")
      await ctl("_ctl", ["fora": false]); let da = await done(c, a.cid), db = await done(c, b.cid); check(da && db, "subiram sozinhas")
      await same(a.cid, a.data, "1ª"); await same(b.cid, b.data, "2ª")
    }),
    ("04 o app fecha gravando e abre de novo", { root in
      let c1 = phone(root), (cid, d) = record(c1, 9, close: false)
      try? await Task.sleep(nanoseconds: 60_000_000); quit(c1)
      let c2 = phone(root); c2.resume(owner: "eu")
      check(await done(c2, cid), "terminou"); await same(cid, d, "app fechado")
      check(await until(3) { await MainActor.run { c2.notice.contains("Está salvo") } }, "avisou o operador")
    }),
    ("05 nuvem cheia por um tempo", { root in
      await ctl("_ctl", ["cheio": 5]); let c = phone(root), (cid, d) = record(c, 7)
      check(await done(c, cid), "terminou quando abriu espaço"); await same(cid, d, "cheia")
    }),
    ("06 tomada apagada na nuvem no meio do envio (o caso de 09/12)", { root in
      await ctl("_ctl", ["some": 5]); let c = phone(root), (cid, d) = record(c, 14)
      check(await done(c, cid), "recomeçou e terminou"); await same(cid, d, "apagada"); check(kept(root, cid) == 14, "o pedaço 0 nunca saiu do iPhone")
    }),
    ("07 pedaços estragados no caminho", { root in
      await ctl("_ctl", ["estraga": 4]); let c = phone(root), (cid, d) = record(c, 8)
      check(await done(c, cid), "terminou"); await same(cid, d, "estragados")
    }),
    ("08 a nuvem perde o fim do arquivo depois de receber", { root in
      await ctl("_ctl", ["incompleto": 1]); let c = phone(root), (cid, d) = record(c, 9)
      check(await done(c, cid), "reenviou e terminou"); await same(cid, d, "fim perdido")
    }),
    ("09 servidor antigo (0.15.0)", { root in
      await ctl("_ctl", ["antigo": true, "falha": 0.15]); let c = phone(root), (cid, d) = record(c, 12)
      check(await done(c, cid, 30), "terminou"); await same(cid, d, "servidor antigo")
    }),
    ("10 servidor reiniciando (404 do proxy) não mata a tomada", { root in
      await ctl("_ctl", ["proxy404": 6]); let c = phone(root), (cid, d) = record(c, 6)
      check(await done(c, cid), "terminou"); await same(cid, d, "reinício"); check(!Diag.names.contains("stream-guardada"), "nenhuma foi pra guardadas")
    }),
    ("11 uma tomada que sempre falha não segura as outras", { root in
      let c = phone(root), bad = record(c, 5, title: "ruim"); await ctl("_ctl", ["ruim": String(bad.cid.suffix(8))]); let good = record(c, 8)
      check(await done(c, good.cid), "a boa terminou"); await same(good.cid, good.data, "boa")
      await ctl("_ctl", ["ruim": ""]); check(await done(c, bad.cid), "a ruim terminou quando o servidor sarou"); await same(bad.cid, bad.data, "ruim")
    }),
    ("12 modo mestre: gravando, nada sobe", { root in
      let c = phone(root), old = record(c, 3); _ = await done(c, old.cid)
      let cid = c.begin(owner: "eu", title: "Mestre", body: settings); RecGate.begin(cid, strict: true)
      let h0 = (await ctl("_estado"))["hits"] as? Int ?? 0; var d = Data()
      for i in 0..<10 { let p = blob(50_000); d.append(p); c.push(cid, p, durationMs: (i + 1) * 1000, seconds: 1); try? await Task.sleep(nanoseconds: 30_000_000) }
      let h1 = (await ctl("_estado"))["hits"] as? Int ?? -1
      check(h0 == h1, "zero pedidos durante a gravação (\(h1 - h0))")
      RecGate.end(); c.close(cid, durationMs: 10_000); check(await done(c, cid), "subiu ao parar"); await same(cid, d, "mestre")
    }),
    ("13 conserto da tomada que perdeu o cabeçalho", { root in
      let head = Data(base64Encoded: TakeHeader.known.values.first!)!, c1 = phone(root), cid = c1.begin(owner: "eu", title: "09/12", body: settings); var d = head
      await ctl("_ctl", ["fora": true]); c1.push(cid, head, durationMs: 0)
      for i in 0..<9 { let p = blob(40_000); d.append(p); c1.push(cid, p, durationMs: (i + 1) * 1000, seconds: 1) }
      c1.close(cid, durationMs: 9000); quit(c1); try? await Task.sleep(nanoseconds: 200_000_000)
      // como a 0.14.2 deixou: sem o pedaço 0, sem índice, marcada como guardada
      breakTake(root.appendingPathComponent(cid), lose: 0..<1)
      await ctl("_ctl", ["fora": false]); let c2 = phone(root); UserDefaults.standard.removeObject(forKey: "resgate-teste-\(cid)"); c2.resume(owner: "eu")
      check(await done(c2, cid), "consertada e enviada"); await same(cid, d, "resgate"); c2.freeUp(); try? await Task.sleep(nanoseconds: 200_000_000)
    }),
    ("14 proxy que corta envio demorado", { root in
      CloudStream.smallPart = 100_000; await ctl("_ctl", ["corta": 250_000]); let c = phone(root), (cid, d) = record(c, 6, kb: 700)
      check(await done(c, cid, 30), "terminou em partes"); await same(cid, d, "em partes")
      let n = await server(cid)?["partes"] as? Int ?? 0; check(n >= 40 && n < 60, "sem repetir o que já tinha chegado (\(n) partes pra 43)")
      await ctl("_zera"); await ctl("_ctl", ["corta": 250_000, "falha": 0.2]); let (b, e) = record(c, 4, kb: 700)
      check(await done(c, b, 30), "mesmo com 20% das partes falhando"); await same(b, e, "partes + rede ruim"); CloudStream.smallPart = 1 << 20
    }),
    ("15 buraco no meio (arquivo sumiu do iPhone)", { root in
      await ctl("_ctl", ["fora": true]); let c = phone(root), cid = c.begin(owner: "eu", title: "Tomada", body: settings); var d = Data()
      for i in 0..<8 { let p = blob(30_000 + i); if i != 4 { d.append(p) }; c.push(cid, p, durationMs: (i + 1) * 1000, seconds: 1) }
      try? FileManager.default.removeItem(at: root.appendingPathComponent(cid).appendingPathComponent("000004.m4s"))
      c.close(cid, durationMs: 8000); await ctl("_ctl", ["fora": false]); check(await done(c, cid), "terminou sem ele")
      check(await server(cid)?["sha"] as? String == FileHash.sha256(d), "os outros pedaços no lugar certo")
    }),
    ("16 sair do app: o iOS sobe o resto sozinho", { root in
      await ctl("_ctl", ["fora": true]); let c = phone(root); c.resume(owner: "eu"); let (cid, d) = record(c, 10); c.side(cid, kind: "gcsv", data: blob(5000))
      try? await Task.sleep(nanoseconds: 200_000_000); await ctl("_ctl", ["fora": false]); c.enterBackground()
      check(await until(10) { await server(cid)?["status"] as? String == "done" }, "a nuvem fechou a tomada com o app fora da tela"); await same(cid, d, "2º plano")
      check(await done(c, cid, 5), "o iPhone já sabe"); c.leaveBackground()
    }),
    ("17 sair do app sem internet: campainha", { root in
      await ctl("_ctl", ["fora": true]); let c = phone(root); c.resume(owner: "eu"); let (cid, d) = record(c, 5), r0 = BGUpload.shared.rang
      c.enterBackground(); check(await until(8) { BGUpload.shared.rang > r0 }, "deixou a campainha com o iOS")
      await ctl("_ctl", ["fora": false]); await c.relay(); check(await until(10) { await server(cid)?["status"] as? String == "done" }, "subiu quando a internet voltou, sem abrir o app"); await same(cid, d, "campainha")
    }),
    ("18 iPhone enchendo: só sai o que a nuvem confirmou", { root in
      let c = phone(root), a = record(c, 6); _ = await done(c, a.cid); await ctl("_ctl", ["fora": true]); let b = record(c, 6)
      c.relieve(); check(kept(root, a.cid) == 0 && kept(root, b.cid) == 6, "saiu a cópia confirmada; a pendente ficou inteira")
      await ctl("_ctl", ["fora": false]); check(await done(c, b.cid), "a pendente subiu"); await same(b.cid, b.data, "pendente")
    }),
    ("19 login vencido", { root in
      await ctl("_ctl", ["login": false]); let c = phone(root), (cid, d) = record(c, 5); try? await Task.sleep(nanoseconds: 300_000_000)
      check(c.list().first { $0.id == cid }?.why == "esperando o login", "a fila diz o motivo"); await ctl("_ctl", ["login": true]); c.resume(owner: "eu")
      check(await done(c, cid), "subiu depois do login"); await same(cid, d, "login")
    }),
    ("20 vários ao mesmo tempo", { root in
      await ctl("_ctl", ["demora": 0.04]); let c = phone(root), (cid, d) = record(c, 40, kb: 300); check(await done(c, cid, 30), "terminou"); await same(cid, d, "paralelo")
      let p = (await ctl("_estado"))["pico"] as? Int ?? 0; check(p >= 3 && p <= 5, "pico de \(p) envios juntos (até a 0.15.0 era 1)")
    }),
    ("21 pausar, e apagar à mão", { root in
      await ctl("_ctl", ["fora": true]); let c = phone(root), a = record(c, 4), b = record(c, 4); c.setPaused(a.cid, true); await ctl("_ctl", ["fora": false])
      check(await done(c, b.cid), "a outra subiu"); check(c.list().first { $0.id == a.cid }?.phase == .paused, "a pausada esperou"); try? await Task.sleep(nanoseconds: 900_000_000); check(c.line.contains("pausada") && !c.line.contains("Subindo"), "a linha diz que está pausada, não subindo (\(c.line))"); c.setPaused(a.cid, false); check(await done(c, a.cid), "voltou e terminou"); await same(a.cid, a.data, "pausada")
      c.discard(a.cid); check(await until(3) { kept(root, a.cid) == 0 }, "apagada só quando mandou")
    }),
    ("22 tomada guardada nunca solta pedaço, nem com o iPhone cheio", { root in
      await ctl("_ctl", ["sempre": 4]); let c = phone(root), (cid, d) = record(c, 9)
      check(await until(15) { c.list().first { $0.id == cid }?.phase == .kept }, "a nuvem apagou 5 vezes: guardada no iPhone")
      c.relieve(); c.freeUp(); try? await Task.sleep(nanoseconds: 200_000_000); check(kept(root, cid) == 9, "os 9 pedaços continuam aqui (\(kept(root, cid)))")
      await ctl("_ctl", ["sempre": -1]); c.retry(cid, owner: "eu"); check(await done(c, cid), "Reenviar terminou"); await same(cid, d, "guardada")
    }),
    ("23 anotação feita enquanto a tomada fecha na nuvem", { root in
      await ctl("_ctl", ["lento": 0.7]); let c = phone(root), (cid, d) = record(c, 4)
      check(await until(5) { await server(cid)?["next"] as? Int == 4 }, "todos os pedaços lá"); try? await Task.sleep(nanoseconds: 250_000_000)
      c.setMeta(cid) { $0.note = "no meio" }; check(await done(c, cid), "terminou"); await same(cid, d, "anotação")
      check(await until(5) { (await server(cid)?["meta"] as? [String: Any])?["note"] as? String == "no meio" }, "a anotação chegou")
    }),
    ("24 conserto de tomada que perdeu vários pedaços do começo", { root in
      let head = Data(base64Encoded: TakeHeader.known.values.first!)!, c1 = phone(root), cid = c1.begin(owner: "eu", title: "antiga", body: settings); var d = head
      await ctl("_ctl", ["fora": true]); c1.push(cid, head, durationMs: 0)
      for i in 0..<9 { let p = blob(40_000 + i); if i >= 3 { d.append(p) }; c1.push(cid, p, durationMs: (i + 1) * 1000, seconds: 1) }
      c1.close(cid, durationMs: 9000); quit(c1); try? await Task.sleep(nanoseconds: 200_000_000); breakTake(root.appendingPathComponent(cid), lose: 0..<4)
      await ctl("_ctl", ["fora": false]); let c2 = phone(root); c2.resume(owner: "eu"); try? await Task.sleep(nanoseconds: 300_000_000)
      check(c2.list().first { $0.id == cid }?.phase == .kept, "sozinha não mexe: espera o Reenviar"); c2.retry(cid, owner: "eu")
      check(await done(c2, cid), "enviada"); await same(cid, d, "o que restou, no lugar certo"); check(kept(root, cid) == 7, "a cópia do iPhone ficou")
    }),
    ("25 relógio do iPhone mexido não trava a fila", { root in
      CloudStream.pace = 1; await ctl("_ctl", ["cheio": 99]); let c = phone(root), (cid, d) = record(c, 4)
      check(await until(5) { c.list().first { $0.id == cid }?.why.contains("espaço") == true }, "esperando 1 minuto por espaço na nuvem")
      await ctl("_ctl", ["cheio": 0]); NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil); check(await done(c, cid, 8), "a mudança de hora solta a espera"); CloudStream.pace = 0.01; await same(cid, d, "relógio")
    }),
    ("26 apagada na nuvem com o app fora da tela", { root in
      await ctl("_ctl", ["fora": true]); let c = phone(root); c.resume(owner: "eu"); let (cid, d) = record(c, 8)
      try? await Task.sleep(nanoseconds: 200_000_000); await ctl("_ctl", ["fora": false, "some": 3]); c.enterBackground(); var ok = false
      for _ in 0..<6 where !ok { try? await Task.sleep(nanoseconds: 900_000_000); await c.relay(); ok = await until(2) { await server(cid)?["status"] as? String == "done" } }
      check(ok, "o app acordado pelo iOS recomeçou e terminou"); await same(cid, d, "2º plano, apagada"); c.leaveBackground()
    }),
  ]
}

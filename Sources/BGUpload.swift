import Foundation
import UIKit

// ENVIO COM O APP FORA DA TELA (0.13.2, 18/11): ao sair do app, cada pedaço vira uma tarefa de upload do sistema (URLSession em 2º plano):
// o iOS sobe sozinho, com o iPhone bloqueado e até com o app fechado. O servidor aceita pedaço fora de ordem e emenda na vez.
//
// 0.16.0:
//  - UM DONO POR PEDAÇO (claims): o app na tela e o iOS mandavam o mesmo pedaço ao mesmo tempo (visto em 01/01: o pedaço 0 subiu 2× e o
//    mestre de ~190 MB começou por dois caminhos no mesmo segundo). Agora quem pega o pedaço avisa, e o outro pula.
//  - De volta à tela, o que o iOS já está mandando continua com ele; o que só esperava a vez volta pro app, que sobe bem mais rápido.
//  - CAMPAINHA: saiu do app sem internet = um pedido mínimo fica com o iOS, que espera a rede voltar e acorda o app pra entregar a fila.
final class BGUpload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  static let shared = BGUpload()
  static let identifier = "com.cowboy.rec.envio-2o-plano"
  private let lock = NSLock()
  private var bodies: [Int: Data] = [:]
  private var claims: [String: Int] = [:]   // de quem é cada pedaço: -1 = o app, na tela; senão, o número da tarefa no iOS
  private var seen: [Int: Int64] = [:]      // bytes de cada tarefa na última olhada
  private var ready = false, watching = false
  private var idle = 0                      // levas (ou campainhas) seguidas sem nenhum pedaço aceito
  var finishEvents: (() -> Void)?

  lazy var session: URLSession = {
    let c = URLSessionConfiguration.background(withIdentifier: Self.identifier)
    c.isDiscretionary = false
    c.sessionSendsLaunchEvents = true
    c.allowsCellularAccess = true; c.allowsExpensiveNetworkAccess = true; c.allowsConstrainedNetworkAccess = true
    c.httpShouldSetCookies = false
    c.timeoutIntervalForResource = 7 * 24 * 3600
    c.httpMaximumConnectionsPerHost = 4
    return URLSession(configuration: c, delegate: self, delegateQueue: nil)
  }()
  func wake() { _ = session }

  // ---- de quem é o pedaço
  /// "prores|cid|seq|sha|destino" → o pedaço; o resto ("cid|seq", "side|cid|tipo", "stop|cid", "parte|cid|seq|inicio") é a própria descrição
  static func key(_ desc: String) -> String { desc.hasPrefix("prores|") ? desc.split(separator: "|").prefix(3).joined(separator: "|") : desc }
  /// o app, na tela, quer mandar este pedaço. false = já tem dono
  func claim(_ key: String) -> Bool { lock.lock(); defer { lock.unlock() }; if claims[key] != nil { return false }; claims[key] = -1; return true }
  func release(_ key: String) { lock.lock(); if claims[key] == -1 { claims[key] = nil }; lock.unlock() }
  func busy(_ key: String) -> Bool { lock.lock(); defer { lock.unlock() }; return claims[key] != nil }
  /// alguma tarefa do iOS cuja descrição começa assim?
  func busy(prefix p: String) -> Bool { lock.lock(); defer { lock.unlock() }; return claims.keys.contains { $0.hasPrefix(p) } }
  /// já sabe o que o iOS está subindo? Antes disso o app não manda nada (o mesmo pedaço ia duas vezes)
  var settled: Bool { lock.lock(); defer { lock.unlock() }; return ready }

  /// abertura do app. `hidden` = o iOS abriu o app escondido, só pra entregar resultados: aí tudo continua com ele
  func settle(_ done: @escaping @Sendable (_ hidden: Bool) -> Void) {
    DispatchQueue.main.async {
      let hidden = UIApplication.shared.applicationState == .background
      self.sort(keepAll: hidden) { done(hidden) }
    }
  }
  func takeOver(_ done: @escaping @Sendable () -> Void) { sort(keepAll: false, done) }
  private func sort(keepAll: Bool, _ done: @escaping @Sendable () -> Void) {
    session.getAllTasks { tasks in
      var mine: [String: Int] = [:], now: [Int: Int64] = [:]
      self.lock.lock(); let before = self.seen; self.lock.unlock()
      for t in tasks where t.state == .running || t.state == .suspended {
        guard let raw = t.taskDescription else { t.cancel(); continue }
        let sent = t.countOfBytesSent
        // andando de verdade desde a última olhada? fica com o iOS
        if keepAll || sent > before[t.taskIdentifier] ?? 0 { mine[Self.key(Self.unpack(raw).desc)] = t.taskIdentifier; now[t.taskIdentifier] = sent } else { t.cancel() }
      }
      self.lock.lock()
      self.claims = self.claims.filter { $0.value < 0 }.merging(mine) { a, _ in a }
      self.seen = keepAll ? [:] : now; self.ready = true
      let again = !keepAll && !mine.isEmpty && !self.watching
      if again { self.watching = true }
      self.lock.unlock()
      done(); ProResUploader.shared.kick()
      // o que ficou com o iOS é olhado de novo: parou de andar, volta pro app
      if again {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) {
          self.lock.lock(); self.watching = false; self.lock.unlock()
          if CloudStream.shared.onScreen { self.sort(keepAll: false) { CloudStream.shared.kick() } }
        }
      }
    }
  }
  /// começou a gravar: rádio, memória e calor são da câmera. O que estava subindo volta pra fila inteiro
  func hush() { session.getAllTasks { $0.forEach { $0.cancel() } } }

  // ---- entrega ao iOS
  func upload(request r: URLRequest, file: URL, desc: String, low: Bool) {
    start(r, file, desc, tries: 0, priority: low ? URLSessionTask.lowPriority : URLSessionTask.highPriority, wait: 0)   // a gravação de sempre passa na frente do mestre
  }
  @discardableResult private func start(_ r: URLRequest, _ file: URL, _ desc: String, tries: Int, priority: Float, wait: Double) -> Bool {
    guard FileManager.default.fileExists(atPath: file.path) else { return false }   // sem o arquivo, uploadTask derruba o app
    let task = session.uploadTask(with: r, fromFile: file)
    task.taskDescription = Self.pack(desc, file: file, tries: tries)
    task.priority = priority
    if wait > 0 { task.earliestBeginDate = Date().addingTimeInterval(wait) }
    lock.lock()
    let taken = claims[Self.key(desc)] == -1 || (tries == 0 && claims[Self.key(desc)] != nil)
    if !taken { claims[Self.key(desc)] = task.taskIdentifier }
    lock.unlock()
    if taken { task.cancel(); return false }
    task.resume()
    return true
  }
  /// saiu do app agora
  func fresh() { lock.lock(); idle = 0; lock.unlock() }
  /// nada entra (login vencido, tomada apagada lá, servidor fora)? Insistir na hora seria mandar tudo de novo sem parar, gastando bateria e
  /// plano de dados: depois de 2 tentativas seguidas a campainha espera 30 s, 1 min, 2… até 1 h. Um pedaço aceito zera.
  private var patience: Double { lock.lock(); defer { lock.unlock() }; return idle <= 2 ? 0 : min(3600, 30 * pow(2, Double(min(idle - 3, 7)))) }
  func bell(cookie: String) {
    guard !busy("sino") else { return }
    let f = FileManager.default.temporaryDirectory.appendingPathComponent("sino.json")
    guard (try? Data("{\"step\":\"ios-rede-voltou\"}".utf8).write(to: f)) != nil else { return }
    var r = URLRequest(url: URL(string: "/api/rec-diag", relativeTo: CloudStream.origin)!.absoluteURL)
    r.httpMethod = "POST"; r.setValue("text/plain", forHTTPHeaderField: "Content-Type")
    r.allowsCellularAccess = !CloudStream.wifiOnly
    start(r, f, "sino", tries: 0, priority: URLSessionTask.highPriority, wait: patience)
  }

  // 0.14.3 (10/12): a descrição leva também o arquivo e a tentativa ("cid|seq\tcaminho\tn"), pra o pedaço que FALHOU
  // voltar pra fila do iOS sozinho. Até a 0.14.2 falha em 2º plano era descartada: em 09/12 207 pedaços da contemplação
  // abortaram às 17:40–17:41 e ficaram no iPhone até o app ser aberto de novo (00:21).
  static func pack(_ desc: String, file: URL, tries: Int) -> String { "\(desc)\t\(file.path)\t\(tries)" }
  static func unpack(_ raw: String) -> (desc: String, file: URL?, tries: Int) {
    let p = raw.components(separatedBy: "\t")
    return (p[0], p.count > 1 ? URL(fileURLWithPath: p[1]) : nil, p.count > 2 ? Int(p[2]) ?? 0 : 0)
  }
  static let maxTries = 30

  /// falha passageira (rede caiu, 4G trocou de antena, servidor/proxy 5xx, 429, pedaço estragado no caminho) → mesma requisição, mesmo
  /// arquivo, com espera crescente (15 s, 30 s… até 10 min). Cancelamento NÃO volta: é o app voltando pra tela ou começando a gravar, ou o
  /// usuário fechando o app no seletor (o iOS cancela tudo por regra; a abertura seguinte sobe o que faltou).
  private func retryIfTransient(_ task: URLSessionTask, error: Error?, code: Int) -> Bool {
    if let e = error as? URLError, e.code == .cancelled { return false }
    guard let raw = task.taskDescription, let req = task.originalRequest else { return false }
    let u = Self.unpack(raw), passing = error != nil || code == 0 || code == 408 || code == 429 || (500..<600).contains(code) || (code == 422 && u.tries < 3)
    guard passing, let file = u.file, u.tries < Self.maxTries else { return false }
    guard start(req, file, u.desc, tries: u.tries + 1, priority: task.priority, wait: min(600, 15 * pow(2, Double(min(u.tries, 6))))) else { return false }
    if u.tries == 0 || u.tries % 5 == 4 { Diag.step("envio-2o-plano-repete", ["desc": u.desc, "tentativa": u.tries + 1, "codigo": code, "erro": error.map { "\($0.localizedDescription)" } ?? ""]) }
    return true
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    lock.lock(); bodies[dataTask.taskIdentifier, default: Data()].append(data); lock.unlock()
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let id = task.taskIdentifier
    lock.lock(); let body = bodies.removeValue(forKey: id); seen[id] = nil; lock.unlock()
    guard let raw = task.taskDescription else { return }
    let desc = Self.unpack(raw).desc, code = error == nil ? (task.response as? HTTPURLResponse)?.statusCode ?? 0 : 0
    // na tela, quem repete é o app (na hora); fora dela, o iOS
    if !(200..<300).contains(code), !CloudStream.shared.onScreen, retryIfTransient(task, error: error, code: code) { return }
    lock.lock(); if claims[Self.key(desc)] == id { claims[Self.key(desc)] = nil }; lock.unlock()
    let json = body.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
    if desc == "sino" { if (200..<300).contains(code) { lock.lock(); idle += 1; lock.unlock(); Self.relay {} }; return }
    if (200..<300).contains(code), !desc.hasPrefix("side|"), !desc.hasPrefix("stop|") { lock.lock(); idle = 0; lock.unlock() }
    if desc.hasPrefix("prores|") || desc.hasPrefix("parte|") { ProResUploader.shared.bgDone(desc: desc, code: code, json: json); return }
    if desc.hasPrefix("side|") || desc.hasPrefix("stop|") { CloudStream.shared.bgMetaDone(desc: desc, code: code, json: json); return }
    let parts = desc.split(separator: "|")
    guard parts.count == 2, let seq = Int(parts[1]) else { return }
    CloudStream.shared.bgDone(cid: String(parts[0]), seq: seq, code: code, json: json)
  }
  /// o iOS acordou o app escondido: aproveita os segundos que ele dá pra entregar o que ainda falta (inclusive a próxima leva do mestre)
  private static func relay(_ done: @escaping @Sendable () -> Void) {
    Task.detached(priority: .userInitiated) {
      // app na tela (mesmo com a fila ainda carregando): quem sobe é ele. Ligar o modo de 2º plano aqui deixava a fila da tela parada
      guard await MainActor.run(body: { UIApplication.shared.applicationState == .background }) else { CloudStream.shared.kick(); ProResUploader.shared.kick(); done(); return }
      let work = Task { await CloudStream.shared.relay(); await ProResUploader.shared.relay() }
      let limit = Task { try? await Task.sleep(nanoseconds: 20_000_000_000); work.cancel() }
      await work.value; limit.cancel(); done()
    }
  }
  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    let done: @Sendable () -> Void = { DispatchQueue.main.async { self.finishEvents?(); self.finishEvents = nil } }
    lock.lock(); idle += 1; let n = idle; lock.unlock()
    // a leva terminou e nada entrou, de novo: a campainha chama mais tarde
    if n > 3 { bell(cookie: ""); done(); return }
    Self.relay(done)
  }
}

final class CowboyAppDelegate: NSObject, UIApplicationDelegate {
  func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    // aqui, e não na tela: quando o iOS abre o app escondido a tela pode nem existir, e o envio precisa da conta do mesmo jeito
    CloudStream.shared.cookieProvider = { await CowboyCloud.shared.cookieNow() }
    CloudStream.shared.ownerProvider = { await MainActor.run { CowboyCloud.shared.owner } }
    CloudStream.shared.opens = { await TakeOpener.opens($0) }   // tomada resgatada só sobe se o vídeo abrir de verdade
    ProResUploader.shared.cookieProvider = { await CowboyCloud.shared.cookieNow() }
    DeviceStatus.shared.start()
    BGUpload.shared.wake()   // recria a sessão de 2º plano: resultados que chegaram com o app fechado são entregues aqui
    return true
  }
  func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
    guard identifier == BGUpload.identifier else { completionHandler(); return }
    BGUpload.shared.finishEvents = completionHandler
    BGUpload.shared.wake()
  }
}

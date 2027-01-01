import Foundation
import Network

/// ASSISTIR SEM INTERNET (0.16.0): a tomada já está no iPhone em pedaços de ~1 s (cabeçalho + moof/mdat), que é exatamente o que o HLS pede.
/// Este servidorzinho entrega a lista e os pedaços pro tocador do próprio app, sem juntar nem copiar arquivo. Só atende 127.0.0.1 (ninguém
/// da rede chega nele), numa porta sorteada e com código aleatório no caminho. Vive só enquanto o tocador está aberto.
final class PieceServer: @unchecked Sendable {
  struct Item { let url: URL; let seconds: Double }
  private let items: [Item]
  private let code = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
  private let queue = DispatchQueue(label: "cowboy.pecas", qos: .userInitiated)
  private let list: Data
  // tudo daqui pra baixo só na fila própria
  private var listener: NWListener?
  private var links: [ObjectIdentifier: NWConnection] = [:]
  private var waiting: CheckedContinuation<URL?, Never>?
  private var closed = false, tries = 0
  private static let slice = 256 << 10

  /// `pieces[0]` = cabeçalho (init); os outros, em ordem
  init(_ pieces: [(url: URL, seconds: Double)]) {
    // pedaço sem imagem (a pontinha de som do fim) conta quase nada; sem duração em NENHUM pedaço, vale 1 s cada
    let known = pieces.dropFirst().contains { $0.seconds > 0.001 && $0.seconds.isFinite }
    items = pieces.map { Item(url: $0.url, seconds: $0.seconds > 0.001 && $0.seconds.isFinite ? $0.seconds : known ? 0.05 : 1) }
    list = Data(PieceServer.playlist(items).utf8)
  }
  var seconds: Double { items.dropFirst().reduce(0) { $0 + $1.seconds } }
  private static func number(_ i: Item) -> Int? { Int(i.url.deletingPathExtension().lastPathComponent) }

  static func playlist(_ items: [Item]) -> String {
    let body = items.dropFirst()
    let longest: Double = body.map { $0.seconds }.max() ?? 1
    var out: [String] = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(max(1, Int(longest.rounded(.up))))", "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-MAP:URI=\"p0.mp4\""]
    var last: Int?
    for (k, i) in items.enumerated() where k > 0 {
      let n = number(i)
      // pedaço que já se sabia perdido: avisa o salto no relógio, senão o tocador para ali
      if let n, let last, n != last + 1 { out.append("#EXT-X-DISCONTINUITY") }
      last = n
      out.append(String(format: "#EXTINF:%.5f,", locale: Locale(identifier: "en_US_POSIX"), i.seconds))
      out.append("p\(k).m4s")
    }
    out.append("#EXT-X-ENDLIST")
    return out.joined(separator: "\n") + "\n"
  }

  /// liga e devolve o endereço da lista (nil = o iPhone não deixou abrir porta nenhuma)
  func start() async -> URL? {
    guard items.count > 1 else { return nil }
    return await withCheckedContinuation { c in queue.async { self.waiting = c; self.open() } }
  }
  func stop() {
    queue.async {
      self.closed = true; self.listener?.cancel(); self.listener = nil
      for c in self.links.values { c.cancel() }
      self.links = [:]; self.answer(nil)
    }
  }
  private func answer(_ u: URL?) { let w = waiting; waiting = nil; w?.resume(returning: u) }

  private func open() {
    guard !closed, tries < 12, let port = NWEndpoint.Port(rawValue: UInt16.random(in: 49_200...64_900)) else { answer(nil); return }
    tries += 1
    let p = NWParameters.tcp
    p.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
    guard let l = try? NWListener(using: p) else { open(); return }
    listener = l
    l.newConnectionHandler = { [weak self] c in self?.accept(c) }
    l.stateUpdateHandler = { [weak self, weak l] s in
      guard let self, let l, self.listener === l else { return }
      switch s {
      case .ready: self.answer(URL(string: "http://127.0.0.1:\(port.rawValue)/\(self.code)/tomada.m3u8"))
      case .failed, .waiting:   // porta ocupada: tenta outra
        self.listener = nil; l.cancel()
        if self.waiting != nil { self.open() }
      default: break
      }
    }
    l.start(queue: queue)
  }

  private func accept(_ c: NWConnection) {
    guard !closed else { c.cancel(); return }
    let id = ObjectIdentifier(c)
    links[id] = c
    c.stateUpdateHandler = { [weak self, weak c] s in
      switch s {
      case .failed: c?.cancel(); self?.links[id] = nil
      case .cancelled: self?.links[id] = nil
      default: break
      }
    }
    c.start(queue: queue)
    read(c, Data())
  }
  private func read(_ c: NWConnection, _ got: Data) {
    if let end = got.range(of: Data("\r\n\r\n".utf8)) {
      let head = String(decoding: got[got.startIndex..<end.lowerBound], as: UTF8.self), rest = Data(got[end.upperBound...])
      serve(c, head) { [weak self] in self?.read(c, rest) }
      return
    }
    guard got.count < 32_768 else { c.cancel(); return }
    c.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, error in
      guard let self, error == nil, let data, !data.isEmpty else { c.cancel(); return }
      self.read(c, got + data)
    }
  }

  private func serve(_ c: NWConnection, _ head: String, then: @escaping () -> Void) {
    let lines = head.components(separatedBy: "\r\n"), first = (lines.first ?? "").split(separator: " ")
    guard first.count >= 2 else { c.cancel(); return }
    let method = String(first[0]), path = String(first[1].split(separator: "?").first ?? "")
    guard method == "GET" || method == "HEAD" else { reply(c, "405 Method Not Allowed", [], nil, then); return }
    let bits = path.split(separator: "/").map(String.init)
    guard bits.count == 2, bits[0] == code else { reply(c, "404 Not Found", [], nil, then); return }
    var range: String?
    for l in lines.dropFirst() where l.lowercased().hasPrefix("range:") { range = String(l.dropFirst(6)).trimmingCharacters(in: .whitespaces).lowercased() }
    if bits[1] == "tomada.m3u8" { send(c, method, type: "application/vnd.apple.mpegurl", size: Int64(list.count), range: range, file: nil, then); return }
    let name = bits[1].split(separator: ".").first.map(String.init) ?? ""
    guard name.hasPrefix("p"), let n = Int(name.dropFirst()), items.indices.contains(n) else { reply(c, "404 Not Found", [], nil, then); return }
    guard let h = try? FileHandle(forReadingFrom: items[n].url), let end = try? h.seekToEnd() else { reply(c, "404 Not Found", [], nil, then); return }
    send(c, method, type: "video/mp4", size: Int64(end), range: range, file: h, then)
  }

  /// começo e fim pedidos ("bytes=a-b", "bytes=a-", "bytes=-n"); nil = pedido sem sentido
  static func window(_ range: String?, _ size: Int64) -> (from: Int64, to: Int64, part: Bool)? {
    guard let range, range.hasPrefix("bytes="), !range.contains(",") else { return (0, size - 1, false) }
    let p = range.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    guard p.count == 2 else { return (0, size - 1, false) }
    if p[0].isEmpty {
      guard let n = Int64(p[1]), n > 0, size > 0 else { return nil }
      return (max(0, size - n), size - 1, true)
    }
    guard let a = Int64(p[0]), a >= 0, a < size else { return nil }
    let b = Int64(p[1]) ?? size - 1
    guard b >= a else { return nil }
    return (a, min(b, size - 1), true)
  }

  private func send(_ c: NWConnection, _ method: String, type: String, size: Int64, range: String?, file: FileHandle?, _ then: @escaping () -> Void) {
    guard let w = Self.window(range, size) else {
      try? file?.close(); reply(c, "416 Range Not Satisfiable", ["Content-Range: bytes */\(size)"], nil, then); return
    }
    let count = w.to - w.from + 1
    var extra = ["Content-Type: \(type)", "Accept-Ranges: bytes", "Cache-Control: no-store"]
    if w.part { extra.append("Content-Range: bytes \(w.from)-\(w.to)/\(size)") }
    let status = w.part ? "206 Partial Content" : "200 OK"
    guard let file else {
      let body = list.subdata(in: Int(w.from)..<Int(w.to + 1))
      reply(c, status, extra, body, then, onlyHead: method == "HEAD"); return
    }
    guard method == "GET", count > 0, (try? file.seek(toOffset: UInt64(w.from))) != nil else {
      try? file.close(); header(c, status, extra, count) { then() }; return
    }
    header(c, status, extra, count) { [weak self] in self?.pump(c, file, count, then) }
  }
  /// uma fatia por vez: a próxima só é lida depois que a anterior saiu (um pedaço de 4K tem uns 12 MB)
  private func pump(_ c: NWConnection, _ h: FileHandle, _ left: Int64, _ then: @escaping () -> Void) {
    guard left > 0 else { try? h.close(); then(); return }
    let want = Int(min(left, Int64(Self.slice)))
    guard !closed, let d = try? h.read(upToCount: want), !d.isEmpty else { try? h.close(); c.cancel(); return }
    c.send(content: d, completion: .contentProcessed { [weak self] error in
      guard let self, error == nil else { try? h.close(); c.cancel(); return }
      self.pump(c, h, left - Int64(d.count), then)
    })
  }
  private func reply(_ c: NWConnection, _ status: String, _ extra: [String], _ body: Data?, _ then: @escaping () -> Void, onlyHead: Bool = false) {
    let b = body ?? Data()
    header(c, status, extra, Int64(b.count)) {
      guard !onlyHead, !b.isEmpty else { then(); return }
      c.send(content: b, completion: .contentProcessed { error in if error == nil { then() } else { c.cancel() } })
    }
  }
  private func header(_ c: NWConnection, _ status: String, _ extra: [String], _ length: Int64, _ then: @escaping () -> Void) {
    let text = (["HTTP/1.1 \(status)", "Content-Length: \(length)", "Connection: keep-alive"] + extra).joined(separator: "\r\n") + "\r\n\r\n"
    c.send(content: Data(text.utf8), completion: .contentProcessed { error in if error == nil { then() } else { c.cancel() } })
  }
}

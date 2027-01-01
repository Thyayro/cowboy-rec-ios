import Foundation

/// PEDAÇO GRANDE EM PARTES (0.16.0). O proxy da VPS derruba todo pedido que passa de 60 s. Medido no registro dele em 01/01: um único
/// pedaço do mestre ProRes (~190 MB) levou 49 min e 22 tentativas pra subir, cada uma começando do zero (4G, bateria e calor jogados fora).
/// Em partes, o que chegou fica guardado lá e só o que faltou vai de novo; cada parte e o pedaço inteiro têm impressão digital conferida.
enum PartUpload {
  static let size = 4 << 20
  /// `width` partes ao mesmo tempo. Devolve a resposta que confirmou o pedaço inteiro ("done") ou a primeira recusa.
  static func send(_ file: URL, bytes: Int, part: Int = size, width: Int, http: URLSession,
                   request: @escaping @Sendable (_ off: Int) -> URLRequest, onPart: (@Sendable (_ bytes: Int) -> Void)? = nil) async throws -> (code: Int, json: [String: Any]) {
    let h = try FileHandle(forReadingFrom: file), disk = NSLock()
    defer { try? h.close() }
    @Sendable func read(_ off: Int) throws -> Data {
      disk.lock(); defer { disk.unlock() }
      try h.seek(toOffset: UInt64(off))
      return try h.read(upToCount: min(part, bytes - off)) ?? Data()
    }
    @Sendable func put(_ off: Int) async throws -> Reply {
      var last = Reply(code: 0, json: [:])
      for _ in 0..<3 {
        let d = try read(off)
        var r = request(off); r.setValue(FileHash.sha256(d), forHTTPHeaderField: "X-Part-Sha256")
        let (body, resp) = try await http.upload(for: r, from: d)
        last = Reply(code: (resp as? HTTPURLResponse)?.statusCode ?? 0, json: ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]) ?? [:])
        if last.code != 422 || last.json["inteiro"] as? Bool == true { break }   // 422 = esta parte chegou estragada: vai de novo
      }
      if last.ok { onPart?(min(part, bytes - off)) }
      return last
    }
    // a 1ª parte já traz a lista do que a nuvem tem (envio anterior interrompido): o resto sai só do que falta
    let first = try await put(0)
    guard first.ok, !first.done else { return (first.code, first.json) }
    let have = Set((first.json["offs"] as? [Int]) ?? [])
    let todo = stride(from: part, to: bytes, by: part).filter { !have.contains($0) }
    for o in have where o > 0 { onPart?(min(part, bytes - o)) }
    let end = try await withThrowingTaskGroup(of: Reply.self) { g -> Reply in
      var it = todo.makeIterator(), best = first
      for _ in 0..<max(1, width) { if let o = it.next() { g.addTask { try await put(o) } } }
      while let r = try await g.next() {
        guard r.ok else { g.cancelAll(); return r }
        if r.done || !best.done { best = r }
        if let o = it.next() { g.addTask { try await put(o) } }
      }
      return best
    }
    guard end.ok, !end.done else { return (end.code, end.json) }
    let again = try await put(0)   // todas chegaram e nenhuma resposta fechou a conta: pergunta de novo
    return (again.code, again.json)
  }
  private struct Reply: @unchecked Sendable {
    let code: Int, json: [String: Any]
    var ok: Bool { (200..<300).contains(code) }
    var done: Bool { json["done"] as? Bool == true }
  }
}

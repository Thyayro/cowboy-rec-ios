import CryptoKit
import Foundation

/// 0.16.0 — impressão digital (sha256) de um arquivo com UM buffer de 1 MB reaproveitado e sem passar pelo cache do sistema.
/// A versão anterior lia o pedaço do mestre (~190 MB) em blocos de 8 MB que o iPhone só devolvia no fim da leitura: a memória subia
/// quase o tamanho do arquivo, e o iOS mandava aviso de memória no meio da gravação.
enum FileHash {
  static func sha256(_ url: URL, cancel: () -> Bool = { false }) -> String? {
    let fd = open(url.path, O_RDONLY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    _ = fcntl(fd, F_NOCACHE, 1)
    let size = 1 << 20
    let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16384); defer { buf.deallocate() }
    var h = SHA256()
    while true {
      if cancel() { return nil }
      let n = read(fd, buf, size)
      if n < 0 { if errno == EINTR { continue }; return nil }
      if n == 0 { break }
      h.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
    }
    return hex(h.finalize())
  }
  static func sha256(_ data: Data) -> String { hex(SHA256.hash(data: data)) }
  private static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 {
    var s = ""; s.reserveCapacity(64)
    for b in d { s += b < 16 ? "0" + String(b, radix: 16) : String(b, radix: 16) }
    return s
  }
}

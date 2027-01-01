import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// ASSISTIR SEM INTERNET (0.16.0): os pedaços que ficam no iPhone, servidos pelo PieceServer e tocados pelo AVPlayer de verdade (Mac do CI).
// Cada quadro leva o próprio número desenhado em 10 blocos claros e escuros: dá pra saber exatamente que quadro apareceu.
enum Diag { static let version = "teste"; static func step(_ n: String, _ e: [String: Any] = [:], send: Bool = true) {} }
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "   ok  " : "   FALHOU ", what); if !ok { failures += 1 } }
func until(_ s: Double, _ f: () -> Bool) async -> Bool {
  let end = Date().addingTimeInterval(s)
  while Date() < end { if f() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
  return f()
}

let W = 640, H = 360, fps = 30.0, zero = 2057.5   // o relógio da câmera não começa em zero
func frame(_ n: Int) -> CMSampleBuffer {
  var pb: CVPixelBuffer?
  CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
  let p = pb!; CVPixelBufferLockBaseAddress(p, [])
  let y = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self), ys = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
  for j in 0..<H { for b in 0..<10 { memset(y + j * ys + b * 64, (n >> b) & 1 == 1 ? 200 : 40, 64) } }
  memset(CVPixelBufferGetBaseAddressOfPlane(p, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(p, 1) * CVPixelBufferGetHeightOfPlane(p, 1))
  CVPixelBufferUnlockBaseAddress(p, [])
  var f: CMVideoFormatDescription?; CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: p, formatDescriptionOut: &f)
  var t = CMSampleTimingInfo(duration: CMTime(value: 20, timescale: 600), presentationTimeStamp: CMTime(value: CMTimeValue(zero * 600) + CMTimeValue(n * 20), timescale: 600), decodeTimeStamp: .invalid), s: CMSampleBuffer?
  CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: p, formatDescription: f!, sampleTiming: &t, sampleBufferOut: &s); return s!
}
func number(_ p: CVPixelBuffer) -> Int {
  CVPixelBufferLockBaseAddress(p, .readOnly); defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
  let y = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self), ys = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
  let w = CVPixelBufferGetWidth(p), h = CVPixelBufferGetHeight(p)
  return (0..<10).reduce(0) { $0 | (y[h / 2 * ys + (w * ($1 * 64 + 32)) / W] > 120 ? 1 << $1 : 0) }
}
func sound(_ pts: Double, _ n: Int) -> CMSampleBuffer {
  var a = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
  var f: CMAudioFormatDescription?; CMAudioFormatDescriptionCreate(allocator: nil, asbd: &a, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &f)
  var b: CMBlockBuffer?, pcm = [Int16](repeating: 0, count: n * 2)
  for i in 0..<n { let v = Int16(6000 * sin(2 * .pi * 440 * (pts + Double(i) / 48000))); pcm[i * 2] = v; pcm[i * 2 + 1] = v }
  CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n * 4, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: n * 4, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &b)
  CMBlockBufferReplaceDataBytes(with: pcm, blockBuffer: b!, offsetIntoDestination: 0, dataLength: n * 4)
  var s: CMSampleBuffer?
  CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: b!, formatDescription: f!, sampleCount: n, presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 48000), packetDescriptions: nil, sampleBufferOut: &s); return s!
}
final class Parts: @unchecked Sendable { private let lock = NSLock(); private var l: [(Data, Double)] = []; func add(_ d: Data, _ s: Double) { lock.lock(); l.append((d, s)); lock.unlock() }; var list: [(Data, Double)] { lock.lock(); defer { lock.unlock() }; return l } }
/// tomada com som, pelo gravador de verdade, escrita em pedaços como no iPhone
func film(_ seconds: Int, _ dir: URL, wait us: UInt32 = 7000) -> [(url: URL, seconds: Double)] {
  let video: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: W, AVVideoHeightKey: H, AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 1_500_000, AVVideoMaxKeyFrameIntervalDurationKey: 1.0, AVVideoExpectedSourceFrameRateKey: 30]]
  let audio: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128000]
  let w = try! SegmentWriter.make(video: video, audio: audio, transform: .identity, file: nil), box = Parts()
  w.onSegment = { [unowned w] d in box.add(d, w.segSeconds) }
  for n in 0..<(seconds * Int(fps)) { autoreleasepool { w.appendVideo(frame(n)); w.appendAudio(sound(zero + Double(n) / fps, 1600)) }; usleep(us) }
  let g = DispatchGroup(); g.enter(); w.finish { _ in g.leave() }; _ = g.wait(timeout: .now() + 20)
  // corre a quase 5x: codificador frio do CI perde quadro, e aí a busca não teria o quadro certo pra achar. Filma de novo na velocidade real
  if w.dropped > 0, us < 30_000 { print("   ..   \(w.dropped) quadro(s) a menos correndo; filma de novo na velocidade real"); return film(seconds, dir, wait: 33_000) }
  check(w.dropped == 0, "a tomada da prova tem todos os \(w.vOK) quadros")
  return box.list.enumerated().map { i, p in
    let u = dir.appendingPathComponent(String(format: "%06d.m4s", i)); try! p.0.write(to: u); return (u, p.1)
  }
}
func get(_ u: URL, _ range: String? = nil, _ method: String = "GET") async -> (code: Int, data: Data, head: [AnyHashable: Any]) {
  var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5); r.httpMethod = method; if let range { r.setValue(range, forHTTPHeaderField: "Range") }
  guard let (d, h) = try? await URLSession.shared.data(for: r), let x = h as? HTTPURLResponse else { return (0, Data(), [:]) }
  return (x.statusCode, d, x.allHeaderFields)
}

/// o mínimo do TakeDeck: abre, busca e confere o quadro
@MainActor final class Desk {
  let server: PieceServer, item: AVPlayerItem, out: AVPlayerItemVideoOutput, player: AVPlayer, total: Double
  var slow = 0.0   // do pedido até o quadro na tela
  init(_ s: PieceServer, _ url: URL, total t: Double) {
    server = s; total = t; item = AVPlayerItem(url: url)
    out = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
    item.add(out); player = AVPlayer(playerItem: item); player.isMuted = true
  }
  func ready() async -> Bool { let i = item; _ = await until(20) { i.status != .unknown }; return i.status == .readyToPlay }
  private func go(_ t: Double) async -> Bool { await player.seek(to: CMTime(seconds: t, preferredTimescale: 90_000), toleranceBefore: .zero, toleranceAfter: .zero) }
  /// uma busca exata, como no TakeDeck: o primeiro quadro que chega tem de ser o pedido
  func shown(_ t: Double) async -> Int? {
    let asked = Date(), o = out, p = player; var got: Int?
    guard await go(t) else { return nil }
    _ = await until(1) { if let b = o.copyPixelBuffer(forItemTime: p.currentTime(), itemTimeForDisplay: nil) { got = number(b); return true }; return false }
    slow = max(slow, Date().timeIntervalSince(asked))
    return got
  }
  func close() { player.replaceCurrentItem(with: nil); server.stop() }
}
/// 1ª busca com o tocador recém-aberto, em 5 pontos, e passos curtos pra frente
@MainActor func cold(_ pieces: [(url: URL, seconds: Double)], total: Double) async {
  print("• recém-aberta"); var wrong: [String] = [], slow = 0.0
  for first in [6, 15, 24, 45, 90] {
    let s = PieceServer(pieces)
    guard let url = await s.start() else { check(false, "abriu a porta local"); return }
    let d = Desk(s, url, total: total); _ = await d.ready()
    for f in (first == 90 ? [90, 91, 92, 95, 103, 120, 121] : [first]) {
      let n = await d.shown((Double(f) + 0.5) / fps)
      if n != f { wrong.append("pediu \(f), veio \(n.map(String.init) ?? "nenhum")") }
    }
    slow = max(slow, d.slow); d.close()
  }
  check(wrong.isEmpty, "1ª busca em 5 pontos e 6 passos curtos pra frente" + (wrong.isEmpty ? String(format: ", no máximo %.0f ms", slow * 1000) : ": " + wrong.joined(separator: "; ")))
}
@MainActor func play(_ pieces: [(url: URL, seconds: Double)], _ name: String, total: Double, at: [(t: Double, n: Int)]) async {
  print("•", name); let server = PieceServer(pieces)
  guard let url = await server.start() else { check(false, "abriu a porta local"); return }
  let t0 = Date(), d = Desk(server, url, total: total), item = d.item, player = d.player, ok = await d.ready()
  check(ok, String(format: "abriu em %.2f s %@", Date().timeIntervalSince(t0), item.error.map { "(\($0))" } ?? ""))
  check(abs(item.duration.seconds - total) < 0.1, String(format: "duração %.2f s (esperado %.2f)", item.duration.seconds, total))
  var wrong: [String] = []
  for p in at { let n = await d.shown(p.t + 0.5 / fps); if n != p.n { wrong.append(String(format: "%.2f s: quadro %@, esperado %d", p.t, n.map(String.init) ?? "nenhum", p.n)) } }
  check(wrong.isEmpty, "busca cai no quadro exato em \(at.count) pontos, ida e volta\(wrong.isEmpty ? String(format: ", no máximo %.0f ms", d.slow * 1000) : ": " + wrong.joined(separator: "; "))")
  await player.seek(to: CMTime(seconds: 4, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
  player.play(); let p0 = Date(); var last = 4.0, stuck = 0.0, mark = Date()
  while Date().timeIntervalSince(p0) < 4 { try? await Task.sleep(nanoseconds: 50_000_000); let now = player.currentTime().seconds; if now > last + 0.001 { last = now; mark = Date() } else { stuck = max(stuck, Date().timeIntervalSince(mark)) } }
  player.pause()
  check(last > 7, String(format: "tocou de 4,00 a %.2f em 4 s", last)); check(stuck < 0.6, String(format: "maior parada: %.2f s", stuck))
  check(item.errorLog()?.events.isEmpty ?? true, "nenhum erro do tocador \(item.errorLog()?.events.map { "\($0.errorStatusCode) \($0.errorComment ?? "")" } ?? [])")
  d.close()
}

@main struct PlayTests {
  static func main() async {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tocar-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let p = film(12, dir), total = p.dropFirst().reduce(0) { $0 + $1.seconds }
    print("• tomada de 12 s: \(p.count) pedaços,", String(format: "%.2f s", total)); check(p.count >= 12 && abs(total - 12) < 0.1, "pedaços de ~1 s com a duração certa")

    print("• pedidos"); let s = PieceServer(p)
    if let u = await s.start() {
      let d = u.deletingLastPathComponent(), one = d.appendingPathComponent("p1.m4s"), raw = (try? Data(contentsOf: p[1].url)) ?? Data()
      let list = await get(u), whole = await get(one), part = await get(one, "bytes=10-109"), tail = await get(one, "bytes=-50"), far = await get(one, "bytes=99999999-"), head = await get(one, nil, "HEAD")
      check(list.code == 200 && String(decoding: list.data, as: UTF8.self).contains("#EXT-X-MAP"), "lista"); check(whole.code == 200 && whole.data == raw, "pedaço inteiro, igual ao do disco")
      check(part.code == 206 && part.data == raw.subdata(in: 10..<110), "trecho do meio"); check(tail.code == 206 && tail.data == raw.suffix(50), "fim"); check(far.code == 416, "trecho que não existe")
      check(head.code == 200 && head.data.isEmpty, "só o cabeçalho"); let bad = await get(d.appendingPathComponent("p99.m4s")), spy = await get(URL(string: "http://127.0.0.1:\(u.port!)/outro/tomada.m3u8")!)
      check(bad.code == 404 && spy.code == 404, "pedaço que não existe e código errado: 404"); s.stop(); try? await Task.sleep(nanoseconds: 300_000_000); check(await get(u).code == 0, "fechou a porta ao sair")
    } else { check(false, "abriu a porta local") }

    await play(p, "inteira", total: total, at: [(0.5, 15), (0, 0), (1.5, 45), (7.9, 237), (3.2, 96), (3.0 + 1 / fps, 91), (3.0, 90), (11, 330), (0, 0)])
    await cold(p, total: total)
    var gap = p; gap.remove(at: 7)   // o pedaço 7 (6 a 7 s) sumiu do iPhone
    await play(gap, "com um pedaço faltando no meio", total: total - p[7].seconds, at: [(5.5, 165), (6.5, 225), (2, 60)])
    try? FileManager.default.removeItem(at: dir)
    print(failures == 0 ? "TOCAR: tudo certo" : "TOCAR: \(failures) falha(s)"); exit(failures == 0 ? 0 : 1)
  }
}

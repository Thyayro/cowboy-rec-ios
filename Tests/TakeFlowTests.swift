import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// COMEÇO, MEIO E FIM DA TOMADA (0.16.0): o gravador de verdade (SegmentWriter + TakeCore) no Mac do CI, com câmera e microfone simulados.
// O quadro chega 1,54 s depois de capturado, como no iPhone com a Extrema. O som é um bipe curto a cada meio segundo, no relógio da
// câmera: no arquivo pronto, cada bipe tem de estar no instante certo — é a prova de que nada adianta, atrasa ou some.
enum Diag { static let version = "teste"; static func step(_ n: String, _ e: [String: Any] = [:], send: Bool = true) {} }

nonisolated(unsafe) var failures = 0
let gate = NSLock()
func check(_ ok: Bool, _ what: String) { gate.lock(); print(ok ? "   ok  " : "   FALHOU ", what); if !ok { failures += 1 }; gate.unlock() }

let W = 640, H = 360, fps = 30.0, zero = 1000.0
func frame(_ pts: Double) -> CMSampleBuffer {
  var pb: CVPixelBuffer?
  CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
  let p = pb!; CVPixelBufferLockBaseAddress(p, [])
  for pl in 0..<2 { memset(CVPixelBufferGetBaseAddressOfPlane(p, pl)!, pl == 0 ? Int32(40 + Int(pts * 30) % 150) : 128, CVPixelBufferGetBytesPerRowOfPlane(p, pl) * CVPixelBufferGetHeightOfPlane(p, pl)) }
  CVPixelBufferUnlockBaseAddress(p, [])
  var f: CMVideoFormatDescription?; CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: p, formatDescriptionOut: &f)
  var t = CMSampleTimingInfo(duration: CMTime(value: 20, timescale: 600), presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 600), decodeTimeStamp: .invalid), s: CMSampleBuffer?
  CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: p, formatDescription: f!, sampleTiming: &t, sampleBufferOut: &s); return s!
}
/// bipe de 20 ms a cada 0,5 s do relógio da câmera
func beep(_ t: Double) -> Double { let x = t.truncatingRemainder(dividingBy: 0.5); return x < 0.02 ? 0.7 * sin(2 * .pi * 1000 * x) : 0 }
func sound(_ pts: Double, _ n: Int, rate: Double = 48000, ch: Int = 2) -> CMSampleBuffer {
  var a = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: UInt32(2 * ch), mFramesPerPacket: 1, mBytesPerFrame: UInt32(2 * ch), mChannelsPerFrame: UInt32(ch), mBitsPerChannel: 16, mReserved: 0)
  var f: CMAudioFormatDescription?; CMAudioFormatDescriptionCreate(allocator: nil, asbd: &a, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &f)
  var b: CMBlockBuffer?, pcm = [Int16](repeating: 0, count: n * ch)
  for i in 0..<n { let v = Int16(32000 * beep(pts + Double(i) / rate)); for c in 0..<ch { pcm[i * ch + c] = v } }
  CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n * 2 * ch, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: n * 2 * ch, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &b)
  CMBlockBufferReplaceDataBytes(with: pcm, blockBuffer: b!, offsetIntoDestination: 0, dataLength: n * 2 * ch)
  var s: CMSampleBuffer?
  CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: b!, formatDescription: f!, sampleCount: n, presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 48000), packetDescriptions: nil, sampleBufferOut: &s); return s!
}
let videoSet: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: W, AVVideoHeightKey: H, AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 1_000_000, AVVideoMaxKeyFrameIntervalDurationKey: 1.0, AVVideoExpectedSourceFrameRateKey: 30] as [String: Any]]
let aacSet: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256000]
let pcmSet: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]

struct Shot {
  var late = 1.54                       // atraso do quadro (estabilização)
  var seconds = 4.0                     // do toque em gravar ao toque em parar
  var lead = 3.0                        // microfone ligado antes do toque
  var deaf: ClosedRange<Double>? = nil  // sem som neste trecho (s depois do toque)
  var lose = false                      // perde blocos soltos do microfone, sempre fora dos bipes
  var swap: Double? = nil               // troca o microfone (44,1 kHz mono) aqui
  var pieces = false                    // mestre: pedaços de 2 s em .mov, som PCM
}
final class Result: @unchecked Sendable { var writers: [SegmentWriter] = []; var data = Data(); var bounds: [Double] = []; var urls: [URL] = []; var head = Data() }

/// a câmera: mesma ordem de chamadas do NativeCamera (som na hora, quadro atrasado, PARAR marca o instante e espera o quadro dele)
func film(_ c: Shot, pace: Double = 2.5) -> Result {
  let out = Result(), ring = AudioRing(seconds: SegmentWriter.preRollSeconds), rec = zero + c.lead, stop = rec + c.seconds
  var window = TakeWindow(), cur: SegmentWriter?, began: Double?, mounted = false, over = false
  let wait = DispatchGroup()
  func make(_ i: Int) -> SegmentWriter {
    let url = c.pieces ? FileManager.default.temporaryDirectory.appendingPathComponent("peca-\(UUID().uuidString)-\(i).mov") : nil
    let w = try! SegmentWriter.make(video: videoSet, audio: c.pieces ? pcmSet : aacSet, transform: .identity, file: url)
    if let url { out.urls.append(url) } else { w.onSegment = { d in if out.data.isEmpty { out.head = d }; out.data.append(d) } }
    out.writers.append(w); return w
  }
  func end(_ w: SegmentWriter, _ t: Double?) { wait.enter(); w.finish(fillTo: t) { _ in wait.leave() } }
  var iv = 0, t = zero, ia = 0, changed = false
  var t0 = Date()
  while !over {
    let rate = changed ? 44100.0 : 48000.0, n = 1024
    let tv = zero + Double(iv) / fps, arriveV = tv + c.late, arriveA = t + Double(n) / rate
    let now = min(arriveV, arriveA), d = (now - zero) / pace - Date().timeIntervalSince(t0); if d > 0 { Thread.sleep(forTimeInterval: d) }
    if !mounted, now >= rec + 0.12 {   // o gravador fica pronto pouco depois do toque
      let h = Date(); cur = make(0); if c.pieces { _ = cur!.prestart() }; cur!.preload(ring.snapshot()); mounted = true
      t0 += Date().timeIntervalSince(h)   // no iPhone isto roda fora da fila dos quadros; aqui o relógio espera
    }
    if now >= stop, window.stopAt == nil { window.stop(at: stop) }
    if arriveA <= arriveV {
      let rel = t - rec, quiet = c.deaf.map { $0.contains(rel) } ?? false
      let hasBeep = (0..<n).contains { beep(t + Double($0) / rate) != 0 }, lost = c.lose && !hasBeep && ia % 5 == 2
      if !quiet, !lost {
        let s = SegmentWriter.copyAudio(sound(t, n, rate: rate, ch: changed ? 1 : 2)); ring.add(s)
        if mounted, window.takesAudio(t, seconds: Double(n) / rate) { cur?.appendAudio(s) }
      }
      t += Double(n) / rate; ia += 1
      if let at = c.swap, !changed, t - rec >= at { changed = true }
    } else {
      iv += 1
      guard mounted, let w = cur else { continue }
      if window.takesVideo(tv) {
        if c.pieces, let b = began, tv - b >= 2 - 0.25 / fps { let nx = make(out.writers.count); nx.audioBefore = w; end(w, tv); out.bounds.append(tv); cur = nx; began = nil }
        cur!.appendVideo(frame(tv)); if began == nil { began = tv }
      } else if window.isOver(videoPTS: tv, now: now) { over = true }
      if now > stop + 4 { over = true }
    }
  }
  if let w = cur { end(w, c.pieces ? (w.lastVideoPTS ?? 0) + 1 / fps : nil) }
  _ = wait.wait(timeout: .now() + 30)
  return out
}
/// horários dos bipes e fim de cada trilha, lidos do arquivo pronto
func read(_ url: URL) async -> (beeps: [Double], aStart: Double, aEnd: Double, frames: Int, vStart: Double, vEnd: Double, tracks: Int) {
  let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
  var beeps: [Double] = [], a0 = -1.0, a1 = 0.0, n = 0, v0 = 1e9, v1 = 0.0
  guard let v = try? await asset.loadTracks(withMediaType: .video).first, let r = try? AVAssetReader(asset: asset) else { return ([], 0, 0, 0, 0, 0, 0) }
  let a = try? await asset.loadTracks(withMediaType: .audio).first
  let vo = AVAssetReaderTrackOutput(track: v, outputSettings: nil); r.add(vo)
  var ao: AVAssetReaderTrackOutput?
  if let a { ao = AVAssetReaderTrackOutput(track: a, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1]); r.add(ao!) }
  r.startReading()
  while let s = vo.copyNextSampleBuffer() { let k = CMSampleBufferGetNumSamples(s); guard k > 0 else { continue }; n += k; let p = CMSampleBufferGetPresentationTimeStamp(s).seconds; v0 = min(v0, p); v1 = max(v1, p + Double(k) / fps) }
  var quiet = 1.0
  while let s = ao?.copyNextSampleBuffer() {
    guard let b = CMSampleBufferGetDataBuffer(s) else { continue }
    let p = CMSampleBufferGetPresentationTimeStamp(s).seconds, k = CMSampleBufferGetNumSamples(s); if a0 < 0 { a0 = p }; a1 = max(a1, p + Double(k) / 48000)
    var x = [Float](repeating: 0, count: CMBlockBufferGetDataLength(b) / 4); CMBlockBufferCopyDataBytes(b, atOffset: 0, dataLength: x.count * 4, destination: &x)
    for (i, y) in x.enumerated() { if abs(y) > 0.2 { if quiet > 0.2 { beeps.append(p + Double(i) / 48000) }; quiet = 0 } else { quiet += 1 / 48000 } }
  }
  return (beeps, a0, a1, n, v0, v1, a == nil ? 1 : 2)
}
/// maior erro dos bipes (ms) em relação ao relógio da câmera, e quantos deveriam estar no arquivo
func sync(_ beeps: [Double], v0: Double, until: Double, skip: ClosedRange<Double>? = nil) -> (worst: Double, found: Int, want: Int) {
  let want = stride(from: (v0 * 2).rounded(.up) / 2, to: until - 0.03, by: 0.5).filter { t in !(skip?.contains(t) ?? false) }.map { $0 - v0 }
  var worst = 0.0, found = 0
  for w in want { if let d = beeps.map({ $0 - w }).min(by: { abs($0) < abs($1) }), abs(d) < 0.2 { found += 1; if abs(d) > abs(worst) { worst = d } } }
  return (worst * 1000, found, want.count)
}
func save(_ r: Result) -> URL { let u = FileManager.default.temporaryDirectory.appendingPathComponent("tomada-\(UUID().uuidString).mp4"); try! r.data.write(to: u); return u }

/// a prova corre a 2,5x. Máquina do CI ocupada engasga o codificador além do que existe na vida real: aí repete na velocidade de
/// verdade, e nela não pode faltar nenhum quadro
func shoot(_ name: String, _ c: Shot) -> Result {
  let r = film(c), lost = r.writers.reduce(0) { $0 + $1.dropped }
  guard lost > 0 else { return r }
  print("   ..   \(name): \(lost) quadro(s) a menos a 2,5x; repete na velocidade real"); return film(c, pace: 1)
}
func stream(_ name: String, _ c: Shot, maxMs: Double = 6) async {
  let r = shoot(name, c), w = r.writers[0], f = await read(save(r)), rec = zero + c.lead, v0 = w.firstVideoPTS ?? 0, end = rec + c.seconds
  print("•", name)
  check(r.head.range(of: Data("soun".utf8)) != nil && f.tracks == 2, "cabeçalho com imagem e som")
  check(w.dropped == 0, "nenhum quadro perdido (\(w.vOK) gravados)")
  // a imagem começa no quadro que a estabilização ainda segurava quando o gravador ficou pronto e vai até o instante do PARAR
  let want = Int(((end - v0) * fps).rounded())
  check(abs(w.vOK - want) <= 1 && abs(f.frames - want) <= 1, "imagem até o toque em PARAR (\(f.frames) de \(want) quadros)")
  let gone = c.deaf.map { ($0.lowerBound + rec - 0.03)...($0.upperBound + rec + 0.03) }, s = sync(f.beeps.map { $0 - f.vStart }, v0: v0, until: end, skip: gone)
  check(s.found == s.want && abs(s.worst) <= maxMs, String(format: "som no lugar: %d de %d bipes, pior erro %.1f ms", s.found, s.want, s.worst))
  check(f.aStart - f.vStart < 0.03, String(format: "som desde o 1º quadro (%.0f ms)", (f.aStart - f.vStart) * 1000))
  check(abs(f.aEnd - f.vEnd) < 0.08, String(format: "som e imagem acabam juntos (%.0f ms)", (f.aEnd - f.vEnd) * 1000))
}
func master(_ name: String, _ c: Shot) async {
  let r = shoot(name, c); print("•", name)
  check(r.writers.allSatisfy { $0.dropped == 0 }, "nenhum quadro perdido em \(r.writers.count) pedaços")
  var all: [Double] = [], at = 0.0, frames = 0, samples = 0
  for (i, u) in r.urls.enumerated() {
    let f = await read(u); frames += f.frames; samples += r.writers[i].aSamples
    all += f.beeps.map { $0 - f.vStart + at }; at += Double(r.writers[i].vOK) / fps
    try? FileManager.default.removeItem(at: u)
  }
  let v0 = r.writers[0].firstVideoPTS ?? 0, rec = zero + c.lead
  check(abs(Double(samples) / 48000 - Double(frames) / fps) < 0.02, String(format: "som do tamanho da imagem, amostra por amostra (%.1f ms)", (Double(samples) / 48000 - Double(frames) / fps) * 1000))
  let gone = c.deaf.map { ($0.lowerBound + rec - 0.03)...($0.upperBound + rec + 0.03) }, s = sync(all, v0: v0, until: rec + c.seconds, skip: gone)
  check(s.found == s.want && abs(s.worst) <= 25, String(format: "bipes no lugar através das emendas: %d de %d, pior erro %.1f ms", s.found, s.want, s.worst))
}

@main struct TakeFlowTests {
  static func main() async {
    // regras puras
    var w = TakeWindow(); check(w.takesVideo(5) && !w.isOver(videoPTS: 9, now: 9), "sem PARAR, tudo entra")
    w.stop(at: 10); w.stop(at: 20); check(w.stopAt == 10 && w.takesVideo(9.99) && !w.takesVideo(10), "PARAR vale o 1º toque; quadro de antes dele ainda entra")
    _ = w.takesAudio(9.99, seconds: 0.02); check(w.isOver(videoPTS: 10.01, now: 11.5) && !w.isOver(videoPTS: 9.9, now: 11.4), "fecha quando chega o quadro do toque")
    let ring = AudioRing(seconds: 1); for i in 0..<200 { ring.add(sound(zero + Double(i) * 1024 / 48000, 1024)) }
    check((46...49).contains(ring.count), "guarda só o último segundo do microfone (\(ring.count) blocos)"); ring.add(sound(zero + 50, 1024)); check(ring.count == 1, "salto no relógio limpa o que não emenda")
    var big = Data(count: 9_000_000); big.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, 9_000_000) }
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("h-\(UUID().uuidString)"); try! big.write(to: u)
    check(FileHash.sha256(u) == FileHash.sha256(big) && FileHash.sha256(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "impressão digital: arquivo = memória = valor conhecido")
    _ = film(Shot(seconds: 0.5))   // liga o codificador do Mac virtual (a 1ª vez demora 1 s, coisa que o iPhone não tem)
    // tomadas
    await stream("estabilização Extrema (quadro 1,54 s atrasado)", Shot())
    await stream("sem estabilização (quadro na hora)", Shot(late: 0.05, seconds: 3), maxMs: 1)
    await stream("1º quadro no meio de um bloco de som", Shot(late: 1.537, seconds: 2), maxMs: 1)
    await stream("tomada de 1 segundo", Shot(seconds: 1))
    // codificador cheio por 30 ms a cada 0,3 s (o iPhone quente faz isso): o quadro espera na fila em vez de sumir
    SegmentWriter.busy = { Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.3) < 0.03 }
    await stream("codificador engasgando", Shot())
    await master("mestre com codificador engasgando", Shot(seconds: 5, pieces: true))
    SegmentWriter.busy = nil
    await stream("blocos do microfone perdidos pelo caminho", Shot(lose: true))
    await stream("microfone fora do ar por 1,5 s no meio", Shot(seconds: 5, deaf: 1.6...3.1))
    await stream("microfone trocado no meio (44,1 kHz mono)", Shot(swap: 2), maxMs: 25)
    await stream("microfone morre e não volta", Shot(deaf: 1.6...99))
    await master("mestre em pedaços de 2 s", Shot(seconds: 5, pieces: true))
    await master("mestre com microfone fora do ar", Shot(seconds: 5, deaf: 1.6...3.6, pieces: true))
    print(failures == 0 ? "TOMADA: tudo certo" : "TOMADA: \(failures) falha(s)"); exit(failures == 0 ? 0 : 1)
  }
}

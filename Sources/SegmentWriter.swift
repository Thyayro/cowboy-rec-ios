import AVFoundation
import CoreMedia
import Foundation
import UniformTypeIdentifiers

// Gravador: (1) NUVEM — AVAssetWriter no perfil HLS fMP4 entrega init + um fragmento por segundo em memória, cada um vai
// direto pra fila de envio (CloudStream); (2) ARQUIVO — se o iPhone recusar o modo fragmentado, grava um .mov no aparelho
// (fragmentado a cada 2 s, sobrevive a travamento) que sobe ao parar. Toda chamada que o AVFoundation pode recusar com
// exceção passa pelo CowboyObjC.catching: vira mensagem, o app não fecha.
final class SegmentWriter: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
  private let writer: AVAssetWriter
  private let video: AVAssetWriterInput
  private var audio: AVAssetWriterInput?
  private var start: CMTime?
  let fileURL: URL?
  private(set) var dropped = 0
  private(set) var error: String?
  var onSegment: ((Data) -> Void)?
  // 0.9.0: a tomada das 18:24 (0.8.9) subiu com 0 pedaços de vídeo (32 s, 549 quadros perdidos) — contadores pro diagnóstico
  private(set) var vOK = 0, aOK = 0, aSkip = 0, segs = 0, segBytes = 0
  // 0.13.0 (pedaços do ProRes): amostras de áudio que entraram e horários do 1º/último quadro — a emenda no PC usa isso
  private(set) var aSamples = 0, firstVideoPTS: Double?, lastVideoPTS: Double?, firstAudioPTS: Double?
  private var frameStep = 0.0                     // quanto dura um quadro (o último intervalo)
  private(set) var aGapFills = 0, aGapSec = 0.0   // 0.14.3: buracos do microfone preenchidos com silêncio
  private(set) var segSeconds = 0.0               // 0.16.0: duração do pedaço que acabou de sair (a reprodução no iPhone usa)
  // 0.16.0: até onde o som JÁ GRAVADO vai, contando amostra por amostra. O AAC emenda o que recebe sem olhar o horário; comparar
  // só com a amostra anterior deixava passar bloco perdido (21 ms cada) e o som ia adiantando ao longo da tomada.
  private var audioEnd: CMTime?
  private var audioFormat: CMFormatDescription?, reformat: AudioReformat?
  private(set) var aReformat = 0, aOverlap = 0
  /// pedaco anterior do mestre ProRes: o som deste continua exatamente de onde o dele parou (nem buraco nem repeticao na emenda)
  var audioBefore: SegmentWriter?
  private var writingStarted = false
  /// startWriting adiantado (cria o arquivo e o codificador) — chamado fora da fila de quadros
  func prestart() -> Bool {
    guard !writingStarted else { return true }
    var ok = false
    if let ex = CowboyObjC.catching({ ok = self.writer.startWriting() }) { error = ex; return false }
    writingStarted = ok
    if !ok { error = writer.error?.localizedDescription ?? "não começou a gravar" }
    return ok
  }
  private var audioDone = false
  var statusCode: Int { writer.status.rawValue }
  // áudio que não entra (ou parou) faz o gravador segurar o vídeo esperando intercalar e não soltar pedaço nenhum: fecha a
  // faixa de áudio e o vídeo segue (melhor uma tomada sem som do que nenhuma)
  func endAudio() {
    guard !audioDone, let a = audio, start != nil, writer.status == .writing else { return }
    audioDone = true; pendingAudio.removeAll()
    _ = CowboyObjC.catching { a.markAsFinished() }
  }
  static func make(video videoSettings: [String: Any], audio audioSettings: [String: Any]?, transform: CGAffineTransform, file: URL?) throws -> SegmentWriter {
    var made: SegmentWriter?
    var thrown: Error?
    let ex = CowboyObjC.catching {
      do { made = try SegmentWriter(video: videoSettings, audio: audioSettings, transform: transform, file: file) } catch { thrown = error }
    }
    if let ex { throw NSError(domain: "CowboyWriter", code: 2, userInfo: [NSLocalizedDescriptionKey: ex]) }
    if let thrown { throw thrown }
    guard let made else { throw NSError(domain: "CowboyWriter", code: 3, userInfo: [NSLocalizedDescriptionKey: "gravador não criado"]) }
    return made
  }
  private init(video videoSettings: [String: Any], audio audioSettings: [String: Any]?, transform: CGAffineTransform, file: URL?) throws {
    fileURL = file
    if let file {
      writer = try AVAssetWriter(outputURL: file, fileType: .mov)
      writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
    } else {
      writer = AVAssetWriter(contentType: UTType(AVFileType.mp4.rawValue) ?? .mpeg4Movie)
      writer.outputFileTypeProfile = .mpeg4AppleHLS
      writer.preferredOutputSegmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
    }
    video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    video.expectsMediaDataInRealTime = true
    video.transform = transform
    guard writer.canAdd(video) else { throw NSError(domain: "CowboyWriter", code: 1, userInfo: [NSLocalizedDescriptionKey: "O iPhone recusou o formato de vídeo do gravador"]) }
    writer.add(video)
    if let audioSettings {
      let a = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
      a.expectsMediaDataInRealTime = true
      if writer.canAdd(a) { writer.add(a); audio = a }
    }
    super.init()
    if file == nil { writer.delegate = self }
  }
  var hasAudio: Bool { audio != nil }
  var started: Bool { start != nil }
  var failed: String? { error ?? (writer.status == .failed ? (writer.error?.localizedDescription ?? "falhou") : nil) }
  func appendVideo(_ sample: CMSampleBuffer) {
    guard error == nil else { return }
    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
    if start == nil {
      var ok = false
      let ex = CowboyObjC.catching {
        if self.fileURL == nil { self.writer.initialSegmentStartTime = pts }
        ok = self.writingStarted ? true : self.writer.startWriting()
        if ok { self.writingStarted = true; self.writer.startSession(atSourceTime: pts) }
      }
      if let ex { error = ex; return }
      guard ok else { error = writer.error?.localizedDescription ?? "não começou a gravar"; return }
      start = pts
      aPreRoll = pendingAudio.filter { CMSampleBufferGetPresentationTimeStamp($0) >= pts }.count
      drainAudio()   // pré-rolo: o áudio desde o 1º quadro entra antes do 1º segmento fechar (init com as duas trilhas)
    }
    guard writer.status == .writing else { return }
    if !pendingAudio.isEmpty { drainAudio() }
    coverMute(until: pts)
    flushHeld()
    if held.count >= Self.maxHeld { waitRoom() }
    guard held.count < Self.maxHeld else { dropped += 1; return }
    if firstVideoPTS == nil { firstVideoPTS = pts.seconds }
    if held.isEmpty, free { put(sample) } else { held.append(sample); heldMax = max(heldMax, held.count) }
  }
  // 0.16.0 — CODIFICADOR OCUPADO: o quadro espera na fila (até 3) e entra na ordem assim que couber, sem segurar a câmera. Antes, cheio
  // por alguns milissegundos = quadro perdido (20/11: 483). Só com a fila cheia há espera: até 12 ms por quadro e 0,25 s por segundo.
  private var held: [CMSampleBuffer] = []
  private static let maxHeld = 3
  private(set) var waits = 0, heldMax = 0
  private var budget = 0.25, budgetAt: UInt64 = 0
  nonisolated(unsafe) static var busy: (() -> Bool)?   // só nos testes: finge codificador ocupado
  private var free: Bool { video.isReadyForMoreMediaData && !(Self.busy?() ?? false) }
  private func put(_ s: CMSampleBuffer) {
    var ok = false
    if let ex = CowboyObjC.catching({ ok = self.video.append(s) }) { error = ex; return }
    guard ok else { dropped += 1; return }
    let t = CMSampleBufferGetPresentationTimeStamp(s).seconds
    vOK += 1; if let l = lastVideoPTS { frameStep = min(0.1, max(0, t - l)) }; lastVideoPTS = t
  }
  /// quadros na fila que já cabem
  func flushHeld() { while !held.isEmpty, error == nil, writer.status == .writing, free { put(held.removeFirst()) } }
  private func waitRoom() {
    let t0 = DispatchTime.now().uptimeNanoseconds
    if t0 &- budgetAt > 1_000_000_000 { budgetAt = t0; budget = 0.25 }
    let limit = min(0.012, budget); var spent = 0.0
    while spent < limit, held.count >= Self.maxHeld, error == nil, writer.status == .writing {
      usleep(1000); flushHeld()
      spent = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1e9
    }
    budget -= spent; waits += 1
  }
  /// fim da tomada ou do pedaço: os últimos quadros saem da fila (até 0,15 s de espera)
  func settle() {
    flushHeld(); var n = 0
    while !held.isEmpty, n < 75, error == nil, writer.status == .writing { usleep(2000); flushHeld(); n += 1 }
    dropped += held.count; held.removeAll()
  }
  // PRÉ-ROLO DE ÁUDIO (0.14.2) — as tomadas de 05/12 (0.14.1) chegaram com o init (pedaço 0) declarando SÓ o vídeo e o áudio
  // aparecendo do 2º fragmento em diante: ffmpeg/AVPlayer paravam no 1º segundo ("could not find corresponding trex id 2").
  // Causa: com a estabilização Extrema o quadro chega ~1,6 s DEPOIS do seu horário, e o áudio desse intervalo (que já tinha
  // chegado) era jogado fora por ser anterior ao `start`. O 1º segmento de 1 s ficava sem amostra de áudio e o AVAssetWriter
  // (perfil mpeg4AppleHLS) monta o init só com as trilhas que têm amostra no 1º segmento. Agora o áudio que chega antes do
  // 1º quadro fica guardado (cópia própria, últimos 4 s) e entra assim que a sessão começa: o 1º segmento já leva áudio
  // desde o 1º quadro, o init sai com as duas trilhas e a tomada não perde mais o 1,6 s inicial de som.
  private var pendingAudio: [CMSampleBuffer] = []
  static let preRollSeconds = 4.0
  private static let maxQueuedSeconds = 6.0
  static let audioSlack = 0.018   // tolerância da emenda (menos que um bloco de 1024 amostras)
  /// 0.16.0 — som de ANTES do toque (AudioRing): a tomada começa com o quadro que a Extrema ainda estava segurando, ~1,5 s antes.
  func preload(_ samples: [CMSampleBuffer]) {
    guard start == nil, audio != nil, let last = samples.last, let f = CMSampleBufferGetFormatDescription(last) else { return }
    audioFormat = f
    let same = samples.reversed().prefix { CMSampleBufferGetFormatDescription($0).map { AudioReformat.same($0, f) } ?? false }
    pendingAudio.insert(contentsOf: same.reversed(), at: 0)
  }
  private func normalized(_ s: CMSampleBuffer) -> CMSampleBuffer? {
    guard let f = CMSampleBufferGetFormatDescription(s) else { return nil }
    guard let want = audioFormat else { audioFormat = f; return s }
    if AudioReformat.same(f, want) { return s }
    if reformat == nil { reformat = AudioReformat(to: want) }
    guard let c = reformat?.convert(s) else { aSkip += 1; return nil }   // o vão vira silêncio (drainAudio)
    aReformat += 1
    return c
  }
  private(set) var aPreRoll = 0
  static func copyAudio(_ s: CMSampleBuffer) -> CMSampleBuffer {
    guard let fmt = CMSampleBufferGetFormatDescription(s), let src = CMSampleBufferGetDataBuffer(s) else { return s }
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateContiguous(allocator: kCFAllocatorDefault, sourceBuffer: src, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                        offsetToData: 0, dataLength: 0, flags: kCMBlockBufferAlwaysCopyDataFlag, blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { return s }
    var out: CMSampleBuffer?
    guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmt,
            sampleCount: CMSampleBufferGetNumSamples(s), presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(s), packetDescriptions: nil, sampleBufferOut: &out) == noErr,
          let out else { return s }
    return out
  }
  private func trimQueue(_ keep: Double) {
    guard let last = pendingAudio.last else { return }
    let tl = CMSampleBufferGetPresentationTimeStamp(last).seconds
    while let f = pendingAudio.first, tl - CMSampleBufferGetPresentationTimeStamp(f).seconds > keep { pendingAudio.removeFirst(); if start != nil { aSkip += 1 } }
  }
  /// entrega o áudio guardado na ordem, enquanto a entrada aceitar
  private func drainAudio() {
    guard error == nil, !audioDone, let start, let audio, writer.status == .writing else { return }
    while let s = pendingAudio.first {
      let pts = CMSampleBufferGetPresentationTimeStamp(s)
      if pts < start {
        // 0.16.0: o bloco que atravessa o 1º quadro entra CORTADO na amostra dele. Jogado fora inteiro, o arquivo começava o som até 21 ms
        // adiantado (o gravador encosta a 1ª amostra no começo da imagem) e ficava assim a tomada toda.
        pendingAudio.removeFirst()
        if audioEnd == nil, audioBefore == nil, let rest = Self.cut(s, from: start) { pendingAudio.insert(rest, at: 0) }
        continue
      }
      guard audio.isReadyForMoreMediaData else { return }
      // 0.14.3 (10/12): BURACO NO MICROFONE vira SILÊNCIO. Na contemplação de 09/12 o iPhone apertou de memória aos 72 s e o microfone
      // perdeu 1,40 s; o AAC deste gravador emendou o som sem o vão e tudo depois ficou 1,40 s ADIANTADO (o ProRes, que grava pelo
      // horário, deixou o vão e ficou certo). Agora o vão é preenchido com silêncio no horário certo, em blocos de até 0,5 s.
      let sr = Self.sampleRate(s) ?? 48000
      if audioEnd == nil, let b = audioBefore?.audioEnd { audioEnd = b < start ? start : b }
      if let f = CMSampleBufferGetFormatDescription(s) {
        let first = audioEnd == nil, gap = CMTimeSubtract(pts, audioEnd ?? start).seconds
        if gap > (first ? 1 / sr : Self.audioSlack) {   // 1ª amostra: qualquer vão vira silêncio, pra começar junto com a imagem
          guard fillSilence(Int((gap * sr).rounded()), rate: sr, format: f) else { return }
          aGapFills += 1
        } else if gap < -Self.audioSlack {   // som repetido (rota trocada) ou que já virou silêncio: entra uma vez só
          pendingAudio.removeFirst(); aOverlap += 1; continue
        }
      }
      pendingAudio.removeFirst()
      var ok = false
      if let ex = CowboyObjC.catching({ ok = audio.append(s) }) { error = ex; return }
      if ok {
        let n = CMSampleBufferGetNumSamples(s)
        aOK += 1; aSamples += n; if firstAudioPTS == nil { firstAudioPTS = pts.seconds }
        audioEnd = CMTimeAdd(audioEnd ?? pts, CMTime(value: CMTimeValue(n), timescale: CMTimeScale(sr)))
      } else { aSkip += 1 }
    }
  }
  /// o resto do bloco a partir de `t` (nil = acaba antes)
  private static func cut(_ s: CMSampleBuffer, from t: CMTime) -> CMSampleBuffer? {
    guard let sr = sampleRate(s) else { return nil }
    let n = CMSampleBufferGetNumSamples(s), skip = Int((CMTimeSubtract(t, CMSampleBufferGetPresentationTimeStamp(s)).seconds * sr).rounded())
    guard skip > 0, skip < n else { return nil }
    var out: CMSampleBuffer?
    guard CMSampleBufferCopySampleBufferForRange(allocator: kCFAllocatorDefault, sampleBuffer: s, sampleRange: CFRange(location: skip, length: n - skip), sampleBufferOut: &out) == noErr, let out else { return nil }
    // o horário do resto pode cair uma fração de amostra antes do quadro: encosta nele (senão seria descartado)
    if CMSampleBufferGetPresentationTimeStamp(out) < t { CMSampleBufferSetOutputPresentationTimeStamp(out, newValue: t); return retimed(out, t) }
    return out
  }
  private static func retimed(_ s: CMSampleBuffer, _ t: CMTime) -> CMSampleBuffer? {
    guard let f = CMSampleBufferGetFormatDescription(s), let b = CMSampleBufferGetDataBuffer(s) else { return nil }
    var out: CMSampleBuffer?
    return CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: b, formatDescription: f, sampleCount: CMSampleBufferGetNumSamples(s), presentationTimeStamp: t, packetDescriptions: nil, sampleBufferOut: &out) == noErr ? out : nil
  }
  /// `frames` amostras de silêncio a partir de onde o som parou. false = a entrada encheu (continua daí na próxima chamada)
  private func fillSilence(_ frames: Int, rate sr: Double, format f: CMFormatDescription) -> Bool {
    guard let audio, let from = audioEnd ?? start else { return false }
    var t = from, left = frames
    while left > 0 {
      guard audio.isReadyForMoreMediaData else { audioEnd = t; return false }
      let n = min(left, Int(sr / 2))
      guard let sil = Self.silence(f, at: t, frames: n) else { break }
      var ok = false
      if let ex = CowboyObjC.catching({ ok = audio.append(sil) }) { error = ex; return false }
      if !ok { break }
      if firstAudioPTS == nil { firstAudioPTS = t.seconds }
      t = CMTimeAdd(t, CMTime(value: CMTimeValue(n), timescale: CMTimeScale(sr))); left -= n; aSamples += n; aGapSec += Double(n) / sr
    }
    audioEnd = t
    return true
  }
  // 0.16.0 — MICROFONE FORA DO AR (cabo solto, Bluetooth sem bateria, rota presa): o gravador espera o som pra intercalar e, sem ele,
  // recusa a IMAGEM. Som atrasado mais de 0,6 s em relação ao quadro vira silêncio no horário certo e a imagem segue inteira; quando
  // o som volta, entra sincronizado. Em uso normal o som está sempre na frente do quadro e isto nunca roda.
  static let micLate = 0.6
  private(set) var aMuteFills = 0
  @discardableResult private func coverMute(until pts: CMTime, exact: Bool = false) -> Bool {   // false = ainda falta (entrada cheia)
    guard error == nil, !audioDone, audio != nil, let start, pendingAudio.isEmpty, writer.status == .writing else { return true }
    if audioEnd == nil, let b = audioBefore?.audioEnd { audioEnd = b < start ? start : b }
    let late = CMTimeSubtract(pts, audioEnd ?? start).seconds
    guard late > (exact ? Self.audioSlack : Self.micLate) else { return true }
    if audioFormat == nil { audioFormat = Self.plainFormat }
    guard let f = audioFormat, let a = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee, a.mSampleRate > 0 else { return true }
    guard fillSilence(Int(((exact ? late : late - 0.2) * a.mSampleRate).rounded()), rate: a.mSampleRate, format: f) else { return error != nil }
    aMuteFills += 1
    return true
  }
  /// PCM 48 kHz mono 16 bits: só pra quando a tomada inteira está sem som (nenhuma amostra chegou pra copiar o formato)
  private static let plainFormat: CMFormatDescription? = {
    var d = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
      mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0), out: CMAudioFormatDescription?
    return CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &d, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &out) == noErr ? out : nil
  }()
  static func sampleRate(_ s: CMSampleBuffer) -> Double? {
    guard let f = CMSampleBufferGetFormatDescription(s), let a = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee, a.mSampleRate > 0 else { return nil }
    return a.mSampleRate
  }
  /// bloco de silêncio PCM no formato do microfone, começando em `t`
  static func silence(_ fmt: CMFormatDescription, at t: CMTime, frames: Int) -> CMSampleBuffer? {
    guard frames > 0, let a = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
          a.mFormatID == kAudioFormatLinearPCM, a.mBytesPerFrame > 0 else { return nil }
    let planar = (a.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
    let bytes = Int(a.mBytesPerFrame) * frames * (planar ? Int(max(1, a.mChannelsPerFrame)) : 1)
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr,
          let block, CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) == kCMBlockBufferNoErr else { return nil }
    var out: CMSampleBuffer?
    guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmt,
            sampleCount: frames, presentationTimeStamp: t, packetDescriptions: nil, sampleBufferOut: &out) == noErr else { return nil }
    return out
  }
  /// `sample` tem de ser cópia própria (copyAudio): pode ficar na fila sem segurar memória da câmera
  func appendAudio(_ sample: CMSampleBuffer) {
    if !held.isEmpty { flushHeld() }
    guard error == nil, !audioDone, audio != nil, let sample = normalized(sample) else { return }
    if start == nil {
      guard writer.status == .unknown || writer.status == .writing else { return }
      pendingAudio.append(sample); trimQueue(Self.preRollSeconds)
      return
    }
    guard let start, writer.status == .writing, CMSampleBufferGetPresentationTimeStamp(sample) >= start else { return }
    // fila em vez de descarte quando a entrada está cheia (antes: amostra perdida = buraco no som)
    pendingAudio.append(sample); if pendingAudio.count > 1 { trimQueue(Self.maxQueuedSeconds) }
    drainAudio()
  }
  /// `fillTo`: fim do pedaço do mestre — sem som até ali, completa com silêncio (a emenda no PC conta amostra por amostra). Sem ele: até o
  /// fim do último quadro (microfone que morreu no meio deixava o som acabar antes da imagem)
  func finish(fillTo: Double? = nil, _ done: @escaping @Sendable (Bool) -> Void) {
    guard start != nil, writer.status == .writing else { if writer.status == .writing || writer.status == .unknown { _ = CowboyObjC.catching { self.writer.cancelWriting() } }; done(false); return }
    settle()
    drainAudio()
    // resto do som que ainda não coube: espera até 0,15 s (a câmera já não depende desta fila pra esta tomada)
    var tries = 0
    while !pendingAudio.isEmpty, tries < 75, error == nil, writer.status == .writing { usleep(2000); drainAudio(); tries += 1 }
    aSkip += pendingAudio.count; pendingAudio.removeAll()
    if let fillTo = fillTo ?? lastVideoPTS.map({ $0 + frameStep }) { let t = CMTime(seconds: fillTo, preferredTimescale: 1_000_000_000); tries = 0; while !coverMute(until: t, exact: true), tries < 50 { usleep(2000); tries += 1 } }
    audioBefore = nil
    let w = writer
    let ex = CowboyObjC.catching {
      self.video.markAsFinished(); if !self.audioDone { self.audio?.markAsFinished() }
      w.finishWriting { done(w.status == .completed) }
    }
    if ex != nil { done(false) }
  }
  func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
    segs += 1; segBytes += segmentData.count
    segSeconds = segmentReport?.trackReports.first { $0.mediaType == .video }?.duration.seconds ?? 0
    // 0.14.2: confere o init — gravador com áudio cujo init não declara a trilha de som = tomada que não toca no servidor
    if segmentType == .initialization {
      let soun = segmentData.range(of: Data("soun".utf8)) != nil
      Diag.step("init-trilhas", ["audio_no_init": soun, "tem_audio": audio != nil, "pre_rolo": aPreRoll, "a": aOK, "bytes": segmentData.count], send: !soun && audio != nil)
    }
    onSegment?(segmentData)
  }
}

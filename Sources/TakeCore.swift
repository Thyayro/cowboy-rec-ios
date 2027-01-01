import AVFoundation
import CoreMedia
import Foundation

// 0.16.0 — COMEÇO E FIM DA TOMADA.
// Com a estabilização Extrema o quadro chega ~1,5 s DEPOIS de capturado; o microfone chega na hora. Medido na tomada de 22/12
// (0.14.10): imagem 0,00–3,67 s, som 1,50–5,23 s. Ou seja, em TODA gravação:
//   • começo: a imagem começa 1,5 s ANTES do toque, mas o som desse trecho já tinha passado (ninguém guardava) = 1,5 s mudo, e
//     o cabeçalho do MP4 saía sem a trilha de som (o 1º segundo não tinha amostra) — o vídeo travava no 1º segundo;
//   • fim: o PARAR jogava fora os quadros que ainda estavam sendo estabilizados = o último 1,5 s filmado ia pro lixo.
// Agora o app guarda sempre os últimos segundos do microfone (AudioRing) e a tomada só fecha quando chega o quadro do
// instante do toque (TakeWindow). Puro (sem UIKit): o teste do CI roda estas mesmas regras no Mac com o gravador de verdade.

/// Últimos segundos do microfone, com cópia própria (nunca segura memória da câmera). Uma fila só.
final class AudioRing {
  let seconds: Double
  private var items: [CMSampleBuffer] = []
  init(seconds: Double) { self.seconds = seconds }
  var count: Int { items.count }
  func add(_ own: CMSampleBuffer) {
    let t = CMSampleBufferGetPresentationTimeStamp(own).seconds
    // relógio voltou ou pulou (a sessão reabriu): o que estava guardado não emenda com o que vem agora
    if let l = items.last, case let d = t - CMSampleBufferGetPresentationTimeStamp(l).seconds, d < 0 || d > 1 { items.removeAll() }
    items.append(own)
    var n = 0
    while n < items.count - 1, t - CMSampleBufferGetPresentationTimeStamp(items[n]).seconds > seconds { n += 1 }
    if n > 0 { items.removeFirst(n) }
  }
  func snapshot() -> [CMSampleBuffer] { items }
  func clear() { items.removeAll() }
}

/// O que entra no arquivo e quando a tomada acaba (tudo no relógio dos quadros).
struct TakeWindow {
  private(set) var stopAt: Double?
  private(set) var audioUntil = 0.0
  mutating func stop(at t: Double) { if stopAt == nil { stopAt = t } }
  func takesVideo(_ pts: Double) -> Bool { stopAt.map { pts < $0 } ?? true }
  mutating func takesAudio(_ pts: Double, seconds: Double) -> Bool { audioUntil = max(audioUntil, pts + seconds); return stopAt.map { pts < $0 } ?? true }
  /// chegou o quadro do instante do toque; o som desse instante costuma estar aqui há tempo (tolerância de 0,25 s sem estabilização)
  func isOver(videoPTS: Double, now: Double) -> Bool {
    guard let s = stopAt, videoPTS >= s else { return false }
    return audioUntil >= s - 0.03 || now - s > 0.25
  }
}

/// Microfone trocado no meio da tomada (USB-C/Bluetooth ligado, desligado ou sem bateria) = outro formato de som. O gravador só
/// aceita o formato do começo: aqui o som novo é convertido pro formato da tomada em vez de derrubar a gravação.
final class AudioReformat {
  private let dst: AVAudioFormat, dstDesc: CMFormatDescription
  private var src: AVAudioFormat?, converter: AVAudioConverter?
  init(to desc: CMFormatDescription) { dst = AVAudioFormat(cmAudioFormatDescription: desc); dstDesc = desc }
  static func same(_ a: CMFormatDescription, _ b: CMFormatDescription) -> Bool {
    guard let x = CMAudioFormatDescriptionGetStreamBasicDescription(a)?.pointee, let y = CMAudioFormatDescriptionGetStreamBasicDescription(b)?.pointee else { return false }
    return x.mSampleRate == y.mSampleRate && x.mFormatID == y.mFormatID && x.mFormatFlags == y.mFormatFlags && x.mChannelsPerFrame == y.mChannelsPerFrame && x.mBitsPerChannel == y.mBitsPerChannel
  }
  func convert(_ s: CMSampleBuffer) -> CMSampleBuffer? {
    guard let f = CMSampleBufferGetFormatDescription(s) else { return nil }
    let inF = AVAudioFormat(cmAudioFormatDescription: f), n = CMSampleBufferGetNumSamples(s)
    if src != inF { src = inF; converter = AVAudioConverter(from: inF, to: dst) }
    guard n > 0, let converter, let input = AVAudioPCMBuffer(pcmFormat: inF, frameCapacity: AVAudioFrameCount(n)) else { return nil }
    input.frameLength = AVAudioFrameCount(n)
    guard CMSampleBufferCopyPCMDataIntoAudioBufferList(s, at: 0, frameCount: Int32(n), into: input.mutableAudioBufferList) == noErr else { return nil }
    let room = AVAudioFrameCount((Double(n) * dst.sampleRate / inF.sampleRate).rounded(.up)) + 256
    guard let out = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: room) else { return nil }
    var fed = false, err: NSError?
    let st = converter.convert(to: out, error: &err) { _, status in
      if fed { status.pointee = .noDataNow; return nil }
      fed = true; status.pointee = .haveData; return input
    }
    guard st != .error, out.frameLength > 0 else { return nil }
    return Self.sample(out, desc: dstDesc, at: CMSampleBufferGetPresentationTimeStamp(s))
  }
  static func sample(_ b: AVAudioPCMBuffer, desc: CMFormatDescription, at t: CMTime) -> CMSampleBuffer? {
    var out: CMSampleBuffer?
    guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: desc,
            sampleCount: CMItemCount(b.frameLength), sampleTimingEntryCount: 1,
            sampleTimingArray: [CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(b.format.sampleRate)), presentationTimeStamp: t, decodeTimeStamp: .invalid)],
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &out) == noErr, let out,
          CMSampleBufferSetDataBufferFromAudioBufferList(out, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: b.audioBufferList) == noErr else { return nil }
    return out
  }
}

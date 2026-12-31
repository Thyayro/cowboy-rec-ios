import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import UniformTypeIdentifiers

// LABORATÓRIO (não é teste de aprovação): por que o init do fMP4 sai sem a trilha de áudio no iPhone (3 de 3 tomadas desde a
// 0.14.2, sempre com 48 blocos de áudio já entregues = 1,024 s). Roda o AVAssetWriter de verdade no Mac do CI com câmera e
// microfone sintéticos e imprime, por configuração, as trilhas do init e de cada fragmento.

struct Cfg {
  var name: String
  var interval = 1.0            // 0 = indefinido + flushSegment manual
  var chunk = 0.0               // preferredMediaChunkDuration do áudio (0 = padrão)
  var realtime = true           // expectsMediaDataInRealTime nas duas entradas
  var pace = 1.0                // 1 = tempo real, 0 = o mais rápido possível
  var videoLate = 1.6           // atraso do quadro (estabilização Extrema) em relação ao microfone
  var keepPreRoll = true        // guarda o áudio que chegou antes do 1º quadro
  var seconds = 5.0
  var codec = AVVideoCodecType.h264
  var audioFirst = 0.0          // segura o 1º quadro até ter X s de áudio já entregue
  var firstFlush = 1.0          // 1º corte manual (s)
}

func boxes(_ d: Data) -> [(String, Range<Int>)] {
  var out: [(String, Range<Int>)] = [], i = d.startIndex
  while i + 8 <= d.endIndex {
    let n = d[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }, t = String(decoding: d[i + 4..<i + 8], as: UTF8.self)
    if n < 8 || i + n > d.endIndex { break }
    out.append((t, i + 8..<i + n)); i += n
  }
  return out
}
func u32(_ d: Data, _ i: Int) -> Int { d[i..<i + 4].reduce(0) { $0 << 8 | Int($1) } }
func tracksOfInit(_ d: Data) -> String {
  var t: [String] = []
  for (n, r) in boxes(d) where n == "moov" {
    for (n2, r2) in boxes(d[r]) where n2 == "trak" {
      for (n3, r3) in boxes(d[r2]) where n3 == "mdia" { for (n4, r4) in boxes(d[r3]) where n4 == "hdlr" { t.append(String(decoding: d[r4.lowerBound + 8..<r4.lowerBound + 12], as: UTF8.self)) } }
    }
  }
  return t.joined(separator: "+")
}
func tracksOfFragment(_ d: Data) -> String {
  var t: [String] = []
  for (n, r) in boxes(d) where n == "moof" {
    for (n2, r2) in boxes(d[r]) where n2 == "traf" {
      var id = 0, samples = 0
      for (n3, r3) in boxes(d[r2]) { if n3 == "tfhd" { id = u32(d, r3.lowerBound + 4) }; if n3 == "trun" { samples += u32(d, r3.lowerBound + 4) } }
      t.append("\(id):\(samples)")
    }
  }
  return t.joined(separator: ",")
}

final class Lab: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
  let c: Cfg
  var log: [String] = []
  var initTracks = "?", frags: [String] = [], aDelivered = 0, vDelivered = 0, t0 = Date()
  init(_ c: Cfg) { self.c = c }
  func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData d: Data, segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
    if segmentType == .initialization { initTracks = tracksOfInit(d); log.append(String(format: "init %dB [%@] aos %.2fs com a=%d v=%d", d.count, initTracks, Date().timeIntervalSince(t0), aDelivered, vDelivered)) }
    else { frags.append(tracksOfFragment(d)) }
  }
  static func frame(_ i: Int, _ w: Int, _ h: Int) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
    let p = pb!; CVPixelBufferLockBaseAddress(p, [])
    for pl in 0..<2 { let b = CVPixelBufferGetBaseAddressOfPlane(p, pl)!, n = CVPixelBufferGetBytesPerRowOfPlane(p, pl) * CVPixelBufferGetHeightOfPlane(p, pl); memset(b, pl == 0 ? Int32(40 + (i * 3) % 180) : 128, n) }
    CVPixelBufferUnlockBaseAddress(p, []); return p
  }
  static func video(_ i: Int, fps: Int32, w: Int, h: Int) -> CMSampleBuffer {
    let pb = frame(i, w, h); var f: CMVideoFormatDescription?; CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &f)
    var t = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: fps), presentationTimeStamp: CMTimeAdd(CMTime(value: 1000, timescale: 1), CMTime(value: CMTimeValue(i), timescale: fps)), decodeTimeStamp: .invalid)
    var s: CMSampleBuffer?; CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: f!, sampleTiming: &t, sampleBufferOut: &s); return s!
  }
  static func audio(_ i: Int, n: Int = 1024) -> CMSampleBuffer {
    var a = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
    var f: CMAudioFormatDescription?; CMAudioFormatDescriptionCreate(allocator: nil, asbd: &a, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &f)
    var b: CMBlockBuffer?; CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n * 4, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: n * 4, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &b)
    var pcm = [Int16](repeating: 0, count: n * 2); for k in 0..<n { let v = Int16(6000 * sin(Double(i * n + k) * 2 * .pi * 440 / 48000)); pcm[k * 2] = v; pcm[k * 2 + 1] = v }
    CMBlockBufferReplaceDataBytes(with: pcm, blockBuffer: b!, offsetIntoDestination: 0, dataLength: n * 4)
    var s: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: b!, formatDescription: f!, sampleCount: n, presentationTimeStamp: CMTimeAdd(CMTime(value: 1000, timescale: 1), CMTime(value: CMTimeValue(i * n), timescale: 48000)), packetDescriptions: nil, sampleBufferOut: &s); return s!
  }
  func run() -> String {
    let W = 1280, H = 720, fps: Int32 = 30
    let w = AVAssetWriter(contentType: UTType(AVFileType.mp4.rawValue) ?? .mpeg4Movie)
    w.outputFileTypeProfile = .mpeg4AppleHLS
    w.preferredOutputSegmentInterval = c.interval == 0 ? .indefinite : CMTime(seconds: c.interval, preferredTimescale: 600)
    w.delegate = self
    let v = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: c.codec, AVVideoWidthKey: W, AVVideoHeightKey: H, AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 3_000_000, AVVideoMaxKeyFrameIntervalDurationKey: 1.0, AVVideoExpectedSourceFrameRateKey: 30] as [String: Any]])
    let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256000])
    v.expectsMediaDataInRealTime = c.realtime; a.expectsMediaDataInRealTime = c.realtime
    if c.chunk > 0 { a.preferredMediaChunkDuration = CMTime(seconds: c.chunk, preferredTimescale: 48000) }
    w.add(v); w.add(a)
    // linha do tempo: o microfone entrega na hora; o quadro chega `videoLate` depois do horário dele
    let nV = Int(c.seconds * 30), nA = Int((c.seconds + 0.1) * 48000 / 1024)
    var iv = 0, ia = 0, started = false, waiting: [CMSampleBuffer] = []
    let origin = CMTime(value: 1000, timescale: 1)
    t0 = Date()
    var flushed = 0
    while iv < nV || ia < nA {
      let tv = iv < nV ? Double(iv) / 30 + c.videoLate : .infinity, ta = ia < nA ? Double(ia + 1) * 1024 / 48000 : .infinity
      let next = min(tv, ta)
      if c.pace > 0 { let d = next / c.pace - Date().timeIntervalSince(t0); if d > 0 { Thread.sleep(forTimeInterval: d) } }
      if ta <= tv {
        let s = Self.audio(ia); ia += 1
        if !started { if c.keepPreRoll { waiting.append(s) } }
        else { waiting.append(s) }
      } else {
        if !started {
          if Double(ia) * 1024 / 48000 < c.audioFirst { continue }
          w.initialSegmentStartTime = origin; guard w.startWriting() else { return "\(c.name): não começou \(String(describing: w.error))" }; w.startSession(atSourceTime: origin); started = true
        }
        let s = Self.video(iv, fps: fps, w: W, h: H)
        while !v.isReadyForMoreMediaData && w.status == .writing { usleep(1000) }
        if c.interval == 0 {
          let t = Double(iv) / 30
          if t >= c.firstFlush + Double(flushed) - 0.001 && iv > 0 {
            // o quadro seguinte tem de ser quadro-chave: pede ao codificador pelo anexo
            CMSetAttachment(s, key: kCMSampleBufferAttachmentKey_ForceKeyFrame, value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate)
            w.flushSegment(); flushed += 1
          }
        }
        if v.append(s) { vDelivered += 1 }
        iv += 1
      }
      if started { while let s = waiting.first, a.isReadyForMoreMediaData { waiting.removeFirst(); if a.append(s) { aDelivered += 1 } } }
    }
    v.markAsFinished(); a.markAsFinished()
    let sem = DispatchSemaphore(value: 0); w.finishWriting { sem.signal() }; _ = sem.wait(timeout: .now() + 20)
    return "\(initTracks.contains("soun") ? "OK  " : "RUIM") \(c.name)\n      \(log.joined(separator: " | "))\n      fragmentos (trilha:amostras) \(frags.prefix(6).joined(separator: "  ")) status=\(w.status.rawValue) \(w.error.map { "\($0)" } ?? "")"
  }
}

@main struct WriterLab {
  static func main() {
    var cfgs: [Cfg] = []
    cfgs.append(Cfg(name: "1 atual: 1 s, tempo real, quadro 1,6 s atrasado, com pré-rolo"))
    cfgs.append(Cfg(name: "2 sem atraso do quadro", videoLate: 0))
    cfgs.append(Cfg(name: "3 atraso 0,5 s", videoLate: 0.5))
    cfgs.append(Cfg(name: "4 intervalo 2 s", interval: 2))
    cfgs.append(Cfg(name: "5 trecho de áudio 0,25 s", chunk: 0.25))
    cfgs.append(Cfg(name: "6 entradas fora de tempo real", realtime: false))
    cfgs.append(Cfg(name: "7 o mais rápido possível", pace: 0))
    cfgs.append(Cfg(name: "8 flush manual a cada 1 s", interval: 0))
    cfgs.append(Cfg(name: "9 flush manual, 1º corte em 2 s", interval: 0, firstFlush: 2))
    cfgs.append(Cfg(name: "10 HEVC atual", codec: .hevc))
    cfgs.append(Cfg(name: "11 HEVC flush manual", interval: 0, codec: .hevc))
    cfgs.append(Cfg(name: "12 HEVC trecho de áudio 0,25 s", chunk: 0.25, codec: .hevc))
    cfgs.append(Cfg(name: "13 intervalo 1,2 s", interval: 1.2))
    cfgs.append(Cfg(name: "14 sem pré-rolo (0.14.1)", keepPreRoll: false))
    let q = DispatchQueue(label: "lab", attributes: .concurrent), g = DispatchGroup(), lock = NSLock()
    var out: [(Int, String)] = []
    let gate = DispatchSemaphore(value: 3)
    for (i, c) in cfgs.enumerated() {
      gate.wait(); g.enter()
      q.async { let r = Lab(c).run(); lock.lock(); out.append((i, r)); lock.unlock(); gate.signal(); g.leave() }
    }
    g.wait()
    for (_, r) in out.sorted(by: { $0.0 < $1.0 }) { print(r) }
  }
}

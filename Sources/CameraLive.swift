import Foundation
import QuartzCore

// 0.16.0 — O QUE MUDA RÁPIDO MORA FORA DA CÂMERA. Cada leitura do medidor de som (20×/s) e do cronômetro (4×/s) avisava o objeto
// inteiro da câmera e o iPhone refazia a tela toda, gravando ou não. Aqui cada pedaço da tela escuta só o que mostra.

/// medidor de som (pico por canal, dBFS) + média de 1 s pro relatório da câmera
final class AudioMeterModel: ObservableObject, @unchecked Sendable {
  @Published private(set) var levels: [Float] = [-80]
  @Published private(set) var holds: [Float] = [-80]
  @Published private(set) var clip = false
  private let lock = NSLock()
  private var sum = 0.0, count = 0, top: Float = 0, clips = 0
  private var last: (rms: Float, peak: Float) = (-80, -80)
  /// thread principal; só avisa a tela se a barra andou de verdade
  func show(_ l: [Float], _ h: [Float], _ c: Bool) {
    if l.count != levels.count || zip(l, levels).contains(where: { abs($0 - $1) > 0.4 }) { levels = l }
    if h.count != holds.count || zip(h, holds).contains(where: { abs($0 - $1) > 0.4 }) { holds = h }
    if c != clip { clip = c }
  }
  func feed(sum s: Double, count n: Int, peak: Float) {
    lock.lock(); sum += s; count += n; top = max(top, peak); if peak >= 0.989 { clips += 1 }; lock.unlock()
  }
  /// média e pico desde a última leitura (o relatório lê 1×/s)
  func second() -> (rms: Float, peak: Float) {
    lock.lock(); defer { lock.unlock() }
    guard count > 0 else { return (-80, -80) }
    let r = Float(20 * log10(max(1e-4, (sum / Double(count)).squareRoot()))), p = 20 * log10(max(1e-4, top))
    sum = 0; count = 0; top = 0; last = (r, p)
    return last
  }
  /// última leitura, sem zerar (estado ao vivo que vai pra VPS)
  var now: (rms: Float, peak: Float, clips: Int) { lock.lock(); defer { lock.unlock() }; return (last.rms, last.peak, clips) }
  func beginTake() { lock.lock(); clips = 0; lock.unlock() }
}

/// cronômetro, quadros perdidos e quanto ainda cabe
final class CameraLive: ObservableObject, @unchecked Sendable {
  @Published private(set) var seconds = 0
  @Published private(set) var dropped = 0
  @Published private(set) var minutesLeft = -1        // arquivo principal (-1 = ainda não medido)
  @Published private(set) var masterMinutes = -1      // mestre ProRes
  func begin() { if seconds != 0 { seconds = 0 }; if dropped != 0 { dropped = 0 } }
  func tick(_ elapsed: Double, _ drops: Int) { let s = Int(elapsed); if s != seconds { seconds = s }; if drops != dropped { dropped = drops } }
  func room(_ main: Int, _ master: Int) { if main != minutesLeft { minutesLeft = main }; if master != masterMinutes { masterMinutes = master } }
  var clock: String { Self.clock(seconds) }
  static func clock(_ s: Int) -> String { s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60) }
}

/// como está o mestre ProRes DESTA tomada (o selo da tela seguia a chave de Ajustes e ficava aceso mesmo com o mestre parado)
enum MasterState: Equatable {
  case off, ready, noSpace, recording, stopped(String)
  var on: Bool { self == .ready || self == .recording }
}

/// RELATÓRIO DA CÂMERA: uma linha por segundo ao lado da tomada (ISO, obturador, branco, lente, zoom, foco, calor, espaço, som).
/// É o "camera report" do cinema e o que o agente da VPS lê pra saber o que aconteceu em cada segundo.
final class CamLog: @unchecked Sendable {
  private let queue = DispatchQueue(label: "cowboy.camlog", qos: .utility)
  private let url: URL
  private var buffer = "", lines = 0
  init(url: URL) { self.url = url }
  func add(_ line: String) {
    queue.async { self.buffer += line + "\n"; self.lines += 1; if self.lines % 10 == 0 { self.flush() } }
  }
  private func flush() {
    guard !buffer.isEmpty else { return }
    let data = Data(buffer.utf8); buffer = ""
    if let h = try? FileHandle(forWritingTo: url) { defer { try? h.close() }; _ = try? h.seekToEnd(); try? h.write(contentsOf: data) }
    else { try? data.write(to: url) }
  }
  func close() { queue.sync { flush() } }
  static func line(t: Double, iso: Double, exposure: Double, wb: Double, tint: Double, lens: String, zoom: Double, focus: Double, heat: Int, pressure: Int, battery: Int, freeGB: Double, drops: Int, rms: Float, peak: Float) -> String {
    String(format: "{\"t\":%.1f,\"iso\":%.0f,\"exp\":%.5f,\"wb\":%.0f,\"tint\":%.0f,\"lens\":\"%@\",\"z\":%.2f,\"foc\":%.3f,\"heat\":%d,\"press\":%d,\"bat\":%.2f,\"free\":%.1f,\"drops\":%d,\"a\":[%.1f,%.1f]}",
      t, iso, exposure, wb, tint, lens, zoom, focus, heat, pressure, battery < 0 ? -1 : Double(battery) / 100, freeGB, drops, rms, peak)
  }
}

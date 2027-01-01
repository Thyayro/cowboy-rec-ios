#if targetEnvironment(simulator)
import CoreVideo
import Foundation
import SwiftUI

/// TELAS DE MENTIRA, SÓ NO SIMULADOR DO CI (o app do iPhone nem compila este arquivo): COWBOY_DEMO=<cena> abre o app num estado
/// conhecido e o CI fotografa. É como a gente ENXERGA o layout sem Mac e sem pedir teste pra ninguém. Lista em tools/cenas.txt.
enum Demo {
  static let scene = ProcessInfo.processInfo.environment["COWBOY_DEMO"] ?? ""
  static var on: Bool { !scene.isEmpty }
  /// cena com tela própria (as da câmera voltam nil e o app abre normal)
  @MainActor static func screen() -> AnyView? { hud(scene) ?? cinema(scene) ?? takes(scene) }
  @MainActor private static func cinema(_ s: String) -> AnyView? {
    switch s {
    case "cine-travar": return cineManual(.lock, manual: false, locked: true)
    case "cine-obturador": return cineManual(.shutter)
    case "cine-pisca": return cineManual(.shutter, shutter: 240)
    case "cine-iso": return cineManual(.iso, recording: true)
    case "cine-branco": return cineManual(.white)
    case "cine-foco": return cineManual(.focus)
    case "cine-deitado": return cineManual(nil, angle: 90)
    case "cine-corfalsa": return cineAssist(.falseColor)
    case "cine-estouro": return cineAssist(.clip, iso: 400)
    case "cine-histograma": return cineAssist(.off, histogram: true, iso: 400)
    case "cine-quente": return cineHot()
    default: return nil
    }
  }
  @MainActor private static func takes(_ s: String) -> AnyView? {
    switch s {
    case "tomadas": return tomadasLista()
    case "tomadas-nuvem": return tomadasNuvem()
    case "tomadas-semnet": return tomadasNuvem(offline: true)
    case "tomada-tocador": return tomadaTocador()
    case "tomada-log": return tomadaTocador(raw: true)
    case "tomada-cheia": return tomadaCheia()
    case "tomadas-miniatura": return tomadasMiniatura()
    default: return nil
    }
  }

  /// diário do aparelho de ponta a ponta contra o servidor de mentira (tools/diario.sh confere o que chegou)
  @MainActor private static func diary() {
    DeviceStatus.shared.start(); Diag.install(); Diag.onScreen(true)
    guard scene == "diario-a" else { return }
    for i in 0..<40 { Diag.step("teste", ["i": i]) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { for i in 40..<60 { Diag.step("teste", ["i": i]) } }
  }
  /// põe a câmera no estado da cena e liga a carta de teste na prévia
  @MainActor static func run(_ camera: NativeCamera) {
    if scene.hasPrefix("diario") { diary(); return }
    feed(camera.renderer)
    let stream = CloudStream.shared, device = DeviceStatus.shared
    switch scene {
    case "gravando":
      device.demo(freeGB: 88.4, battery: 64, charging: false, heat: 1, net: .wifi)
      camera.demo(recording: true, seconds: 754, master: .recording, minutes: 171, masterMinutes: 38)
    case "problema":
      device.demo(freeGB: 6.1, battery: 12, charging: false, heat: 2, net: .none)
      stream.demo(health: .offline, line: "sem internet, guardando no iPhone", pendingMB: 1240, diskMB: 1240, notice: "Sem internet há 4 min. A gravação continua inteira no iPhone e sobe sozinha quando a rede voltar.")
      camera.demo(recording: true, seconds: 3725, drops: 12, master: .stopped("sem espaço"), minutes: 9, masterMinutes: 0, mic: "AirPods", notice: "O microfone trocou no meio da tomada: agora é AirPods.")
    default:
      device.demo(freeGB: 88.4, battery: 64, charging: true, heat: 0, net: .wifi)
      camera.demo(recording: false, master: .ready, minutes: 171, masterMinutes: 38)
    }
  }

  // ---------------------------------------------------------------- carta de teste em Apple Log de 10 bits (x422, como a câmera entrega)
  // no comprimento do sensor (= altura na tela em pé): de −8 a +6 stops em volta do cinza 18%; no meio, seis cores; uma barra anda
  static func encode(_ r: Double) -> Double {
    let r0 = -0.05641088, rt = 0.01, c = 47.28711236, b = 0.00964052, g = 0.08550479, d = 0.69336945
    return r < r0 ? 0 : r < rt ? c * (r - r0) * (r - r0) : g * log2(r + b) + d
  }
  static func chart(_ width: Int = 1280, _ height: Int = 720, step: Int) -> CVPixelBuffer? {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pb)
    guard let pb else { return nil }
    CVPixelBufferLockBaseAddress(pb, []); defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    guard let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt16.self), let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt16.self) else { return nil }
    let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2, us = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
    let ramp = (0..<width).map { x in encode(0.18 * pow(2, -8 + 14 * Double(x) / Double(width - 1))) }
    let hues: [(Double, Double)] = [(-0.10, 0.18), (0.16, 0.04), (-0.12, -0.12), (0.12, -0.16), (-0.16, 0.02), (0.02, 0.14)]
    for j in 0..<height {
      let mid = j > height / 3 && j < height * 2 / 3
      for x in 0..<width {
        let bar = abs(x - (step * 12) % width) < 5 ? 0.75 : ramp[x]
        y[j * ys + x] = UInt16((64 + 876 * (mid ? encode(0.25) : bar)).rounded()) << 6
      }
      for x in 0..<width / 2 {
        let h = mid ? hues[min(5, x * 12 / width)] : (0, 0)
        uv[j * us + x * 2] = UInt16((512 + 896 * h.0).rounded()) << 6; uv[j * us + x * 2 + 1] = UInt16((512 + 896 * h.1).rounded()) << 6
      }
    }
    return pb
  }
  private static var timer: DispatchSourceTimer?
  private static func feed(_ renderer: PreviewRenderer) {
    var n = 0
    let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "demo.carta"))
    t.schedule(deadline: .now(), repeating: .milliseconds(200))
    t.setEventHandler { n += 1; if let b = chart(step: n) { let at = CACurrentMediaTime(); renderer.pushFast(b, pts: at); renderer.push(b, pts: at) } }
    timer = t; t.resume()
  }
}
#endif

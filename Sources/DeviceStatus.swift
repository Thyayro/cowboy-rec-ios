import Foundation
import Network
import UIKit

/// 0.16.0 — espaço, bateria, calor e rede do iPhone num lugar só, medidos FORA da fila dos quadros. A tela mostra, o gravador e o
/// mestre decidem por aqui (antes cada um perguntava ao iOS por conta própria, até no meio da gravação).
final class DeviceStatus: ObservableObject, @unchecked Sendable {
  static let shared = DeviceStatus()
  enum Net: String { case none, wifi, cell }
  @Published private(set) var freeGB = 0.0
  @Published private(set) var battery = -1        // 0–100; -1 = o iPhone não informou
  @Published private(set) var charging = false
  @Published private(set) var heat = 0            // 0 normal · 1 morno · 2 quente · 3 crítico
  @Published private(set) var net = Net.wifi
  @Published private(set) var lowPower = false

  private let lock = NSLock()
  private let work = DispatchQueue(label: "cowboy.device", qos: .utility)
  private let monitor = NWPathMonitor()
  private var free: Int64 = 0, path = Net.wifi, recording = false, timer: DispatchSourceTimer?, started = false
  private var netWatchers: [(Net, Net) -> Void] = []
  /// espaço a cada medida (fila própria): o gravador fecha a tomada antes de o disco acabar
  var onSpace: ((Int64) -> Void)?

  /// livre agora (bytes) — última medida, sem consultar o iOS
  var freeBytes: Int64 { lock.lock(); let f = free; lock.unlock(); return f > 0 ? f : measure(full: false) }
  var network: Net { lock.lock(); defer { lock.unlock() }; return path }
  static var heatNow: Int { ProcessInfo.processInfo.thermalState.rawValue }

  func start() {
    lock.lock(); let was = started; started = true; lock.unlock()
    guard !was else { return }
    DispatchQueue.main.async {
      UIDevice.current.isBatteryMonitoringEnabled = true
      let nc = NotificationCenter.default
      for n in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
        nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.readUI() }
      }
      self.readUI()
    }
    monitor.pathUpdateHandler = { [weak self] p in
      guard let self else { return }
      let now: Net = p.status != .satisfied ? .none : p.usesInterfaceType(.wifi) || p.usesInterfaceType(.wiredEthernet) ? .wifi : .cell
      self.lock.lock(); let old = self.path; self.path = now; let list = self.netWatchers; self.lock.unlock()
      if old != now { for f in list { f(old, now) }; DispatchQueue.main.async { self.net = now } }
    }
    monitor.start(queue: work)
    work.async { _ = self.measure(full: true) }
    schedule()
  }
  /// avisa quando a rede muda (antiga, nova) — o envio retoma na hora em vez de esperar a próxima tentativa
  func watchNetwork(_ f: @escaping (Net, Net) -> Void) { lock.lock(); netWatchers.append(f); lock.unlock() }
  /// gravando = mede a cada 2 s (leitura barata); parado = a cada 20 s
  func setRecording(_ on: Bool) { lock.lock(); let changed = recording != on; recording = on; lock.unlock(); if changed { schedule() } }
  func refresh() { work.async { _ = self.measure(full: true) } }

  private func schedule() {
    work.async {
      self.timer?.cancel()
      self.lock.lock(); let rec = self.recording; self.lock.unlock()
      let t = DispatchSource.makeTimerSource(queue: self.work), every = rec ? 2 : 20
      t.schedule(deadline: .now() + .seconds(every), repeating: .seconds(every), leeway: .milliseconds(rec ? 200 : 3000))
      t.setEventHandler { [weak self] in _ = self?.measure(full: !rec) }
      self.timer = t; t.resume()
    }
  }
  /// `full` também pergunta o espaço "importante" (consulta lenta); gravando basta o livre de verdade, que é o que acaba primeiro
  @discardableResult private func measure(full: Bool) -> Int64 {
    let home = URL(fileURLWithPath: NSHomeDirectory())
    let v = try? home.resourceValues(forKeys: full ? [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey] : [.volumeAvailableCapacityKey])
    let real = Int64(v?.volumeAvailableCapacity ?? 0), imp = full ? Int64(v?.volumeAvailableCapacityForImportantUsage ?? 0) : 0
    let now = real <= 0 ? imp : imp > 0 ? min(imp, real) : real
    guard now > 0 else { return 0 }
    lock.lock(); free = now; lock.unlock()
    let gb = Double(now) / 1e9
    DispatchQueue.main.async { if abs(self.freeGB - gb) > 0.05 { self.freeGB = gb } }
    onSpace?(now)
    return now
  }
  private func readUI() {   // thread principal
    let d = UIDevice.current, b = d.batteryLevel < 0 ? -1 : Int((d.batteryLevel * 100).rounded()), c = d.batteryState == .charging || d.batteryState == .full
    let h = Self.heatNow, lp = ProcessInfo.processInfo.isLowPowerModeEnabled
    if b != battery { battery = b }; if c != charging { charging = c }; if h != heat { heat = h }; if lp != lowPower { lowPower = lp }
  }
}

#if targetEnvironment(simulator)
extension DeviceStatus {   // fotos do CI (ver Demo.swift)
  @MainActor func demo(freeGB g: Double, battery b: Int, charging c: Bool, heat h: Int, net n: Net) { freeGB = g; battery = b; charging = c; heat = h; net = n }
}
#endif

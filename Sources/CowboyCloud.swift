import Foundation
import Observation
import SwiftUI
import WebKit
import AVFoundation
import Photos
import Network

final class CowboyNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    completionHandler(nil)
  }
}

@MainActor @Observable final class CowboyCloud {
  static let shared = CowboyCloud()
  #if targetEnvironment(simulator)
  /// só no simulador do CI: aponta pra um servidor de mentira (nada das fotos e testes chega na produção)
  static let origin = URL(string: ProcessInfo.processInfo.environment["COWBOY_ORIGIN"] ?? "https://cowboy-editor.ybguyl.easypanel.host")!
  #else
  static let origin = URL(string: "https://cowboy-editor.ybguyl.easypanel.host")!
  #endif
  // 0.11.8: a conta confirmada fica lembrada no aparelho. Sem internet o /api/me falha e antes isso zerava o email:
  // o app abria o login (que não carrega offline) e o botão de gravar não gravava. Agora só sai da conta quando o
  // SERVIDOR diz que o login acabou; falha de rede mantém a conta e a gravação vai pro armazenamento do iPhone.
  private static let ownerKey = "cowboyOwnerEmail", lastKey = "cowboyUltimaConta"
  var email: String? = UserDefaults.standard.string(forKey: CowboyCloud.ownerKey)
  /// de quem é a gravação: a conta aberta ou, com o login vencido, a última. O botão vermelho grava SEMPRE; o envio é que espera o login
  var owner: String? { email ?? UserDefaults.standard.string(forKey: Self.lastKey) }
  var offline = false
  var status = "Entre na conta Cowboy antes de gravar"
  // a rede voltou com o app aberto: reconfirma a conta e solta a fila guardada no iPhone
  @ObservationIgnored private let netMonitor = NWPathMonitor()
  init() {
    netMonitor.pathUpdateHandler = { path in
      guard path.status == .satisfied else { return }
      Task { @MainActor in
        let cloud = CowboyCloud.shared
        guard cloud.offline else { return }
        await cloud.refresh(); CloudStream.shared.kick()
      }
    }
    netMonitor.start(queue: DispatchQueue(label: "cowboy.net"))
  }
  private var cookie = ""
  var credential: String? { cookie.isEmpty ? nil : cookie }
  /// conta pra enviar agora (o iOS pode ter aberto o app escondido, sem passar pela tela: aí lê o login guardado)
  func cookieNow() async -> String? { if cookie.isEmpty { cookie = await Self.readCookie() }; return credential }
  private var busy = false
  private var queueRevision = 0
  private let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CowboyNativePending")
  struct Pending: Codable {
    var owner: String
    var cid: String
    var session: String?
    var take: String?
    var capture: NativeCaptureMetadata?
    var hasAR: Bool? = nil
  }
  enum CloudError: LocalizedError {
    case message(String), auth(String)
    var errorDescription: String? { switch self { case .message(let text), .auth(let text): return text } }
  }
  func checkCapacity() throws {
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
    let bytes = try files.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    guard bytes < 256 * 1024 * 1024 else { throw CloudError.message("Fila local cheia. Retome os envios antes de gravar") }
  }
  private static func readCookie() async -> String {
    let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
    return cookies.filter { $0.name == "ce_sess" && $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == Self.origin.host }.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
  }
  func refresh() async {
    cookie = await Self.readCookie()
    // app recém-aberto: o WebKit às vezes ainda não carregou os cookies — com conta lembrada, confere de novo antes de sair dela
    for _ in 0..<4 where cookie.isEmpty && email != nil { try? await Task.sleep(nanoseconds: 500_000_000); cookie = await Self.readCookie() }
    guard !cookie.isEmpty else { forget(); status = "Entre com a mesma conta usada no Rec web"; return }
    do {
      let me = try await request("/api/me", cookie: cookie, timeout: 10)
      guard let owner = me["email"] as? String, !owner.isEmpty else { throw CloudError.auth("Faça login no Cowboy") }
      email = owner; offline = false
      UserDefaults.standard.set(owner, forKey: Self.ownerKey); UserDefaults.standard.set(owner, forKey: Self.lastKey)
      status = "Conta: \(owner)"
      CloudStream.shared.resume(owner: owner)
      Task { await resume() }   // vídeos do modo antigo sobem por fora: antes a câmera esperava isso acabar pra voltar
    } catch CloudError.auth(let text) { forget(); status = text }
    catch {
      // sem internet / servidor fora: continua na conta lembrada, grava no iPhone e sobe quando a rede voltar
      offline = true
      if let owner = email { status = "Sem internet — gravando no iPhone (\(owner)); sobe sozinho quando a rede voltar" }
      else { status = error.localizedDescription }
      Diag.step("ios-offline-account", ["lembrada": email != nil, "erro": error.localizedDescription])
    }
  }
  private func forget() {
    if let e = email { UserDefaults.standard.set(e, forKey: Self.lastKey) }   // quem vem da 0.15.0 ainda não tem esta chave: sem ela o botão vermelho não gravava
    email = nil; offline = false
    UserDefaults.standard.removeObject(forKey: Self.ownerKey)
  }
  func enqueue(_ source: URL, owner: String?) throws {
    guard let owner else { throw CloudError.message("Entre na conta Cowboy antes de gravar") }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let cid = "native" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    let video = directory.appendingPathComponent(cid + ".mov")
    try FileManager.default.copyItem(at: source, to: video)
    let capture=(try? Data(contentsOf:source.appendingPathExtension("capture"))).flatMap { try? JSONDecoder().decode(NativeCaptureMetadata.self,from:$0) }
    let hasAR=FileManager.default.fileExists(atPath:source.appendingPathExtension("ar").path)
    do {
      if hasAR { try FileManager.default.copyItem(at:source.appendingPathExtension("ar"),to:directory.appendingPathComponent(cid+".ar.json")) }
      try save(Pending(owner: owner, cid: cid,capture:capture,hasAR:hasAR), at: directory.appendingPathComponent(cid + ".json"))
    }
    catch { try? FileManager.default.removeItem(at: video);try? FileManager.default.removeItem(at:directory.appendingPathComponent(cid+".ar.json")); throw error }
    queueRevision += 1
    status = "Vídeo salvo no iPhone; aguardando envio"
    Task { await resume() }
  }
  private func save(_ item: Pending, at url: URL) throws {
    try JSONEncoder().encode(item).write(to: url, options: .atomic)
  }
  func resume() async {
    guard !busy, let owner = email, !cookie.isEmpty else { return }
    busy = true
    defer { busy = false }
    let credential = cookie
    let revision = queueRevision
    do {
      let me = try await request("/api/me", cookie: credential)
      guard me["email"] as? String == owner else { throw CloudError.message("Conta mudou; entre novamente") }
      let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
      var failed: String?
      for metadata in files.filter({ $0.pathExtension == "json" && !$0.lastPathComponent.hasSuffix(".ar.json") }).sorted(by: { $0.path < $1.path }) {
       do {
        var item = try JSONDecoder().decode(Pending.self, from: Data(contentsOf: metadata))
        guard item.owner == owner else { continue }
        let video = directory.appendingPathComponent(item.cid + ".mov")
        if item.session == nil {
          let result = try await request("/api/rec/session", method: "POST", json: ["cid": item.cid, "title": "Câmera do iPhone", "device": "Cowboy Rec iOS AVFoundation", "source": ["type": "iphone", "model": "iPhone", "method": "native"]], cookie: credential)
          guard let id = result["session"] as? String else { throw CloudError.message("Resposta de sessão inválida") }
          item.session = id; try save(item, at: metadata)
        }
        if item.take == nil {
          let result = try await request("/api/rec/take", method: "POST", json: ["session": item.session!, "cid": item.cid, "label": item.capture?.lens ?? "Câmera do iPhone", "mime": "video/quicktime", "convert": item.capture?.convertRec709 == true ? "keep" : "none", "settings": item.capture?.settings ?? [:], "stabilization": ["enabled": false]], cookie: credential)
          guard let id = result["take"] as? String else { throw CloudError.message("Resposta de gravação inválida") }
          item.take = id; try save(item, at: metadata)
        }
        let size = try video.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let chunkSize = 8 * 1024 * 1024
        let count = (size + chunkSize - 1) / chunkSize
        guard count > 0 else { throw CloudError.message("Arquivo de vídeo vazio") }
        let receipt = try await request("/api/rec/take-status?take=\(item.take!)", cookie: credential)
        var next = receipt["next"] as? Int ?? receipt["chunks"] as? Int ?? 0
        guard next >= 0, next <= count else { throw CloudError.message("Recibo de envio inválido") }
        let handle = try FileHandle(forReadingFrom: video)
        defer { try? handle.close() }
        while next < count {
          while RecGate.recording { try await Task.sleep(nanoseconds: 2_000_000_000) }   // gravando, nada disputa com a câmera
          status = "Enviando vídeo: \(next + 1)/\(count)"
          try handle.seek(toOffset: UInt64(next * chunkSize))
          guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { throw CloudError.message("Não foi possível ler o vídeo") }
          let result = try await request("/api/rec/chunk?take=\(item.take!)&seq=\(next)", method: "PUT", data: data, cookie: credential)
          guard let acknowledged = result["next"] as? Int, acknowledged == next + 1 else { throw CloudError.message("Servidor não confirmou o trecho") }
          next = acknowledged
        }
        if item.hasAR == true {
          let data=try Data(contentsOf:directory.appendingPathComponent(item.cid+".ar.json"))
          let receipt=try await request("/api/rec/side?take=\(item.take!)&kind=ar",method:"PUT",data:data,cookie:credential)
          guard receipt["ok"] as? Bool == true else { throw CloudError.message("Servidor não confirmou as poses AR") }
        }
        let duration=try? await AVURLAsset(url:video).load(.duration)
        let milliseconds=duration.flatMap { $0.seconds.isFinite ? Int($0.seconds*1000) : nil } ?? 0
        let result = try await request("/api/rec/stop", method: "POST", json: ["take": item.take!, "chunks": count, "duration_ms": milliseconds, "reason": "iPhone AVFoundation"], cookie: credential)
        guard result["status"] as? String == "done", result["bytes"] as? Int == size else { throw CloudError.message("Servidor não confirmou o vídeo completo") }
        try FileManager.default.removeItem(at: metadata)
        try FileManager.default.removeItem(at: video)
        if item.hasAR == true { try? FileManager.default.removeItem(at:directory.appendingPathComponent(item.cid+".ar.json")) }
       } catch let e as CloudError {
         if case .auth = e { throw e }
         failed = e.localizedDescription   // um vídeo recusado não segura os outros (rede/login caídos param tudo, no catch de fora)
       } catch let e where !(e is URLError) { failed = e.localizedDescription }
      }
      status = failed.map { "Envio pendente: \($0). Toque em Retomar." } ?? "Envios concluídos · \(owner)"
      if queueRevision != revision { Task { await resume() } }
    } catch { status = "Envio pendente: \(error.localizedDescription). Toque em Retomar." }
  }
  private func request(_ path: String, method: String = "GET", json: [String: Any]? = nil, data: Data? = nil, cookie: String, timeout: TimeInterval? = nil) async throws -> [String: Any] {
    var request = URLRequest(url: URL(string: path, relativeTo: Self.origin)!.absoluteURL)
    if let timeout { request.timeoutInterval = timeout }
    request.httpMethod = method
    request.setValue(cookie, forHTTPHeaderField: "Cookie")
    request.setValue(json == nil ? "application/octet-stream" : "application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try json.map { try JSONSerialization.data(withJSONObject: $0) } ?? data
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    let session = URLSession(configuration: configuration, delegate: CowboyNoRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let (body, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw CloudError.message("Servidor sem resposta") }
    if http.statusCode == 401 || (300..<400).contains(http.statusCode) { throw CloudError.auth("Entre novamente na conta Cowboy pelo app") }
    let result = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    guard (200..<300).contains(http.statusCode), http.url?.host == Self.origin.host, let result else {
      throw CloudError.message(result?["error"] as? String ?? "Servidor retornou HTTP \(http.statusCode)")
    }
    return result
  }
}

enum CowboyPortal: String, Identifiable {
  case account, rec, library
  var id: String { rawValue }
  var title: String { self == .account ? "Conta Cowboy" : self == .library ? "Biblioteca da VPS" : "Rec completo" }
}

@MainActor @Observable final class CowboyPortalControl {
  weak var web: WKWebView?
  // download em andamento (0.10.7): antes o "Baixar" de 300–400 MB não mostrava nada até acabar = "não tá baixando"
  var downloadText: String?
  func canReturnToCamera() async -> Bool {
    guard let web else { return true }
    // Do not unload the full Rec while it is capturing or transmitting live.
    let value = try? await web.evaluateJavaScript("document.body.classList.contains('recording') || document.body.classList.contains('live')")
    return value as? Bool != true
  }
}

struct CowboyAccountView: UIViewRepresentable {
  var destination: CowboyPortal = .account
  var control: CowboyPortalControl
  func makeCoordinator() -> Coordinator { Coordinator(destination: destination, control: control) }
  func makeUIView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .default()
    config.allowsInlineMediaPlayback = true
    config.mediaTypesRequiringUserActionForPlayback = []
    if destination != .rec {
      // Biblioteca e Conta = SÓ a galeria da VPS. A página /rec ligava a câmera dela ao abrir e tomava a câmera do app (voltava
      // travada; visto de novo em 15/10 23:19 pela CONTA, que levava pro /rec completo). Nunca recebem câmera/microfone.
      let script = "try{if(navigator.mediaDevices){navigator.mediaDevices.getUserMedia=function(){return Promise.reject(Object.assign(new Error('câmera do app'),{name:'NotAllowedError'}))}}}catch(e){}"
      config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }
    let web = WKWebView(frame: .zero,configuration: config)
    control.web = web
    web.navigationDelegate = context.coordinator
    web.uiDelegate = context.coordinator
    web.isOpaque = false
    web.backgroundColor = .black
    web.scrollView.contentInsetAdjustmentBehavior = .never
    let path = destination == .account ? "login" : destination == .library ? "rec?galeria=1" : "rec"
    web.load(URLRequest(url: URL(string: path, relativeTo: CowboyCloud.origin)!.absoluteURL))
    return web
  }
  func updateUIView(_ uiView: WKWebView, context: Context) {}
  final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let destination: CowboyPortal
    let control: CowboyPortalControl
    private var downloads: [ObjectIdentifier: URL] = [:]
    private var watchers: [ObjectIdentifier: NSKeyValueObservation] = [:]
    init(destination: CowboyPortal, control: CowboyPortalControl) { self.destination=destination; self.control=control }
    @MainActor func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      Task { await CowboyCloud.shared.refresh() }
      if destination == .account, webView.url?.path != "/login" {
        // Login is shared with uploads; the same account sees its VPS recordings.
        if webView.url?.path != "/rec" { webView.load(URLRequest(url: URL(string: "rec?galeria=1", relativeTo: CowboyCloud.origin)!.absoluteURL)) }
      }
    }
    @MainActor func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
      let url = navigationAction.request.url
      guard url?.host == CowboyCloud.origin.host && url?.scheme == "https" || url?.scheme == "blob" else { decisionHandler(.cancel); return }
      decisionHandler(navigationAction.shouldPerformDownload ? .download : .allow)
    }
    @MainActor func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
      let attachment = (navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().contains("attachment") == true
      decisionHandler(attachment || !navigationResponse.canShowMIMEType ? .download : .allow)
    }
    @MainActor func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { watch(download) }
    @MainActor func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { watch(download) }
    @MainActor private func watch(_ download: WKDownload) {
      download.delegate=self
      control.downloadText = "Baixando…"
      let control = self.control
      watchers[ObjectIdentifier(download)] = download.progress.observe(\.completedUnitCount, options: [.new]) { p, _ in
        let done = Double(p.completedUnitCount) / 1_048_576, total = Double(p.totalUnitCount) / 1_048_576
        let text = p.totalUnitCount > 0 ? String(format: "Baixando %.0f%% · %.0f de %.0f MB", done / total * 100, done, total) : String(format: "Baixando %.0f MB", done)
        DispatchQueue.main.async { if control.downloadText?.hasPrefix("Baixando") ?? true { control.downloadText = text } }
      }
    }
    @MainActor func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
      let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      do {
        try FileManager.default.createDirectory(at: directory,withIntermediateDirectories: true)
        let file=directory.appendingPathComponent((suggestedFilename as NSString).lastPathComponent)
        downloads[ObjectIdentifier(download)]=file; completionHandler(file)
      } catch { completionHandler(nil) }
    }
    @MainActor func downloadDidFinish(_ download: WKDownload) {
      watchers.removeValue(forKey: ObjectIdentifier(download))?.invalidate()
      guard let file=downloads.removeValue(forKey: ObjectIdentifier(download)) else { control.downloadText = nil; return }
      // vídeo/foto vai DIRETO pra Fototeca (como o "Salvar" da câmera); sem permissão ou outro tipo = folha de compartilhar
      let ext = file.pathExtension.lowercased(), video = ["mp4", "mov", "m4v"].contains(ext), photo = ["jpg", "jpeg", "png", "heic"].contains(ext)
      guard video || photo else { share(file); return }
      control.downloadText = "Salvando na Fototeca…"
      let control = self.control
      PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
        guard st == .authorized || st == .limited else { DispatchQueue.main.async { control.downloadText = nil; self.share(file) }; return }
        PHPhotoLibrary.shared().performChanges({
          let opt = PHAssetResourceCreationOptions(); opt.shouldMoveFile = true
          PHAssetCreationRequest.forAsset().addResource(with: video ? .video : .photo, fileURL: file, options: opt)
        }) { ok, error in
          DispatchQueue.main.async {
            if ok { control.downloadText = "Salvo na Fototeca ✓"; DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if control.downloadText == "Salvo na Fototeca ✓" { control.downloadText = nil } } }
            else { control.downloadText = nil; Diag.step("download-photos-fail", ["erro": error?.localizedDescription ?? "?"]); self.share(file) }
          }
        }
      }
    }
    @MainActor private func share(_ file: URL) {
      control.downloadText = nil
      guard
        let scene=UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
        var controller=scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
      while let presented=controller.presentedViewController { controller=presented }
      controller.present(UIActivityViewController(activityItems: [file],applicationActivities: nil),animated: true)
    }
    @MainActor func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
      downloads.removeValue(forKey: ObjectIdentifier(download))
      watchers.removeValue(forKey: ObjectIdentifier(download))?.invalidate()
      control.downloadText = "Download interrompido — toque em Baixar de novo"
      Diag.step("download-fail", ["erro": error.localizedDescription])
      CowboyCloud.shared.status="Download interrompido: \(error.localizedDescription)"
    }
    @MainActor func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
      decisionHandler(origin.protocol == "https" && origin.host == CowboyCloud.origin.host ? .grant : .deny)
    }
    @MainActor func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
      if navigationAction.targetFrame == nil, let url=navigationAction.request.url, url.host == CowboyCloud.origin.host { webView.load(navigationAction.request) }
      return nil
    }
  }
}

import SwiftUI
import AVFoundation

struct NativeCameraSettings: View {
  @ObservedObject var camera: NativeCamera
  let configuringDisabled: Bool
  var body: some View {
    Group {
      Section("Estabilização") {
        Picker("Modo", selection: Binding(get: { camera.stabilizationChoice }, set: { camera.setStabilization($0) })) {
          Text("Desligada").tag(0); Text("Standard").tag(1); Text("Cinematic").tag(2); Text("Cinematic Extended").tag(3); Text("Extrema").tag(4)
        }.pickerStyle(.segmented).disabled(configuringDisabled)
        Text("Ativa agora (arquivo): \(NativeCamera.label(camera.activeMode))").font(.caption)
        Toggle("Tela leve (Log cru)", isOn: Binding(get: { camera.rawScreen }, set: { camera.setRawScreen($0) })).disabled(camera.masterMode)
        Text(camera.rawScreen ? "A tela mostra o Log cru (cinza, sem LUT, sem look, sem névoa) e cai pra 30 qps gravando — menos GPU e calor. O mestre ProRes e o arquivo não mudam e recebem todos os quadros." : "A tela mostra a cor final (Rec.709 + look). Pesa mais: usar só com o aparelho frio.").font(.caption2)
        Toggle("Prévia sem atraso", isOn: Binding(get: { camera.lightPreview }, set: { camera.setLightPreview($0) })).disabled(camera.masterMode)
        Text(camera.lightPreview ? "A tela mostra a câmera em tempo real com estabilização leve (como a câmera do iPhone): zoom e troca de lente na hora. O ARQUIVO sai com a estabilização escolhida acima, no mesmo enquadramento." : "A tela mostra exatamente o quadro do arquivo (estabilização forte), com o atraso dela — inclusive no zoom.").font(.caption2)
        if !camera.lightPreview {
          Toggle("Zoom na hora", isOn: Binding(get: { camera.zoomInstant }, set: { camera.setZoomInstant($0) }))
          Text(camera.zoomInstant ? "O zoom acompanha o dedo na hora. Ao parar, a escala ainda pode ajustar um pouco (a Extrema aplica o zoom com tempo variável). O arquivo não muda." : "A tela mostra exatamente o arquivo: zoom liso, sem ajuste nenhum ao parar — mas aparece ~0,5 s depois do dedo (o tempo da estabilização).").font(.caption2)
        }
        Text("Extrema = Cinematic Extended Enhanced do iOS 18 (o modo mais forte da Apple: segura caminhada e corrida, recorta mais as bordas e atrasa um pouco a prévia). A prévia mostra o quadro já estabilizado — o mesmo que vai pro arquivo. Se o formato não tiver o modo pedido, cai pro mais forte que ele aceita, sem baixar resolução nem fps.").font(.caption2)
      }
      Section("Efeitos e zoom") {
        Picker("Velocidade do zoom", selection: Binding(get: { camera.zoomSpeed }, set: { camera.setZoomSpeed($0) })) {
          ForEach(NativeCamera.zoomSpeeds.indices, id: \.self) { i in Text(NativeCamera.zoomSpeeds[i].label).tag(i) }
        }.pickerStyle(.segmented)
        Text("Velocidade do zoom ao tocar nas lentes (0,5 · 1 · 2 · 5), com speed ramp: arranca rápido, embala no meio e assenta no fim.").font(.caption2)
        Toggle("Desfoque de movimento", isOn: Binding(get: { camera.motionBlur }, set: { camera.setMotionBlur($0) }))
        if camera.motionBlur {
          Picker("Intensidade", selection: Binding(get: { camera.blurAngle }, set: { camera.setBlurAngle($0) })) {
            Text("Natural 180°").tag(180); Text("Forte 360°").tag(360); Text("Pesado 720°").tag(720)
          }.pickerStyle(.segmented)
          Picker("Aplicar", selection: Binding(get: { camera.fxRender }, set: { camera.setFXRender($0) })) {
            Text("Live").tag(false); Text("Render").tag(true)
          }.pickerStyle(.segmented).disabled(camera.recording)
          if camera.fxRender { Toggle("Ver como render (na tela)", isOn: Binding(get: { camera.previewAsRender }, set: { camera.setPreviewAsRender($0) })) }
          Text(camera.fxRender ? "Render: grava limpo (o iPhone trabalha menos) e a nuvem aplica o desfoque depois, com a mesma conta — o vídeo na galeria sai com o efeito. \"Ver como render\" mostra o rastro na tela enquanto grava." : "Live: o rastro entra na hora, na tela e no arquivo — só nos quadros com zoom ou movimento rápido (parado ou com a mão normal não gasta nada).").font(.caption2)
          Text("Rastro de câmera de cinema (obturador \(camera.blurAngle)°\(camera.blurAngle >= 720 ? ", pesado estilo After Effects" : "")): no zoom ele sai do centro; nos movimentos RÁPIDOS, na direção do giro (também girando no eixo). Movimento normal da mão não ganha rastro (nem gasta processador). O tremor que a estabilização tira não vira rastro, e de noite a própria exposição já borra (não soma).").font(.caption2)
          if !camera.bake709 { Text("Com o arquivo em Log (Rec.709 no iPhone desligado), o desfoque fica só na tela.").font(.caption2).foregroundStyle(.orange) }
        }
      }
      Section("Lente e formato reais") {
        Picker("Câmera", selection: Binding(get: { camera.lensID }, set: { camera.selectLens($0) })) {
          ForEach(camera.lenses) { lens in Text(lens.name).tag(lens.id) }
        }.disabled(configuringDisabled || camera.lenses.isEmpty)
        Picker("Resolução / FPS", selection: Binding(get: { camera.profileID }, set: { camera.selectProfile($0) })) {
          ForEach(camera.profiles) { profile in Text(profile.label).tag(profile.id) }
        }.disabled(configuringDisabled || camera.profiles.isEmpty)
        Text("Padrão: traseira automática (0,5× · 1× · 2× · 5× com zoom contínuo, trocando de lente sozinha como a câmera do iPhone). \"Só a principal\" trava numa lente.").font(.caption2)
      }
      Section("Cor") {
        Toggle("Apple Log", isOn: Binding(get: { camera.logEnabled }, set: { camera.setLog($0) })).disabled(configuringDisabled || !camera.logAvailable)
        if !camera.logAvailable { Text("Apple Log não aparece nesta lente/formato (\(camera.formatLabel)). Só iPhone Pro grava Log.").font(.caption2) }
        Toggle("HDR (HLG)", isOn: Binding(get: { camera.hdrEnabled }, set: { camera.setHDR($0) })).disabled(configuringDisabled || !camera.hdrAvailable || camera.logEnabled)
        Toggle("Prévia em Rec.709 (LUT do Log)", isOn: Binding(get: { !camera.rawLog && !camera.rawScreen }, set: { camera.setRawLog(!$0); camera.setRawScreen(!$0) })).disabled(!(camera.logEnabled || camera.hdrEnabled) || camera.masterMode)
        if camera.rawScreen { Text("Tela leve: a tela mostra o Log cru (cinza) pra não esquentar. O mestre e o arquivo não mudam.").font(.caption2) }
        Toggle("Arquivo final em Rec.709 + look", isOn: $camera.bake709).disabled(configuringDisabled)
        Text(camera.bake709 ? "Ligado: cada quadro do Log real (10 bits) é convertido no iPhone pela curva oficial do Apple Log pra Rec.709 e recebe o look escolhido. O arquivo que sobe já é o final, sem esperar a VPS." : "Desligado: sobe o Apple Log original (10 bits) pra colorir; a VPS faz a cópia Rec.709 + look depois.").font(.caption2)
        Toggle("Cópia Rec.709 na VPS (guarda o Log)", isOn: $camera.convertRec709).disabled(configuringDisabled || camera.bake709)
        Picker("Codec", selection: Binding(get: { camera.codec }, set: { camera.setCodec($0) })) {
          ForEach(camera.codecs, id: \.self) { codec in Text(codec == "hvc1" ? "HEVC" : codec == "avc1" ? "H.264" : codec).tag(codec) }
        }.disabled(configuringDisabled || camera.hdrEnabled || camera.logEnabled)
      }
      ProResSettingsSection(recording: camera.recording, onMaster: { camera.setMasterMode($0) })
      Section("Foco e luz") {
        Toggle("Travar luz e cor", isOn: Binding(get: { camera.colorLocked }, set: { camera.lockColor($0) })).disabled(!camera.ready)
        Toggle("Lanterna", isOn: Binding(get: { camera.torchEnabled }, set: { camera.setTorch($0) })).disabled(!camera.ready || !camera.torchAvailable)
        Toggle("Foco manual", isOn: Binding(get: { camera.manualFocus }, set: { camera.setFocus($0) })).disabled(!camera.ready || !camera.focusAvailable)
        if camera.manualFocus {
          Slider(value: Binding(get: { camera.lensPosition }, set: { camera.setFocus(true, position: $0) }), in: 0...1)
        }
        Text("Toque na imagem para focar e medir a luz naquele ponto.").font(.caption2)
        Toggle("ISO / obturador manuais", isOn: Binding(get: { camera.manualExposure }, set: { camera.setExposure($0) })).disabled(!camera.ready || !camera.exposureAvailable)
        if camera.manualExposure {
          Text(verbatim: "ISO \(Int(camera.iso)) · 1/\(Int(camera.shutter)) s").font(.caption).monospacedDigit()
          Slider(value: Binding(get: { max(camera.minISO, min(camera.maxISO, camera.iso)) }, set: { camera.setExposure(true, iso: $0) }), in: camera.minISO...max(camera.minISO + 1, camera.maxISO))
          Slider(value: Binding(get: { max(camera.minShutter, min(camera.maxShutter, camera.shutter)) }, set: { camera.setExposure(true, shutter: $0) }), in: camera.minShutter...max(camera.minShutter + 1, camera.maxShutter))
        } else {
          Text(String(format: "Compensação: %+.1f EV", camera.exposureBias)).font(.caption)
          Slider(value: Binding(get: { camera.exposureBias }, set: { camera.setExposureBias($0) }), in: camera.minExposureBias...max(camera.minExposureBias + 0.1, camera.maxExposureBias)).disabled(!camera.ready || camera.colorLocked)
        }
        Toggle("Balanço de branco manual", isOn: Binding(get: { camera.manualWhiteBalance }, set: { camera.setWhiteBalance($0) })).disabled(!camera.ready || !camera.whiteBalanceAvailable)
        if camera.manualWhiteBalance {
          Text(verbatim: "\(Int(camera.temperature)) K").font(.caption)
          Slider(value: Binding(get: { max(2000, min(10000, camera.temperature)) }, set: { camera.setWhiteBalance(true, temperature: $0) }), in: 2000...10000)
        }
        Text(camera.status).font(.caption2)
      }
    }
  }
}

import SwiftUI

/// Native settings sheet wired directly to WarningEngine.
@MainActor
struct WalkingSettingsSheet: View {
    @ObservedObject var engine: WarningEngine
    @Binding var isPresented: Bool
    var versionText: String
    var onOpenMap: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var cloudURLText = CloudGaussianClient.shared.serverURL
    @State private var cloudTokenText = CloudGaussianClient.shared.token
    @State private var cloudModelText = CloudGaussianClient.shared.depthModel
    @State private var diagnosticsOpen = false

    private var cloudURLIsJupyter: Bool {
        CloudGaussianClient.looksLikeJupyterSecret(cloudURLText)
    }

    private var cloudURLIsJupyterTransport: Bool {
        CloudGaussianClient.isJupyterURL(cloudURLText)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    groupCard("偵測") {
                        Toggle(isOn: Binding(
                            get: { engine.pipEnabled },
                            set: { engine.setPiPEnabled($0) })) {
                            labeled("子母畫面 / PiP", engine.pipStatusText)
                        }
                        .tint(WalkingTheme.action)
                        Toggle(isOn: $engine.soundOn) {
                            labeled("警告聲音", engine.soundOn ? "開啟" : "關閉")
                        }
                        .tint(WalkingTheme.action)
                        Toggle(isOn: $engine.vibrationOn) {
                            labeled("震動", engine.vibrationOn ? "開啟" : "關閉")
                        }
                        .tint(WalkingTheme.action)
                        Toggle(isOn: $engine.previewOn) {
                            labeled("預覽小窗", engine.previewOn ? "開啟" : "關閉")
                        }
                        .tint(WalkingTheme.action)
                    }

                    groupCard("雲端深度") {
                        Toggle(isOn: Binding(
                            get: { engine.cloudGaussianEnabled },
                            set: { engine.setCloudGaussianEnabled($0) })) {
                            labeled("雲端高斯障礙警告（上傳畫面）",
                                    engine.cloudGaussianEnabled ? "開啟" : "關閉")
                        }
                        .tint(WalkingTheme.action)
                        Toggle(isOn: Binding(
                            get: { CloudGaussianClient.shared.memoryEnabled },
                            set: { CloudGaussianClient.shared.memoryEnabled = $0 })) {
                            labeled("記憶障礙（前10後10m，只顯示）",
                                    CloudGaussianClient.shared.memoryEnabled ? "開啟" : "關閉")
                        }
                        .tint(WalkingTheme.action)
                        cloudURLField
                        Picker("雲端深度模型", selection: $cloudModelText) {
                            Text("DA3").tag("da3")
                            Text("DepthPro2").tag("depthpro2")
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: cloudModelText) { _, v in
                            CloudGaussianClient.shared.depthModel = v
                        }
                        SecureField("token（可空）", text: $cloudTokenText)
                            .textFieldStyle(.roundedBorder)
                            .disabled(cloudURLIsJupyterTransport)
                            .opacity(cloudURLIsJupyterTransport ? 0.45 : 1)
                            .onChange(of: cloudTokenText) { _, v in
                                CloudGaussianClient.shared.token = v
                            }
                        Text(cloudURLIsJupyterTransport
                             ? "Jupyter 模式：token 不用填（認證在 URL 的 JWT 內），此欄忽略。"
                             : "原版 wss 模式：token 可空，依伺服器設定填寫。")
                            .font(.walking(13))
                            .foregroundStyle(WalkingTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    groupCard("導航 / 地圖") {
                        Button(action: onOpenMap) {
                            HStack {
                                labeled("導航 / 地圖",
                                        "開啟互動地圖、位置與步行導航")
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(WalkingTheme.muted)
                            }
                        }
                        .buttonStyle(.plain)
                        Toggle(isOn: Binding(
                            get: { engine.radarMapEnabled },
                            set: { engine.radarMapEnabled = $0 })) {
                            labeled("雷達地圖（Apple 地圖）",
                                    engine.mapStatusText)
                        }
                        .tint(WalkingTheme.action)
                        if engine.navigation.isActive {
                            Button("停止導航") {
                                engine.navigation.endNavigation()
                            }
                            .font(.walking(16, weight: .semibold))
                            .foregroundStyle(WalkingTheme.danger)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                    }

                    groupCard("步速") {
                        HStack {
                            Text("步行速度")
                                .font(.walking(17, weight: .semibold))
                            Spacer()
                            Text(String(format: "%.1f m/s", engine.walkSpeed))
                                .font(.walking(17, weight: .semibold))
                                .monospacedDigit()
                                .contentTransition(
                                    .numericText(countsDown: false))
                        }
                        Slider(value: $engine.walkSpeed, in: 0.6...2.2, step: 0.1)
                            .tint(WalkingTheme.action)
                    }

                    groupCard("診斷") {
                        DisclosureGroup(isExpanded: $diagnosticsOpen) {
                            VStack(alignment: .leading, spacing: 6) {
                                diagLine("版本", versionText)
                                diagLine("幀率",
                                         String(format: "%.0f fps", engine.fps))
                                diagLine("傾角",
                                         String(format: "%.0f°", engine.tiltDeg))
                                diagLine("背景相機",
                                         engine.backgroundCameraDiag.isEmpty
                                         ? "—" : engine.backgroundCameraDiag)
                                if !engine.degradedReasons.isEmpty {
                                    ForEach(engine.degradedReasons, id: \.self) {
                                        Text("• \($0)")
                                            .font(.walking(13))
                                            .foregroundStyle(WalkingTheme.secondary)
                                    }
                                }
                            }
                            .padding(.top, 8)
                        } label: {
                            Text("診斷資訊")
                                .font(.walking(17, weight: .semibold))
                                .foregroundStyle(WalkingTheme.ink)
                        }
                        .tint(WalkingTheme.action)
                    }
                }
                .padding(16)
            }
            .background(WalkingTheme.canvas)
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { isPresented = false }
                        .font(.walking(17, weight: .semibold))
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .animation(ExpressiveMotion.resolved(
            ExpressiveMotion.spatial, reduceMotion: reduceMotion),
                   value: diagnosticsOpen)
        .onDisappear {
            engine.webSettingsOpen = false
        }
    }

    @ViewBuilder
    private var cloudURLField: some View {
        Group {
            if cloudURLIsJupyterTransport {
                SecureField("Jupyter proxy URL（已遮罩）",
                            text: $cloudURLText)
            } else if cloudURLIsJupyter {
                SecureField("雲端 URL（已遮罩，含疑似 JWT）",
                            text: $cloudURLText)
            } else {
                TextField("wss://伺服器/ws 或 Jupyter proxy URL",
                          text: $cloudURLText)
            }
        }
        .textFieldStyle(.roundedBorder)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onChange(of: cloudURLText) { _, v in
            CloudGaussianClient.shared.serverURL = v
        }
        Text("傳輸切換：填 wss:// 走原版協議；貼 Kaggle Jupyter proxy URL（含 session JWT，須 https 或 wss，明文 http/ws 被 ATS 擋）自動走 Jupyter transport，幀與結果格式不變。Jupyter URL 遮罩顯示並存入 Keychain（不進一般設定明文）；要換新 URL 全選貼上覆蓋，改完自動斷線重連。JWT 於 session 結束即失效，屆時需重貼新 URL；URL 等同 kernel 執行權，勿外流。")
            .font(.walking(12))
            .foregroundStyle(WalkingTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func groupCard<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.walking(13, weight: .semibold))
                .foregroundStyle(WalkingTheme.muted)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WalkingTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(WalkingTheme.hairline, lineWidth: 1)
        }
    }

    private func labeled(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.walking(17, weight: .semibold))
                .foregroundStyle(WalkingTheme.ink)
            Text(subtitle)
                .font(.walking(13))
                .foregroundStyle(WalkingTheme.muted)
                .lineLimit(2)
        }
    }

    private func diagLine(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(key)
                .font(.walking(13, weight: .semibold))
                .foregroundStyle(WalkingTheme.muted)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.walking(13))
                .monospacedDigit()
                .foregroundStyle(WalkingTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

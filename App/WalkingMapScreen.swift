import MapKit
import SwiftUI

/// 設定裡開啟的地圖／導航全螢幕。MapKit 互動地圖、使用者
/// 位置與朝向，加上既有步行導航搜尋與控制。關閉後回到 HUD。
@MainActor
struct WalkingMapScreen: View {
    @ObservedObject var manager: NavigationManager
    @ObservedObject var engine: WarningEngine
    var onClose: () -> Void
    var onEmergencyStop: () -> Void

    @State private var query = ""
    @State private var position: MapCameraPosition = .userLocation(
        followsHeading: true, fallback: .automatic)

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Map(position: $position) {
                    UserAnnotation()
                    if manager.displayRoute.count >= 2 {
                        MapPolyline(coordinates: manager.displayRoute)
                            .stroke(WalkingTheme.action, lineWidth: 5)
                    }
                }
                .mapStyle(.standard(elevation: .realistic))
                .mapControls {
                    MapUserLocationButton()
                    MapCompass()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("互動地圖")

                controls
            }
            .background(WalkingTheme.canvas)
            .navigationTitle("導航 / 地圖")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉", action: onClose)
                        .font(.walking(17, weight: .semibold))
                }
            }
        }
        .preferredColorScheme(.light)
        .onAppear {
            manager.beginSearchSession()
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if engine.isRunning {
                Button(action: onEmergencyStop) {
                    Text("緊急停止偵測")
                        .font(.walking(16, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .foregroundStyle(.white)
                .background(WalkingTheme.dangerFill)
                .clipShape(Capsule())
            }
            if !manager.gpsStatusText.isEmpty {
                Text(manager.gpsStatusText)
                    .font(.walking(13, weight: .semibold))
                    .foregroundStyle(WalkingTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if manager.isActive {
                HStack(spacing: 10) {
                    Text(manager.arrowText)
                        .font(.walking(28, weight: .bold))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(manager.instructionText.isEmpty
                             ? manager.destinationName
                             : manager.instructionText)
                            .font(.walking(16, weight: .semibold))
                        Text(manager.statusText)
                            .font(.walking(13))
                            .foregroundStyle(WalkingTheme.muted)
                    }
                    Spacer()
                    Button("結束導航") { manager.endNavigation() }
                        .font(.walking(15, weight: .semibold))
                }
            }
            TextField("目的地（地點或地址）", text: $query)
                .font(.walking(17))
                .padding(.horizontal, 14)
                .frame(minHeight: 46)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .onChange(of: query) { _, value in
                    manager.updateQuery(value)
                }
                .onSubmit { manager.searchAndStart(query: query) }
            ForEach(manager.suggestions.prefix(4)) { suggestion in
                Button {
                    manager.selectSuggestion(id: suggestion.id)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(suggestion.title)
                            .font(.walking(16, weight: .semibold))
                            .foregroundStyle(WalkingTheme.ink)
                        if !suggestion.subtitle.isEmpty {
                            Text(suggestion.subtitle)
                                .font(.walking(12))
                                .foregroundStyle(WalkingTheme.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Button {
                manager.searchAndStart(query: query)
            } label: {
                Text("搜尋並開始導航")
                    .font(.walking(16, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 46)
            }
            .foregroundStyle(.white)
            .background(WalkingTheme.action)
            .clipShape(Capsule())
            .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Toggle("語音轉彎提示", isOn: $manager.voiceEnabled)
                .font(.walking(15, weight: .semibold))
                .tint(WalkingTheme.action)
            Toggle(isOn: Binding(
                get: { engine.radarMapEnabled },
                set: { engine.radarMapEnabled = $0 })) {
                Text("雷達地圖（Apple 地圖）")
                    .font(.walking(15, weight: .semibold))
            }
            .tint(WalkingTheme.action)
        }
        .padding(16)
        .background(WalkingTheme.canvas)
    }
}

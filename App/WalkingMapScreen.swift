import CoreLocation
import MapKit
import SwiftUI
import UIKit

/// 設定裡開啟的地圖／導航全螢幕。用 MKMapView 而不是 SwiftUI Map，
/// 避免 iOS 18 上相機或圖磚空白。
@MainActor
struct WalkingMapScreen: View {
    @ObservedObject var manager: NavigationManager
    @ObservedObject var engine: WarningEngine
    var onClose: () -> Void
    var onEmergencyStop: () -> Void

    @State private var query = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                WalkingMKMapView(
                    route: manager.displayRoute,
                    latitude: manager.userLatitude,
                    longitude: manager.userLongitude)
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
        ScrollView {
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
                    if manager.gpsNeedsSettings {
                        Button("開啟系統設定") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .font(.walking(15, weight: .semibold))
                    }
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
                    }
                    Button("停止導航") { manager.endNavigation() }
                        .font(.walking(16, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(.white)
                        .background(WalkingTheme.dangerFill)
                        .clipShape(Capsule())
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
            }
            .padding(16)
        }
        .frame(maxHeight: 280)
        .background(WalkingTheme.canvas)
    }
}

/// iOS 18 上較穩的地圖宿主：標準地圖、使用者位置、朝向與藍色路線。
private struct WalkingMKMapView: UIViewRepresentable {
    var route: [CLLocationCoordinate2D]
    var latitude: Double?
    var longitude: Double?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView(frame: .zero)
        map.delegate = context.coordinator
        map.preferredConfiguration = MKStandardMapConfiguration(
            elevationStyle: .realistic)
        map.showsUserLocation = true
        map.showsCompass = true
        map.userTrackingMode = .followWithHeading
        map.isRotateEnabled = true
        map.isPitchEnabled = false
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        map.showsUserLocation = true
        if map.userTrackingMode != .followWithHeading {
            map.userTrackingMode = .followWithHeading
        }
        let signature = route.map {
            String(format: "%.5f,%.5f", $0.latitude, $0.longitude)
        }.joined(separator: ";")
        if context.coordinator.routeSignature != signature {
            context.coordinator.routeSignature = signature
            map.removeOverlays(map.overlays)
            if route.count >= 2 {
                var coords = route
                let line = MKPolyline(coordinates: &coords, count: coords.count)
                map.addOverlay(line)
                map.setVisibleMapRect(
                    line.boundingMapRect,
                    edgePadding: UIEdgeInsets(top: 48, left: 36, bottom: 48, right: 36),
                    animated: true)
            } else if let latitude, let longitude {
                let center = CLLocationCoordinate2D(
                    latitude: latitude, longitude: longitude)
                map.setRegion(
                    MKCoordinateRegion(
                        center: center,
                        latitudinalMeters: 600,
                        longitudinalMeters: 600),
                    animated: false)
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var routeSignature = ""

        func mapView(_ mapView: MKMapView,
                     rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let line = overlay as? MKPolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let renderer = MKPolylineRenderer(polyline: line)
            renderer.strokeColor = UIColor(red: 0.04, green: 0.52, blue: 1, alpha: 1)
            renderer.lineWidth = 6
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }
    }
}

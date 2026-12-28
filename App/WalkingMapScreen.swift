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
/// 追蹤模式只能在地圖已入窗且尺寸有效後設定，避免 VectorKit
/// 在 makeUIView / 零 frame 階段踩到未就緒的內部畫布。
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
        map.isRotateEnabled = true
        map.isPitchEnabled = false
        map.setRegion(Self.initialRegion(latitude: latitude,
                                         longitude: longitude),
                      animated: false)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        map.showsUserLocation = true
        let coordinator = context.coordinator
        coordinator.applyTrackingIfReady(map)
        if map.window == nil || map.bounds.width <= 1 || map.bounds.height <= 1 {
            DispatchQueue.main.async {
                coordinator.applyTrackingIfReady(map)
            }
        }
        let validRoute = route.filter(Self.isUsableCoordinate)
        let signature = validRoute.map {
            String(format: "%.5f,%.5f", $0.latitude, $0.longitude)
        }.joined(separator: ";")
        if context.coordinator.routeSignature != signature {
            context.coordinator.routeSignature = signature
            map.removeOverlays(map.overlays)
            if validRoute.count >= 2 {
                var coords = validRoute
                let line = MKPolyline(coordinates: &coords, count: coords.count)
                map.addOverlay(line)
                let rect = line.boundingMapRect
                if !rect.isNull, rect.size.width.isFinite, rect.size.height.isFinite,
                   rect.size.width > 0 || rect.size.height > 0 {
                    map.setVisibleMapRect(
                        rect,
                        edgePadding: UIEdgeInsets(top: 48, left: 36, bottom: 48, right: 36),
                        animated: false)
                }
            } else if let latitude, let longitude,
                      Self.isUsableCoordinate(
                        CLLocationCoordinate2D(latitude: latitude,
                                               longitude: longitude)) {
                map.setRegion(
                    Self.initialRegion(latitude: latitude,
                                       longitude: longitude),
                    animated: false)
            } else if !context.coordinator.didSetFallbackRegion {
                context.coordinator.didSetFallbackRegion = true
                map.setRegion(
                    Self.initialRegion(latitude: nil, longitude: nil),
                    animated: false)
            }
        }
        if validRoute.count < 2,
           let latitude, let longitude,
           Self.isUsableCoordinate(
            CLLocationCoordinate2D(latitude: latitude,
                                   longitude: longitude)) {
            let centerKey = String(format: "%.4f,%.4f", latitude, longitude)
            if context.coordinator.centerSignature != centerKey {
                context.coordinator.centerSignature = centerKey
                map.setRegion(
                    Self.initialRegion(latitude: latitude,
                                       longitude: longitude),
                    animated: false)
            }
        }
    }

    private static func initialRegion(
        latitude: Double?, longitude: Double?
    ) -> MKCoordinateRegion {
        let fallback = CLLocationCoordinate2D(
            latitude: 25.0330, longitude: 121.5654)
        let center: CLLocationCoordinate2D
        if let latitude, let longitude,
           isUsableCoordinate(
            CLLocationCoordinate2D(latitude: latitude,
                                   longitude: longitude)) {
            center = CLLocationCoordinate2D(
                latitude: latitude, longitude: longitude)
        } else {
            center = fallback
        }
        return MKCoordinateRegion(
            center: center,
            latitudinalMeters: 600,
            longitudinalMeters: 600)
    }

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        map.userTrackingMode = .none
        map.showsUserLocation = false
        map.delegate = nil
        coordinator.routeSignature = ""
    }

    private static func isUsableCoordinate(
        _ coordinate: CLLocationCoordinate2D
    ) -> Bool {
        CLLocationCoordinate2DIsValid(coordinate)
            && coordinate.latitude.isFinite
            && coordinate.longitude.isFinite
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var routeSignature = ""
        var didSetFallbackRegion = false
        var centerSignature = ""

        func applyTrackingIfReady(_ map: MKMapView) {
            guard map.window != nil,
                  map.bounds.width > 1,
                  map.bounds.height > 1 else { return }
            let desired: MKUserTrackingMode =
                CLLocationManager.headingAvailable()
                ? .followWithHeading : .follow
            if map.userTrackingMode != desired {
                map.setUserTrackingMode(desired, animated: false)
            }
        }

        func mapViewDidFinishLoadingMap(_ mapView: MKMapView) {
            applyTrackingIfReady(mapView)
        }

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

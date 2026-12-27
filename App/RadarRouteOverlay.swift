import CoreLocation
import SwiftUI

/// 把步行路線投到既有 v2.08 雷達相機上。不改雷達建模、
/// 距離圈或障礙繪製，只在同一套投影上疊藍色路線。
enum RadarRouteOverlay {
    static func draw(
        context: GraphicsContext,
        size: CGSize,
        route: [CLLocationCoordinate2D],
        userLat: Double?,
        userLon: Double?,
        headingDeg: Double
    ) {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 1, size.height > 1,
              route.count >= 2,
              let userLat, let userLon,
              userLat.isFinite, userLon.isFinite,
              headingDeg.isFinite,
              CLLocationCoordinate2DIsValid(
                CLLocationCoordinate2D(latitude: userLat,
                                       longitude: userLon))
        else { return }
        let cam = RadarV208.makeCamera(width: size.width, height: size.height)
        let heading = headingDeg * .pi / 180
        guard heading.isFinite else { return }
        var ahead: [CGPoint] = []
        var behind: [CGPoint] = []
        for coordinate in route {
            guard coordinate.latitude.isFinite,
                  coordinate.longitude.isFinite,
                  CLLocationCoordinate2DIsValid(coordinate) else { continue }
            let meters = localMeters(
                lat: coordinate.latitude, lon: coordinate.longitude,
                userLat: userLat, userLon: userLon, heading: heading)
            guard meters.forward.isFinite, meters.lateral.isFinite,
                  meters.forward > -12, meters.forward < 40,
                  abs(meters.lateral) < 30 else { continue }
            guard let point = cam.project(meters.lateral, 0.04, -meters.forward),
                  point.x.isFinite, point.y.isFinite
            else { continue }
            if meters.forward < -0.4 {
                behind.append(point)
            } else {
                if behind.count >= 1, ahead.isEmpty, let last = behind.last {
                    ahead.append(last)
                }
                ahead.append(point)
            }
        }
        stroke(context, points: behind,
               color: Color(red: 0.55, green: 0.58, blue: 0.62),
               width: 7)
        stroke(context, points: ahead,
               color: Color(red: 0.04, green: 0.32, blue: 0.72),
               width: 9)
        stroke(context, points: ahead,
               color: Color(red: 0.04, green: 0.52, blue: 1.0),
               width: 5.5)
    }

    private static func localMeters(
        lat: Double, lon: Double,
        userLat: Double, userLon: Double, heading: Double
    ) -> (forward: Double, lateral: Double) {
        let north = (lat - userLat) * 111_320
        let east = (lon - userLon) * 111_320 * cos(userLat * .pi / 180)
        let forward = north * cos(heading) + east * sin(heading)
        let lateral = east * cos(heading) - north * sin(heading)
        return (forward, lateral)
    }

    private static func stroke(
        _ context: GraphicsContext, points: [CGPoint],
        color: Color, width: CGFloat
    ) {
        guard points.count >= 2, width.isFinite, width > 0 else { return }
        guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return }
        var path = Path()
        path.move(to: points[0])
        for point in points.dropFirst() { path.addLine(to: point) }
        context.stroke(
            path,
            with: .color(color),
            style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
    }
}

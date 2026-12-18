import Foundation
import SwiftUI
import UIKit

nonisolated enum FloatingMeterLayout: String, CaseIterable, Identifiable {
    case together
    case separatePages

    var id: Self { self }
}

nonisolated enum FloatingTemperatureSelection: String, CaseIterable, Identifiable {
    case all
    case soc
    case battery
    case charger
    case hottest

    var id: Self { self }
}

nonisolated enum FloatingSystemThermalState: Int, Hashable {
    case nominal
    case fair
    case serious
    case critical

    init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }
}

nonisolated struct FloatingMeterData: Hashable {
    let date: Date
    let externalConnected: Bool
    let isWireless: Bool
    let watts: Double?
    let source: ChargeReading.Source?
    let batteryPercent: Int?
    let socTemperature: Double?
    let batteryTemperature: Double?
    let chargerTemperature: Double?
    let hottestTemperature: Double?
    let hottestSensorName: String?
    let systemThermalState: FloatingSystemThermalState
    /// The temperatures above stay in Celsius, which their colours are keyed to; this
    /// is only the scale they are written in.
    let temperatureUnit: TemperatureDisplayUnit

    init(snapshot: PowerSnapshot,
         thermalState: ProcessInfo.ThermalState,
         temperatureUnit: TemperatureDisplayUnit) {
        let reading = ChargeReading(snapshot)
        date = snapshot.date
        externalConnected = snapshot.externalConnected
        isWireless = reading.isWireless
        watts = reading.watts
        source = reading.source
        batteryPercent = snapshot.percent
        socTemperature = snapshot.socTemperature
        batteryTemperature = snapshot.batteryTemperature
        chargerTemperature = snapshot.chargerTemperature
        hottestTemperature = snapshot.hottestSensor?.value
        hottestSensorName = snapshot.hottestSensor?.name
        systemThermalState = FloatingSystemThermalState(thermalState)
        self.temperatureUnit = temperatureUnit
    }
}

/// SwiftUI copy of the video frame used in Settings. The real sample-buffer layer
/// remains mounted behind `RootView`, so changing a preference cannot move or tear
/// down the active Picture in Picture source.
struct FloatingMeterPreview: View {
    let controller: FloatingMeterController

    var body: some View {
        GeometryReader { geometry in
            let size = controller.frameSize
            let scale = min(geometry.size.width / size.width,
                            geometry.size.height / size.height)
            FloatingMeterTelemetryFrame(
                data: controller.latestData,
                showPower: controller.showPower,
                showTemperatures: controller.showTemperatures,
                layout: controller.layout,
                temperatureSelection: controller.temperatureSelection,
                heatAlertActive: controller.heatAlertActive,
                heatAlertEnabled: controller.heatAlertEnabled
            )
            .frame(width: size.width, height: size.height)
            .scaleEffect(scale, anchor: .topLeading)
            .frame(width: size.width * scale, height: size.height * scale,
                   alignment: .topLeading)
            .frame(width: geometry.size.width, height: geometry.size.height,
                   alignment: .center)
        }
        .background(LinearGradient(
            colors: [Color(red: 0.10, green: 0.14, blue: 0.22),
                     Color(red: 0.04, green: 0.06, blue: 0.10)],
            startPoint: .topLeading, endPoint: .bottomTrailing))
        .environment(\.colorScheme, .dark)
    }
}

/// One line of temperature text and nothing else: thermometer, battery
/// temperature, SoC temperature. No frame, no capsule, no background fill —
/// the view paints only glyphs (white normally, red once the heat alert
/// trips) with a dark shadow for legibility, and the pixel buffer around
/// them is fully transparent. Whether iOS composites that alpha over the
/// app underneath is not publicly guaranteed for PiP video frames; if it
/// does not, the text simply sits on the system's dark window instead.
struct FloatingMeterTelemetryFrame: View {
    let data: FloatingMeterData?
    let showPower: Bool
    let showTemperatures: Bool
    let layout: FloatingMeterLayout
    let temperatureSelection: FloatingTemperatureSelection
    var heatAlertActive: Bool = false
    var heatAlertEnabled: Bool = true

    private var alerting: Bool { heatAlertActive && heatAlertEnabled }
    private var textColor: Color {
        alerting ? Color(red: 1.0, green: 0.16, blue: 0.12) : .white
    }
    private var unitSymbol: String { (data?.temperatureUnit ?? .celsius).symbol }

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: "thermometer.medium")
                .font(.system(size: 42, weight: .semibold))
            temperatureText(data?.batteryTemperature, size: 64)
            Text(verbatim: "·")
                .font(.system(size: 44, weight: .bold, design: .rounded))
            (Text(verbatim: "SoC ")
                .font(.system(size: 38, weight: .semibold, design: .rounded))
             + Text(verbatim: formattedTemperature(data?.socTemperature) + unitSymbol)
                .font(.system(size: 52, weight: .bold, design: .rounded)))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .foregroundStyle(textColor)
        .shadow(color: .black.opacity(0.85), radius: 5, x: 0, y: 2)
        .shadow(color: .black.opacity(0.55), radius: 12, x: 0, y: 0)
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.clear)
    }

    private func temperatureText(_ value: Double?, size: CGFloat) -> some View {
        (Text(verbatim: formattedTemperature(value))
            .font(.system(size: size, weight: .bold, design: .rounded))
         + Text(verbatim: unitSymbol)
            .font(.system(size: size * 0.55, weight: .semibold, design: .rounded)))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    private func formatted(_ value: Double?) -> String {
        value?.formatted(.number.precision(.fractionLength(1))) ?? "—"
    }

    /// A Celsius reading written in the scale the app is set to.
    private func formattedTemperature(_ celsius: Double?) -> String {
        formatted(celsius.map { (data?.temperatureUnit ?? .celsius).value(fromCelsius: $0) })
    }


}

/// Holds the layer Picture in Picture draws from.
///
/// It has to be in the window hierarchy — the system will not open a window for a
/// layer that is not on screen — and it has to stay there, because PiP stops when
/// its source goes away. `RootView` keeps it behind the tab bar at a few points
/// across; the frames people actually look at are the ones in the PiP window.
struct FloatingMeterStage: UIViewRepresentable {
    let controller: FloatingMeterController

    func makeUIView(context: Context) -> UIView {
        let host = LayerHost()
        host.isUserInteractionEnabled = false
        host.layer.addSublayer(controller.layer)
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    final class LayerHost: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayers?.forEach { $0.frame = bounds }
            CATransaction.commit()
        }
    }
}

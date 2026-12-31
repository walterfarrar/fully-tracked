import SwiftUI

struct DriveSpeedHUD: View {
    var speed: Double?
    var limit: Double?
    var source: LimitSource?

    private var overage: Double? {
        DriveSpeedWarning.overageMPH(speed: speed, limit: limit, source: source)
    }
    private var speedColor: Color {
        let rgb = DriveSpeedWarning.color(overageMPH: overage)
        return Color(.sRGB, red: rgb.x, green: rgb.y, blue: rgb.z)
    }
    private func label(_ value: Double?) -> String {
        DriveSpeedWarning.milesPerHour(value).map { String(Int($0.rounded())) } ?? "—"
    }

    var body: some View {
        HStack(spacing: 6) {
            tile(title: "YOUR\nSPEED", value: label(speed), background: speedColor)
                .accessibilityLabel("Your speed: \(label(speed)) miles per hour. \(warningText)")
            tile(title: source?.isEstimate == true ? "ESTIMATED\nDEFAULT" : "\(source?.label.uppercased() ?? "SPEED")\nLIMIT",
                 value: label(limit), background: source?.isEstimate == true ? Theme.accent : .white)
                .accessibilityLabel(limitLabel)
        }
    }

    private var limitLabel: String {
        guard let limit else { return "Speed limit unavailable" }
        return "\(source?.description ?? "Speed limit") \(label(limit)) miles per hour"
    }

    private func tile(title: String, value: String, background: Color) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.system(size: 9, weight: .bold)).multilineTextAlignment(.center)
            Text(value).font(.system(size: 29, weight: .bold, design: .rounded)).monospacedDigit()
                .minimumScaleFactor(0.6).lineLimit(1)
            Text("MPH").font(.system(size: 8, weight: .semibold))
        }
        .foregroundStyle(.black)
        .frame(width: 64, height: 80)
        .background(background, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(.black, lineWidth: 2).padding(3))
        .shadow(color: .black.opacity(0.2), radius: 3, y: 2)
        .accessibilityElement(children: .ignore)
    }

    private var warningText: String {
        guard let overage else { return "" }
        if overage == 0 { return "At or below the speed limit." }
        if overage < 1 { return "Less than one mile per hour over the limit." }
        let amount = overage.formatted(.number.precision(.fractionLength(0...1)))
        return "\(amount) \(amount == "1" ? "mile" : "miles") per hour over the limit."
    }
}

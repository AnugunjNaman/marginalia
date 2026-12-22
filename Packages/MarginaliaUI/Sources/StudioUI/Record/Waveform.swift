import DesignSystem
import SwiftUI

struct Waveform: View {
    let meter: LevelMeter
    var live: Bool
    private let width: CGFloat = 3, pitch: CGFloat = 5.5

    var body: some View {
        Canvas { context, size in
            let bars = meter.bars
            let shift = (1 - meter.progress) * pitch
            for slot in 0...Int(size.width / pitch) + 1 {
                let x = size.width - width - CGFloat(slot) * pitch + shift
                let index = bars.count - 1 - slot
                let level = index >= 0 ? CGFloat(bars[index]) * (slot == 0 ? meter.progress : 1) : 0
                let height = max(width, level * size.height)
                let rect = CGRect(x: x, y: (size.height - height) / 2, width: width, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(index >= 0 ? Theme.text : Theme.lineStrong))
            }
        }
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.16)], startPoint: .leading, endPoint: .trailing))
        .opacity(live ? 1 : 0.4)
        .accessibilityHidden(true)
    }
}

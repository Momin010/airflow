import SwiftUI
import FoamKit

// NOTE: these are real View structs rather than @ViewBuilder helper methods.
// As helper funcs the rows had no stable structural identity, and SwiftUI
// wrote clamped garbage back through the bindings on the first layout pass
// (sliders jumping to their min or max on launch).

/// Right-hand controls. Grouped, tight, no wasted vertical space.
struct Inspector: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {

                GroupBlock("Case", "shippingbox") {
                    LabelRow("Time") {
                        Picker("", selection: $model.selectedTime) {
                            ForEach(model.times, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .onChange(of: model.selectedTime) { _, _ in model.reloadTime() }
                    }
                    LabelRow("Body") {
                        Picker("", selection: $model.selectedPatch) {
                            ForEach(model.patches, id: \.name) { p in Text(p.name).tag(p.name) }
                        }
                        .labelsHidden()
                        .onChange(of: model.selectedPatch) { _, _ in model.changePatch() }
                    }
                }

                GroupBlock("Airflow", "wind") {
                    Toggle("Streamlines", isOn: $model.showLines)
                    Toggle("Animate flow", isOn: $model.animate)
                    LabelRow("Seeding") {
                        Picker("", selection: $model.seedMode) {
                            ForEach(AppModel.SeedMode.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                    }
                    SliderRow("Speed", value: $model.animSpeed, range: 0.05...3)
                    SliderRow("Density", value: $model.seedCount, range: 6...120,
                              step: 1, onCommit: model.retrace)
                    SliderRow("Spread", value: $model.seedSpread, range: 0.4...4,
                              onCommit: model.retrace)
                    SliderRow("Thickness", value: $model.lineWidth, range: 0.2...4)
                    SliderRow("Opacity", value: $model.lineOpacity, range: 0.1...1)
                }

                GroupBlock("Body", "cube") {
                    Toggle("Show surface", isOn: $model.showSurface)
                    Toggle("Neutral material", isOn: $model.surfaceNeutral)
                    if !model.surfaceNeutral {
                        LabelRow("Colour by") {
                            Picker("", selection: $model.colourField) {
                                ForEach(model.scalarFields, id: \.self) { Text($0).tag($0) }
                            }
                            .labelsHidden()
                            .onChange(of: model.colourField) { _, _ in model.changeColourField() }
                        }
                    }
                }

                GroupBlock("Look", "paintpalette") {
                    LabelRow("Flow") {
                        Picker("", selection: $model.colormap) {
                            ForEach(Colormap.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                    }
                    LabelRow("Surface") {
                        Picker("", selection: $model.surfaceColormap) {
                            ForEach(Colormap.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                    }
                    SliderRow("Exposure", value: $model.exposure, range: 0.3...2.5)
                    SliderRow("Glow", value: $model.bloom, range: 0...1.5)
                }

                GroupBlock("Quality", "slider.horizontal.3") {
                    SliderRow("Grid", value: $model.gridRes, range: 128...640,
                              step: 16, onCommit: model.retrace)
                    Text("Higher resolves the boundary layer and wake better, and costs a few seconds to rebuild.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(.white.opacity(0.10), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 20, y: 8)
    }
}

// MARK: - building blocks

private struct GroupBlock<C: View>: View {
    let title: String
    let icon: String
    @ViewBuilder var content: C

    init(_ title: String, _ icon: String, @ViewBuilder content: () -> C) {
        self.title = title; self.icon = icon; self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 10, weight: .semibold))
                Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.6)
            }
            .foregroundStyle(.secondary)
            content
        }
    }
}

private struct LabelRow<C: View>: View {
    let label: String
    @ViewBuilder var content: C

    init(_ label: String, @ViewBuilder content: () -> C) {
        self.label = label; self.content = content()
    }

    var body: some View {
        HStack {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            content.frame(width: 118)
        }
    }
}

private struct SliderRow: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var onCommit: (() -> Void)? = nil

    init(_ label: String, value: Binding<Double>, range: ClosedRange<Double>,
         step: Double? = nil, onCommit: (() -> Void)? = nil) {
        self.label = label; self._value = value; self.range = range
        self.step = step; self.onCommit = onCommit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Text(step != nil ? String(format: "%.0f", value) : String(format: "%.2f", value))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            slider
                .controlSize(.small)
                .frame(minWidth: 140)          // never lay out at zero width
        }
    }

    @ViewBuilder private var slider: some View {
        if let step {
            Slider(value: $value, in: range, step: step) { editing in
                if !editing { onCommit?() }
            }
        } else {
            Slider(value: $value, in: range) { editing in
                if !editing { onCommit?() }
            }
        }
    }
}

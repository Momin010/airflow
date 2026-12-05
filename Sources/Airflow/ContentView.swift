import SwiftUI
import UniformTypeIdentifiers
import simd

struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var showInspector = true
    @State private var didAutoLoad = false

    var body: some View {
        ZStack {
            MetalViewport(model: model)
                .ignoresSafeArea()

            // ---- floating overlays ----
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    TitleCard(model: model)
                    if let err = model.errorText { ErrorCard(text: err) }
                    Spacer()
                    if model.showLines || model.showSurface {
                        LegendCard(model: model)
                    }
                }
                .padding(16)

                Spacer()

                if showInspector {
                    Inspector(model: model)
                        .frame(width: 272)
                        .padding(.vertical, 16)
                        .padding(.trailing, 16)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }

            if model.busy { ProgressOverlay(model: model) }
        }
        .frame(minWidth: 1000, minHeight: 640)
        .background(Color.black)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { openCase() } label: { Label("Open Case", systemImage: "folder") }
                    .help("Open an OpenFOAM case directory")
                Button { model.frameCamera() } label: { Label("Frame", systemImage: "scope") }
                    .help("Recentre the view on the body")
                Button { withAnimation(.snappy) { showInspector.toggle() } } label: {
                    Label("Inspector", systemImage: "sidebar.trailing")
                }
            }
        }
        .onAppear {
            // onAppear can fire repeatedly; only auto-load once.
            guard !didAutoLoad else { return }
            didAutoLoad = true
            let d = URL(fileURLWithPath: NSHomeDirectory() + "/rocket-cfd/hypermini")
            if FileManager.default.fileExists(atPath: d.appendingPathComponent("constant/polyMesh/points").path) {
                model.open(url: d)
            }
        }
    }

    private func openCase() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = false
        p.prompt = "Open Case"
        p.message = "Choose an OpenFOAM case directory (the one containing constant/ and time folders)"
        if p.runModal() == .OK, let url = p.url { model.open(url: url) }
    }
}

// MARK: - cards

private struct Glass<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(14)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(0.10), lineWidth: 1))
            .shadow(color: .black.opacity(0.5), radius: 18, y: 8)
    }
}

private struct TitleCard: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Glass {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Image(systemName: "wind")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.cyan)
                    Text(model.caseName.isEmpty ? "Airflow" : model.caseName)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                }
                if !model.stats.isEmpty {
                    Text(model.stats)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct ErrorCard: View {
    let text: String
    var body: some View {
        Glass {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(text).font(.system(size: 11)).frame(maxWidth: 240, alignment: .leading)
            }
        }
    }
}

private struct LegendCard: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Glass {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.showLines ? "Speed  m/s" : "\(model.colourField)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                LinearGradient(colors: model.colormap.previewStops.map {
                    Color(red: Double($0.x), green: Double($0.y), blue: Double($0.z))
                }, startPoint: .leading, endPoint: .trailing)
                .frame(width: 170, height: 9)
                .clipShape(Capsule())
                HStack {
                    Text(fmt(model.showLines ? model.speedRange.x : model.surfRange.x))
                    Spacer()
                    Text(fmt(model.showLines ? model.speedRange.y : model.surfRange.y))
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 170)
            }
        }
    }
    private func fmt(_ v: Float) -> String {
        abs(v) >= 100 ? String(format: "%.0f", v) : String(format: "%.1f", v)
    }
}

private struct ProgressOverlay: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 10) {
            ProgressView(value: model.progress).frame(width: 180)
            Text(model.status).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(20)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(radius: 20)
    }
}

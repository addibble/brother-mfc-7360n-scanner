import SwiftUI

@main
struct HomeScannerApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var model = ScannerModel()
    @State private var shared: SharedItems?
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            Group {
                if model.pages.isEmpty { empty } else { pages }
            }
            .navigationTitle("Scanner")
            .toolbar {
                if !model.pages.isEmpty {
                    ToolbarItem(placement: .topBarLeading) { Button("Clear", role: .destructive) { confirmClear = true }.disabled(model.isScanning) }
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Share as PDF", systemImage: "doc.richtext") { if let u = model.makePDF() { shared = SharedItems(urls: [u]) } }
                            Button("Share as Images", systemImage: "photo.on.rectangle") { shared = SharedItems(urls: model.pages.map(\.url)) }
                        } label: { Label("Share", systemImage: "square.and.arrow.up") }
                        .disabled(model.isScanning)
                    }
                }
            }
            .confirmationDialog("Delete all scanned pages?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Delete Pages", role: .destructive) { model.clear() }
            }
            .safeAreaInset(edge: .bottom) { controls }
        }
        .sheet(item: $shared) { ShareSheet(urls: $0.urls) }
        .onAppear { model.start() }
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("No Scans Yet", systemImage: "scanner")
        } description: {
            Text("Load pages face up in the feeder, or empty the feeder and put one page face down on the glass.")
        }
    }

    private var pages: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
                ForEach(Array(model.pages.enumerated()), id: \.element.id) { index, page in
                    VStack {
                        Image(uiImage: page.thumbnail).resizable().scaledToFit().shadow(radius: 3)
                            .accessibilityLabel("Page \(index + 1)")
                        HStack {
                            Button("Rotate", systemImage: "rotate.right") { model.rotate(page) }
                            Spacer()
                            Text("\(index + 1)").foregroundStyle(.secondary)
                            Spacer()
                            Button("Delete", systemImage: "trash", role: .destructive) { model.delete(page) }
                        }
                        .labelStyle(.iconOnly)
                    }
                }
            }
            .padding()
        }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            statusLine
            HStack {
                Picker("Color", selection: $model.color) { Text("Color").tag(true); Text("Gray").tag(false) }.pickerStyle(.segmented)
                Picker("Quality", selection: $model.dpi) { ForEach([100, 200, 300, 600], id: \.self) { Text("\($0) dpi").tag($0) } }
            }
            .disabled(model.isScanning)
            if model.isScanning {
                Button(role: .cancel) { model.cancel() } label: { Text("Cancel").frame(maxWidth: .infinity) }.buttonStyle(.bordered).controlSize(.large)
            } else {
                Button { model.scan() } label: { Text(model.pages.isEmpty ? "Scan" : "Scan More").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canScan)
            }
        }
        .padding()
        .background(.bar)
    }

    @ViewBuilder private var statusLine: some View {
        switch model.status {
        case .searching:
            VStack(spacing: 4) {
                HStack { ProgressView(); Text("Looking for the MFC-7360N…") }
                Text("If this doesn’t finish, check Wi-Fi and Settings › Privacy & Security › Local Network.").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        case .ready: Label("Brother MFC-7360N", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .scanning(let text): HStack { ProgressView(); Text(text) }
        case .failed(let text): Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.callout)
        }
    }
}

struct SharedItems: Identifiable { let id = UUID(); let urls: [URL] }

struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: urls, applicationActivities: nil) }
    func updateUIViewController(_ c: UIActivityViewController, context: Context) {}
}

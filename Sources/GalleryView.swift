import SwiftUI

struct GalleryView: View {
    @Environment(\.dismiss) private var dismiss

    enum LibraryTab: String, CaseIterable {
        case stitched = "Stitched"
        case raw = "Raw Captures"
    }

    @State private var selectedTab: LibraryTab = .stitched
    @State private var items: [SavedSphereItem] = []
    @State private var rawSessions: [RawCaptureSession] = []
    @State private var viewerPayload: GalleryViewerPayload?
    @State private var restitchSession: RawCaptureSession?
    @State private var isLoadingItem = false
    @State private var showSettings = false

    private let accentGold = Color(red: 1.0, green: 0.84, blue: 0.04)

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.04, green: 0.05, blue: 0.08).ignoresSafeArea()

                VStack(spacing: 0) {
                    Picker("Library Section", selection: $selectedTab) {
                        Text("Stitched (\(items.count))").tag(LibraryTab.stitched)
                        Text("Raw (\(rawSessions.count))").tag(LibraryTab.raw)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 10)

                    if selectedTab == .stitched {
                        stitchedContent
                    } else {
                        rawSessionsContent
                    }
                }

                if isLoadingItem {
                    Color.black.opacity(0.55).ignoresSafeArea()
                    ProgressView()
                        .tint(accentGold)
                        .scaleEffect(1.2)
                        .padding(22)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .navigationTitle("360° Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(accentGold)
                }
            }
            .onAppear { reload() }
            .fullScreenCover(item: $viewerPayload) { payload in
                SphereViewer360Sheet(
                    edrImage: payload.image,
                    fileURL: payload.url,
                    isEDR: true
                )
            }
            .sheet(item: $restitchSession, onDismiss: { reload() }) { session in
                RawRestitchSheet(session: session) { newResult in
                    reload()
                    selectedTab = .stitched
                    if let saved = newResult.savedItem {
                        viewerPayload = GalleryViewerPayload(image: newResult.edrImage, url: saved.url)
                    }
                }
            }
            .sheet(isPresented: $showSettings, onDismiss: { reload() }) {
                SettingsView()
            }
        }
    }

    @ViewBuilder
    private var stitchedContent: some View {
        if items.isEmpty {
            Spacer()
            VStack(spacing: 12) {
                Image(systemName: "globe.americas.fill")
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(accentGold.opacity(0.8))
                Text("No PhotoSpheres Yet")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("Capture your first 360° EDR PhotoSphere and it will appear here.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 36)
            }
            Spacer()
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(items) { item in
                        SphereThumbnailCard(item: item, accentGold: accentGold) {
                            openItem(item)
                        } onDelete: {
                            try? FileManager.default.removeItem(at: item.url)
                            reload()
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
    }

    @ViewBuilder
    private var rawSessionsContent: some View {
        if rawSessions.isEmpty {
            Spacer()
            VStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(accentGold.opacity(0.8))
                Text("No Raw Sequences Saved")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("When you capture a PhotoSphere, its raw linear EDR frames are saved here so you can test OpenCV AutoStitch, SuperPoint+LightGlue, DISK+LightGlue, and Vision EDR anytime without re-shooting.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            Spacer()
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(rawSessions) { session in
                        RawSessionCard(session: session, accentGold: accentGold) {
                            restitchSession = session
                        } onDelete: {
                            RawSessionStore.deleteSession(session)
                            reload()
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
    }

    private func openItem(_ item: SavedSphereItem) {
        guard !isLoadingItem else { return }
        isLoadingItem = true
        DispatchQueue.global(qos: .userInitiated).async {
            let loaded = GPanoMetadataWriter.loadEDRUIImage(from: item.url) ?? UIImage(contentsOfFile: item.url.path)
            DispatchQueue.main.async {
                self.isLoadingItem = false
                if let img = loaded {
                    self.viewerPayload = GalleryViewerPayload(image: img, url: item.url)
                }
            }
        }
    }

    private func reload() {
        items = GPanoMetadataWriter.listSavedSpheres()
        rawSessions = RawSessionStore.listSessions()
    }
}

// MARK: - Stitched PhotoSphere Card (Overlap-Proof Width-Constrained Container!)
private struct SphereThumbnailCard: View {
    let item: SavedSphereItem
    let accentGold: Color
    let onTap: () -> Void
    let onDelete: () -> Void

    @State private var thumb: UIImage?

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                Color.white.opacity(0.08)
                    .frame(height: 110)
                    .overlay {
                        if let uiImage = thumb {
                            Image(uiImage: uiImage)
                                .resizable()
                                .allowedDynamicRange(.high)
                                .scaledToFill()
                        }
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        if let tag = item.engineTag {
                            Text(tag.uppercased())
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(Color.black.opacity(0.72), in: Capsule())
                                .padding(6)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        Text("EDR 360°")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(accentGold, in: Capsule())
                            .padding(6)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text("\(item.width)×\(item.height)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .onAppear {
            if thumb == nil {
                DispatchQueue.global(qos: .userInitiated).async {
                    let loaded = GPanoMetadataWriter.loadEDRUIImage(from: item.url)
                    DispatchQueue.main.async { self.thumb = loaded }
                }
            }
        }
        .contextMenu {
            Button(role: .destructive, action: onDelete) {
                Label("Delete PhotoSphere", systemImage: "trash")
            }
        }
    }
}

// MARK: - Raw Capture Sequence Card
private struct RawSessionCard: View {
    let session: RawCaptureSession
    let accentGold: Color
    let onTap: () -> Void
    let onDelete: () -> Void

    @State private var thumb: UIImage?

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                Color.white.opacity(0.08)
                    .frame(height: 110)
                    .overlay {
                        if let uiImage = thumb {
                            Image(uiImage: uiImage)
                                .resizable()
                                .scaledToFill()
                        }
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        Text("\(session.frames.count) RAW")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(accentGold, in: Capsule())
                            .padding(6)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(6)
                            .background(.black.opacity(0.65), in: Circle())
                            .padding(6)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text("\(session.captureMode) · \(session.formattedSize)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(session.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .onAppear {
            if thumb == nil {
                let url = RawSessionStore.thumbnailURL(for: session.id)
                DispatchQueue.global(qos: .userInitiated).async {
                    let img = UIImage(contentsOfFile: url.path)
                    DispatchQueue.main.async { self.thumb = img }
                }
            }
        }
        .contextMenu {
            Button(role: .destructive, action: onDelete) {
                Label("Delete Raw Sequence", systemImage: "trash")
            }
        }
    }
}

// MARK: - Re-Stitch Studio Sheet (Run Any of 4 Engines or Compare All Ready Engines on Saved Raw Data!)
private struct RawRestitchSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var modelManager = AIModelManager.shared

    let session: RawCaptureSession
    let onFinishedSingle: (StitchedResult) -> Void

    @State private var resolution: OutputResolution = .res4K
    @State private var isRunning = false
    @State private var progress: Double = 0
    @State private var statusText: String = ""
    @State private var batchDoneMessage: String?

    private let accentGold = Color(red: 1.0, green: 0.84, blue: 0.04)

    private var readyEngines: [StitchingEngine] {
        _ = modelManager.revision
        return StitchingEngine.allCases.filter { $0.isReadyToUse }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.04, green: 0.05, blue: 0.08).ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 12) {
                            Image(systemName: "square.stack.3d.up.fill")
                                .font(.system(size: 24))
                                .foregroundStyle(accentGold)
                                .frame(width: 48, height: 48)
                                .background(accentGold.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(session.frames.count) Raw Linear EDR Frames")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                                Text("\(session.captureMode) · \(session.hdrMode) · \(session.formattedSize)")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.6))
                            }
                            Spacer()
                        }
                        .padding(14)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                        HStack {
                            Text("Output Resolution")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white.opacity(0.85))
                            Spacer()
                            Picker("Resolution", selection: $resolution) {
                                ForEach(OutputResolution.allCases) { r in
                                    Text("\(r.rawValue) (\(r.width)×\(r.height))").tag(r)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 190)
                        }
                        .padding(14)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                        VStack(alignment: .leading, spacing: 10) {
                            Text("RE-STITCH WITH ENGINE")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(.horizontal, 4)

                            ForEach(StitchingEngine.allCases) { engine in
                                let ready = engine.isReadyToUse
                                let reqModel = engine.requiredModel
                                let isDownloading = reqModel.map { modelManager.activeDownloads.contains($0) } ?? false
                                let dlPct = reqModel.flatMap { modelManager.downloadProgress[$0] } ?? 0

                                Button {
                                    if ready {
                                        runSingle(engine: engine)
                                    } else if let m = reqModel, !isDownloading {
                                        modelManager.startDownload(m)
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: engine.iconName)
                                            .font(.system(size: 17, weight: .medium))
                                            .foregroundStyle(ready ? accentGold : .white.opacity(0.45))
                                            .frame(width: 34, height: 34)
                                            .background(
                                                (ready ? accentGold.opacity(0.14) : Color.white.opacity(0.08)),
                                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            )

                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(engine.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                Text(ready ? engine.badge : (isDownloading ? "\(Int(dlPct * 100))%" : "DOWNLOAD"))
                                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                                    .foregroundStyle(ready ? accentGold : .black)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(ready ? accentGold.opacity(0.16) : accentGold, in: Capsule())
                                            }
                                            Text(engine.subtitle)
                                                .font(.caption2)
                                                .foregroundStyle(.white.opacity(0.58))
                                                .multilineTextAlignment(.leading)

                                            if isDownloading {
                                                ProgressView(value: dlPct)
                                                    .tint(accentGold)
                                                    .padding(.top, 2)
                                            }
                                        }
                                        Spacer()
                                        Image(systemName: ready ? "play.fill" : (isDownloading ? "arrow.down.circle" : "icloud.and.arrow.down"))
                                            .font(.caption)
                                            .foregroundStyle(accentGold)
                                    }
                                    .padding(14)
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .disabled(isRunning)
                            }
                        }

                        Button {
                            runAllReadyEngines()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "sparkles.rectangle.stack.fill")
                                Text("Compare All \(readyEngines.count) Ready Engines")
                                    .font(.subheadline.weight(.bold))
                            }
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(accentGold, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .disabled(isRunning || readyEngines.isEmpty)

                        if let msg = batchDoneMessage {
                            Text(msg)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(accentGold)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .multilineTextAlignment(.center)
                                .padding(.top, 4)
                        }
                    }
                    .padding(16)
                }

                if isRunning {
                    Color.black.opacity(0.78).ignoresSafeArea()
                    VStack(spacing: 14) {
                        ProgressView(value: progress)
                            .tint(accentGold)
                            .frame(width: 230)
                        Text(statusText)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                        Text("\(Int(progress * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(accentGold)
                    }
                    .padding(24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            }
            .navigationTitle("Raw Re-Stitch Studio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(accentGold)
                        .disabled(isRunning)
                }
            }
        }
    }

    private func runSingle(engine: StitchingEngine) {
        guard !isRunning else { return }
        isRunning = true
        progress = 0.02
        batchDoneMessage = nil
        statusText = "Loading \(session.frames.count) raw EDR frames…"

        let w = resolution.width
        let h = resolution.height

        Task {
            let shots = await Task.detached(priority: .userInitiated) {
                RawSessionStore.loadShots(from: session)
            }.value

            guard !shots.isEmpty else {
                await MainActor.run {
                    isRunning = false
                    batchDoneMessage = "Failed to load raw frames."
                }
                return
            }

            let res = await SphereStitcher.stitch(
                shots: shots,
                outputWidth: w,
                outputHeight: h,
                engine: engine,
                saveToPhotos: false
            ) { pct, stage in
                self.progress = pct
                self.statusText = "[\(engine.title)] \(stage)"
            }

            await MainActor.run {
                isRunning = false
                if let res = res {
                    dismiss()
                    onFinishedSingle(res)
                } else {
                    batchDoneMessage = SphereStitcher.lastErrorMessage ?? "Stitching failed with \(engine.title)."
                }
            }
        }
    }

    private func runAllReadyEngines() {
        let engines = readyEngines
        guard !isRunning, !engines.isEmpty else { return }
        isRunning = true
        progress = 0.02
        batchDoneMessage = nil
        statusText = "Loading \(session.frames.count) raw EDR frames…"

        let w = resolution.width
        let h = resolution.height

        Task {
            let shots = await Task.detached(priority: .userInitiated) {
                RawSessionStore.loadShots(from: session)
            }.value

            guard !shots.isEmpty else {
                await MainActor.run {
                    isRunning = false
                    batchDoneMessage = "Failed to load raw frames."
                }
                return
            }

            var summaryParts: [String] = []
            for (idx, engine) in engines.enumerated() {
                let base = Double(idx) / Double(engines.count)
                let span = 1.0 / Double(engines.count)
                let res = await SphereStitcher.stitch(
                    shots: shots,
                    outputWidth: w,
                    outputHeight: h,
                    engine: engine,
                    saveToPhotos: false
                ) { pct, stage in
                    self.progress = base + pct * span
                    self.statusText = "(\(idx + 1)/\(engines.count)) \(engine.title): \(stage)"
                }
                if let r = res {
                    summaryParts.append("\(engine.shortTag) \(String(format: "%.1fs", r.elapsedSeconds))")
                } else {
                    summaryParts.append("\(engine.shortTag) FAILED")
                }
            }

            await MainActor.run {
                isRunning = false
                batchDoneMessage = "Saved to Stitched Library: \(summaryParts.joined(separator: " · "))"
            }
        }
    }
}

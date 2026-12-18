import SwiftUI

struct GalleryView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var jobManager = StitchJobManager.shared
    @ObservedObject private var settings = AppSettings.shared

    enum LibraryTab: String, CaseIterable {
        case stitched = "Stitched"
        case raw = "Raw Captures"
    }

    @State private var selectedTab: LibraryTab = .stitched
    @State private var items: [SavedSphereItem] = []
    @State private var rawSessions: [RawCaptureSession] = []
    @State private var batchResolution: OutputResolution = .res8K
    @State private var viewerPayload: GalleryViewerPayload?
    @State private var restitchSession: RawCaptureSession?
    @State private var isLoadingItem = false
    @State private var showSettings = false

    private var accentGold: Color { settings.accentColor }

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.opacity(0.50).ignoresSafeArea()

                VStack(spacing: 0) {
                    if let job = jobManager.currentJob, !job.isCompleted {
                        HStack(spacing: 10) {
                            ProgressView()
                                .tint(accentGold)
                                .scaleEffect(0.8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Background Stitching · \(Int(job.progress * 100))%")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(accentGold)
                                Text(job.stageText)
                                    .font(.caption2)
                                    .foregroundStyle(settings.secondaryText)
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(settings.elevatedSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                    }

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
                        .smokedGlassBackground(RoundedRectangle(cornerRadius: 16, style: .continuous), darkness: 0.44)
                }
            }
            .navigationTitle("360° Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("360° Library")
                        .font(.system(size: 16.5, weight: .semibold, design: settings.fontStyle.design))
                        .foregroundStyle(settings.primaryText)
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .foregroundStyle(settings.accentColor)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(accentGold)
                }
            }
            .onAppear { reload() }
            .onChange(of: jobManager.currentJob?.isCompleted) { _, done in
                if done == true { reload() }
            }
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
                .presentationBackground(.ultraThinMaterial)
            }
            .sheet(isPresented: $showSettings, onDismiss: { reload() }) {
                SettingsView()
                    .presentationBackground(.ultraThinMaterial)
            }
        }
        .tint(settings.accentColor)
        .fontDesign(settings.fontStyle.design)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var stitchedContent: some View {
        if items.isEmpty {
            Spacer()
            VStack(spacing: 12) {
                Image(systemName: "globe.americas.fill")
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(accentGold.opacity(0.85))
                Text("No PhotoSpheres Yet")
                    .font(.headline)
                    .foregroundStyle(settings.primaryText)
                Text("Capture your first 360° EDR PhotoSphere and it will appear here.")
                    .font(.subheadline)
                    .foregroundStyle(settings.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 36)
            }
            Spacer()
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(items) { item in
                        SphereThumbnailCard(item: item, settings: settings) {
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
                    .foregroundStyle(accentGold.opacity(0.85))
                Text("No Raw Sequences Saved")
                    .font(.headline)
                    .foregroundStyle(settings.primaryText)
                Text("Saved raw captures let you re-stitch anytime at 8K–16K or compare different stitch engines.")
                    .font(.subheadline)
                    .foregroundStyle(settings.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            Spacer()
        } else {
            ScrollView {
                VStack(spacing: 12) {
                    // Batch Raw Re-Stitch Queue Card
                    HStack(spacing: 10) {
                        Picker("Batch Res", selection: $batchResolution) {
                            ForEach(OutputResolution.allCases) { r in
                                Text(r.rawValue).tag(r)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 185)

                        Button {
                            jobManager.enqueueBatch(sessions: rawSessions, resolution: batchResolution) {
                                reload()
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "square.stack.3d.forward.dottedline.fill")
                                Text("Re-Stitch All (\(rawSessions.count))")
                                    .font(.caption.weight(.bold))
                            }
                            .foregroundStyle(settings.accentForeground)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(accentGold, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .disabled(jobManager.currentJob != nil && !(jobManager.currentJob?.isCompleted ?? true))
                    }
                    .padding(10)
                    .smokedGlassBackground(RoundedRectangle(cornerRadius: 14, style: .continuous), darkness: 0.44)
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))

                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(rawSessions) { session in
                            RawSessionCard(session: session, settings: settings) {
                                restitchSession = session
                            } onDelete: {
                                RawSessionStore.deleteSession(session)
                                reload()
                            }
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

// MARK: - Stitched PhotoSphere Card
private struct SphereThumbnailCard: View {
    let item: SavedSphereItem
    @ObservedObject var settings: AppSettings
    let onTap: () -> Void
    let onDelete: () -> Void

    @State private var thumb: UIImage?

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                settings.elevatedSurface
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
                                .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .smokedGlassBackground(Capsule(), darkness: 0.44)
                                .padding(6)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        Text("EDR 360°")
                            .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                            .foregroundStyle(settings.accentForeground)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(settings.accentColor, in: Capsule())
                            .padding(6)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text("\(item.width)×\(item.height)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(settings.primaryText)
                        .lineLimit(1)
                    Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(settings.secondaryText)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .smokedGlassBackground(RoundedRectangle(cornerRadius: 14, style: .continuous), darkness: 0.44)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.75))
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
    @ObservedObject var settings: AppSettings
    let onTap: () -> Void
    let onDelete: () -> Void

    @State private var thumb: UIImage?

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                settings.elevatedSurface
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
                            .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                            .foregroundStyle(settings.accentForeground)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(settings.accentColor, in: Capsule())
                            .padding(6)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(settings.accentColor)
                            .padding(6)
                            .smokedGlassBackground(Circle(), darkness: 0.44)
                            .padding(6)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text("\(session.captureMode) · \(session.formattedSize)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(settings.primaryText)
                        .lineLimit(1)
                    Text(session.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(settings.secondaryText)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .smokedGlassBackground(RoundedRectangle(cornerRadius: 14, style: .continuous), darkness: 0.44)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.75))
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

// MARK: - Re-Stitch Sheet (1-Tap A/B Engine + 8K–16K Resolution)
private struct RawRestitchSheet: View {
    @Environment(\.dismiss) private var dismiss
    let session: RawCaptureSession
    let onFinishedSingle: (StitchedResult) -> Void

    @State private var resolution: OutputResolution = .res8K
    @State private var selectedEngine: StitchingEngine = AppSettings.shared.engine
    @State private var isRunning = false
    @State private var progress: Double = 0
    @State private var statusText: String = ""
    @State private var errorMessage: String?

    @ObservedObject private var settings = AppSettings.shared
    private var accentGold: Color { settings.accentColor }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.opacity(0.50).ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 12) {
                            Image(systemName: "square.stack.3d.up.fill")
                                .font(.system(size: 24))
                                .foregroundStyle(accentGold)
                                .frame(width: 48, height: 48)
                                .background(settings.elevatedSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(session.frames.count) Raw Linear EDR Frames")
                                    .font(.headline)
                                    .foregroundStyle(settings.primaryText)
                                Text("\(session.captureMode) · \(session.hdrMode) · \(session.formattedSize)")
                                    .font(.caption)
                                    .foregroundStyle(settings.secondaryText)
                            }
                            Spacer()
                        }
                        .padding(14)
                        .smokedGlassBackground(RoundedRectangle(cornerRadius: 16, style: .continuous), darkness: 0.44)
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))

                        VStack(alignment: .leading, spacing: 10) {
                            Text("Output Resolution (\(resolution.width)×\(resolution.height))")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(settings.primaryText)
                            Picker("Resolution", selection: $resolution) {
                                ForEach(OutputResolution.allCases) { r in
                                    Text(r.rawValue).tag(r)
                                }
                            }
                            .pickerStyle(.segmented)
                        }
                        .padding(14)
                        .smokedGlassBackground(RoundedRectangle(cornerRadius: 16, style: .continuous), darkness: 0.44)
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))

                        VStack(alignment: .leading, spacing: 10) {
                            Text("Stitch Engine")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(settings.primaryText)
                            VStack(spacing: 8) {
                                ForEach(StitchingEngine.allCases) { eng in
                                    let isSelected = (selectedEngine == eng)
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.15)) {
                                            selectedEngine = eng
                                        }
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: eng.iconName)
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(isSelected ? settings.accentForeground : accentGold)
                                                .frame(width: 24)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(eng.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(isSelected ? settings.accentForeground : settings.primaryText)
                                                Text(eng.subtitle)
                                                    .font(.caption2)
                                                    .foregroundStyle(isSelected ? settings.accentForeground.opacity(0.85) : settings.secondaryText)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                            if isSelected {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .foregroundStyle(settings.accentForeground)
                                            }
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 10)
                                        .background(
                                            isSelected ? accentGold : settings.elevatedSurface,
                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(14)
                        .smokedGlassBackground(RoundedRectangle(cornerRadius: 16, style: .continuous), darkness: 0.44)
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))

                        Button {
                            runAutoStitch()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: selectedEngine.iconName)
                                Text("Re-Stitch (\(resolution.rawValue) · \(selectedEngine.shortTag))")
                                    .font(.subheadline.weight(.bold))
                            }
                            .foregroundStyle(settings.accentForeground)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(accentGold, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .disabled(isRunning)

                        if let err = errorMessage {
                            Text(err)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.red)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .multilineTextAlignment(.center)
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
                            .foregroundStyle(settings.primaryText)
                            .multilineTextAlignment(.center)
                        Text("\(Int(progress * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(accentGold)
                    }
                    .padding(24)
                    .smokedGlassBackground(RoundedRectangle(cornerRadius: 20, style: .continuous), darkness: 0.44)
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))
                }
            }
            .navigationTitle("Raw Re-Stitch Studio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("Raw Re-Stitch Studio")
                        .font(.system(size: 16.5, weight: .semibold, design: settings.fontStyle.design))
                        .foregroundStyle(settings.primaryText)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(accentGold)
                        .disabled(isRunning)
                }
            }
        }
        .tint(settings.accentColor)
        .fontDesign(settings.fontStyle.design)
        .preferredColorScheme(.dark)
    }

    private func runAutoStitch() {
        guard !isRunning else { return }
        isRunning = true
        progress = 0.02
        errorMessage = nil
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
                    errorMessage = "Failed to load raw frames."
                }
                return
            }

            let res = await SphereStitcher.stitch(
                shots: shots,
                outputWidth: w,
                outputHeight: h,
                engine: selectedEngine,
                saveToPhotos: false
            ) { pct, stage in
                self.progress = pct
                self.statusText = stage
            }

            await MainActor.run {
                isRunning = false
                if let res = res {
                    dismiss()
                    onFinishedSingle(res)
                } else {
                    errorMessage = SphereStitcher.lastErrorMessage ?? "OpenCV AutoStitch failed."
                }
            }
        }
    }
}

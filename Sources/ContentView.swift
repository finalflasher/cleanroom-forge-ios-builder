import SwiftUI
import PhotosUI
import UIKit

struct ContentView: View {
    @StateObject private var controller = FluxaController()
    @State private var selectedTab: FluxaTab = .enhance
    @State private var pickedItem: PhotosPickerItem? = nil
    @State private var showSettings: Bool = false
    @State private var previewSplit: CGFloat = 0.5

    private var uiS: CGFloat { CGFloat(controller.uiScale) }
    private var txtS: CGFloat { CGFloat(controller.textScale) }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.045, green: 0.048, blue: 0.062),
                    Color(red: 0.065, green: 0.078, blue: 0.10),
                    Color(red: 0.035, green: 0.038, blue: 0.05)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topGlassBar

                // Auto-discovered model update or app update banner
                updateBanner

                switch selectedTab {
                case .enhance:
                    enhanceTabBody
                case .models:
                    ModelsView(controller: controller, downloader: controller.downloader)
                case .queue:
                    QueueView(controller: controller)
                }

                floatingGlassTabBar
            }

            if let toast = controller.toastMessage {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 12.5 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.white))
                        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
                        .padding(.bottom, 76)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSettings) {
            SettingsSheet(controller: controller)
        }
        .onChange(of: pickedItem) { _, newItem in
            guard let item = newItem else { return }
            Task { await controller.loadPickedVideo(item) }
        }
    }

    // MARK: - Top Bar & Update Banner

    private var topGlassBar: some View {
        HStack(spacing: 10 * uiS) {
            HStack(spacing: 8 * uiS) {
                Image(systemName: "sparkles.tv")
                    .font(.system(size: 15 * uiS, weight: .semibold))
                    .foregroundStyle(.white)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Fluxa")
                        .font(.system(size: 15 * txtS, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("Offline Neural Video AI")
                        .font(.system(size: 10 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .padding(.horizontal, 13 * uiS)
            .padding(.vertical, 7 * uiS)
            .background(liquidGlassCapsule)

            Spacer()

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task { await controller.downloader.refreshCatalog() }
            } label: {
                Group {
                    if controller.downloader.isRefreshing {
                        ProgressView().scaleEffect(0.7).tint(.white)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14 * uiS, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .frame(width: 36 * uiS, height: 36 * uiS)
                .background(liquidGlassCircle)
            }
            .disabled(controller.downloader.isRefreshing)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 15 * uiS, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 36 * uiS, height: 36 * uiS)
                    .background(liquidGlassCircle)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var updateBanner: some View {
        if let appUpd = controller.appUpdate {
            HStack(spacing: 8) {
                Image(systemName: "arrow.up.circle.fill").foregroundStyle(.green)
                Text("Fluxa v\(appUpd.latestVersion) available on SideStore")
                    .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(.ultraThinMaterial))
            .overlay(Capsule().stroke(Color.green.opacity(0.35), lineWidth: 0.75))
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
        } else if !controller.downloader.updateAvailableIDs.isEmpty || controller.downloader.newModelsAvailableCount > 0 {
            Button {
                withAnimation { selectedTab = .models }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles").foregroundStyle(.orange)
                    Text(!controller.downloader.updateAvailableIDs.isEmpty
                         ? "\(controller.downloader.updateAvailableIDs.count) AI model update(s) ready — Tap to update"
                         : "\(controller.downloader.newModelsAvailableCount) new Core ML model(s) discovered")
                        .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(.ultraThinMaterial))
                .overlay(Capsule().stroke(Color.orange.opacity(0.35), lineWidth: 0.75))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
        }
    }

    // MARK: - Enhance Tab

    private var enhanceTabBody: some View {
        ScrollView {
            VStack(spacing: 14 * uiS) {
                // Video Picker / Preview Card
                if controller.selectedVideoURL == nil {
                    emptyVideoPickerCard
                } else {
                    previewSplitCard
                    if let report = controller.analysis {
                        smartAnalysisCard(report)
                    }
                    upscaleControlsCard
                    interpolationControlsCard
                    qualityAndTrimCard

                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        controller.enqueueCurrentVideo()
                        withAnimation { selectedTab = .queue }
                    } label: {
                        Label("Enhance & Export Video", systemImage: "wand.and.stars")
                            .font(.system(size: 15 * txtS, weight: .bold, design: .rounded))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14 * uiS)
                            .background(Capsule().fill(Color.white))
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private var emptyVideoPickerCard: some View {
        PhotosPicker(selection: $pickedItem, matching: .videos) {
            VStack(spacing: 12 * uiS) {
                if controller.isAnalyzing {
                    ProgressView().scaleEffect(1.2).tint(.white)
                    Text("Analyzing video frames & metadata…")
                        .font(.system(size: 14 * txtS, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.85))
                } else {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 38 * uiS))
                        .foregroundStyle(.white)
                    Text("Select Video from Photos")
                        .font(.system(size: 16 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("Fluxa automatically analyzes resolution, bitrate, HDR & content type to recommend the best on-device AI model.")
                        .font(.system(size: 12.5 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.58))
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 42 * uiS)
            .padding(.horizontal, 20 * uiS)
            .background(RoundedRectangle(cornerRadius: 22 * uiS, style: .continuous).fill(.ultraThinMaterial))
            .overlay(RoundedRectangle(cornerRadius: 22 * uiS, style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 0.75))
        }
    }

    private var previewSplitCard: some View {
        VStack(spacing: 10 * uiS) {
            HStack {
                Text("BEFORE / AFTER PREVIEW")
                    .font(.system(size: 10.5 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.55))
                    .tracking(0.6)
                Spacer()
                Button {
                    Task { await controller.refreshFramePreview() }
                } label: {
                    Label(controller.isGeneratingPreview ? "Rendering…" : "Update Preview", systemImage: "sparkles")
                        .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.85))
                }
                .disabled(controller.isGeneratingPreview)

                PhotosPicker(selection: $pickedItem, matching: .videos) {
                    Text("Change")
                        .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.white))
                }
                .padding(.leading, 6)
            }

            GeometryReader { geo in
                let w = geo.size.width
                let splitX = max(18, min(w - 18, w * previewSplit))
                ZStack {
                    if let after = controller.previewAfter, let before = controller.previewBefore {
                        Image(uiImage: after)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()

                        Image(uiImage: before)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                            .mask(
                                HStack(spacing: 0) {
                                    Rectangle().frame(width: splitX)
                                    Spacer(minLength: 0)
                                }
                            )

                        Rectangle()
                            .fill(Color.white.opacity(0.9))
                            .frame(width: 2)
                            .position(x: splitX, y: geo.size.height / 2)

                        Circle()
                            .fill(.ultraThinMaterial)
                            .overlay(Circle().stroke(Color.white.opacity(0.8), lineWidth: 1.5))
                            .overlay(
                                Image(systemName: "arrow.left.and.right")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.white)
                            )
                            .frame(width: 32, height: 32)
                            .position(x: splitX, y: geo.size.height / 2)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { v in
                                        previewSplit = max(0.05, min(0.95, v.location.x / max(1, w)))
                                    }
                            )
                    } else {
                        Color.black.opacity(0.35)
                        ProgressView().tint(.white)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16 * uiS, style: .continuous))
            }
            .frame(height: 195 * uiS)
        }
        .padding(14 * uiS)
        .background(RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 0.75))
    }

    private func smartAnalysisCard(_ report: VideoAnalysisReport) -> some View {
        let recSpec = controller.downloader.catalog.first(where: { $0.id == report.recommendedUpscalerID })
        let recDownloaded = (report.recommendedUpscalerID == "metalfx") || controller.downloader.downloadedIDs.contains(report.recommendedUpscalerID)

        return VStack(alignment: .leading, spacing: 8 * uiS) {
            HStack(spacing: 8) {
                Image(systemName: report.profile.icon)
                    .font(.system(size: 14 * uiS, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Auto-Detected: \(report.profile.rawValue)")
                    .font(.system(size: 13.5 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
                if report.isFakeUpscaledBlur {
                    Text("Soft / Fake-HD")
                        .font(.system(size: 9.5 * txtS, weight: .bold, design: .rounded))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.orange))
                }
                if report.isHDR10Bit {
                    Text("HDR 10-bit")
                        .font(.system(size: 9.5 * txtS, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.white))
                }
            }

            Text("\(report.resolutionLabel) · \(report.fpsLabel) · \(report.bitrateLabel) · \(report.codecName)")
                .font(.system(size: 11.5 * txtS, design: .monospaced))
                .foregroundStyle(.white.opacity(0.72))

            Text(report.reason)
                .font(.system(size: 12 * txtS, design: .rounded))
                .foregroundStyle(.white.opacity(0.65))

            HStack {
                Text("Best Model: \(report.recommendedUpscalerName)")
                    .font(.system(size: 11.5 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.green.opacity(0.92))
                Spacer()
                if !recDownloaded, let spec = recSpec {
                    Button("Download (\(spec.sizeLabel))") {
                        controller.downloader.startDownload(spec)
                        withAnimation { selectedTab = .models }
                    }
                    .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(Color.white))
                }
            }
        }
        .padding(14 * uiS)
        .background(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 0.75))
    }

    private var upscaleControlsCard: some View {
        VStack(alignment: .leading, spacing: 10 * uiS) {
            Text("AI UPSCALING")
                .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.55))
                .tracking(0.6)

            HStack(spacing: 6 * uiS) {
                ForEach(UpscaleScale.allCases) { sc in
                    let active = controller.settings.scale == sc
                    Button {
                        controller.settings.scale = sc
                    } label: {
                        Text(sc.label)
                            .font(.system(size: 12 * txtS, weight: active ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(active ? .black : .white.opacity(0.8))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8 * uiS)
                            .background(Capsule().fill(active ? Color.white : Color.white.opacity(0.06)))
                    }
                }
            }
            .padding(4 * uiS)
            .background(Capsule().fill(Color.black.opacity(0.25)))

            HStack {
                Text("Upscaler Engine")
                    .font(.system(size: 13 * txtS, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                Picker("Engine", selection: $controller.settings.upscalerModelID) {
                    Text("Auto (Smart Pick)").tag("auto")
                    Text("MetalFX Instant GPU").tag("metalfx")
                    ForEach(controller.downloader.catalog.filter { $0.kind == .upscaler && controller.downloader.downloadedIDs.contains($0.id) }) { m in
                        Text(m.name).tag(m.id)
                    }
                }
                .tint(.white)
            }

            preDownscaleRow
        }
        .padding(14 * uiS)
        .background(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))
    }

    private var preDownscaleRow: some View {
        VStack(alignment: .leading, spacing: 6 * uiS) {
            HStack {
                Text("Fake-HD De-Blur")
                    .font(.system(size: 12.5 * txtS, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                Text("Downscale → AI Upscale")
                    .font(.system(size: 10.5 * txtS, design: .rounded))
                    .foregroundStyle(.white.opacity(0.48))
            }
            HStack(spacing: 5 * uiS) {
                ForEach(PreDownscaleMode.allCases) { mode in
                    let active = controller.settings.preDownscale == mode
                    Button(mode.rawValue) {
                        controller.settings.preDownscale = mode
                    }
                    .font(.system(size: 11.5 * txtS, weight: active ? .semibold : .medium, design: .rounded))
                    .foregroundStyle(active ? .black : .white.opacity(0.8))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6 * uiS)
                    .background(Capsule().fill(active ? Color.white : Color.white.opacity(0.08)))
                }
            }
        }
    }

    private var interpolationControlsCard: some View {
        VStack(alignment: .leading, spacing: 10 * uiS) {
            Text("AI FRAME INTERPOLATION")
                .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.55))
                .tracking(0.6)

            HStack(spacing: 6 * uiS) {
                ForEach(TargetFPSChoice.allCases) { fps in
                    let active = controller.settings.targetFPS == fps
                    Button {
                        controller.settings.targetFPS = fps
                    } label: {
                        Text(fps.label)
                            .font(.system(size: 12 * txtS, weight: active ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(active ? .black : .white.opacity(0.8))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8 * uiS)
                            .background(Capsule().fill(active ? Color.white : Color.white.opacity(0.06)))
                    }
                }
            }
            .padding(4 * uiS)
            .background(Capsule().fill(Color.black.opacity(0.25)))

            HStack(spacing: 8 * uiS) {
                Text("Slow-Mo")
                    .font(.system(size: 13 * txtS, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                ForEach(SlowMoChoice.allCases) { sm in
                    let active = controller.settings.slowMo == sm
                    Button(sm.label) {
                        controller.settings.slowMo = sm
                    }
                    .font(.system(size: 11.5 * txtS, weight: active ? .semibold : .medium, design: .rounded))
                    .foregroundStyle(active ? .black : .white.opacity(0.8))
                    .padding(.horizontal, 11 * uiS)
                    .padding(.vertical, 5.5 * uiS)
                    .background(Capsule().fill(active ? Color.white : Color.white.opacity(0.08)))
                }
            }

            HStack {
                Text("Flow Engine")
                    .font(.system(size: 13 * txtS, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                Picker("Flow", selection: $controller.settings.interpEngineID) {
                    Text("Auto (Optical Flow / RIFE)").tag("auto")
                    Text("Apple Optical Flow GPU").tag("apple_optical_flow")
                    if controller.downloader.downloadedIDs.contains("rife-neural-coreml") {
                        Text("RIFE Neural Core ML").tag("rife-neural-coreml")
                    }
                    Text("Off").tag("off")
                }
                .tint(.white)
            }
        }
        .padding(14 * uiS)
        .background(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))
    }

    private var qualityAndTrimCard: some View {
        let maxDur = max(0.5, controller.analysis?.durationSec ?? 10)
        return VStack(alignment: .leading, spacing: 10 * uiS) {
            Text("ENHANCEMENT & EXPORT")
                .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.55))
                .tracking(0.6)

            Toggle(isOn: $controller.settings.faceProtection) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("AI Face Protection")
                        .font(.system(size: 13.5 * txtS, weight: .medium, design: .rounded))
                        .foregroundStyle(.white)
                    Text("Apple Vision preserves natural skin texture")
                        .font(.system(size: 11 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .tint(.white.opacity(0.85))

            Toggle(isOn: $controller.settings.preserveHDR) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Preserve HDR 10-bit")
                        .font(.system(size: 13.5 * txtS, weight: .medium, design: .rounded))
                        .foregroundStyle(.white)
                    Text("Keeps HLG / Dolby Vision color range")
                        .font(.system(size: 11 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .tint(.white.opacity(0.85))

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Denoise")
                        .font(.system(size: 12.5 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Text("\(Int(controller.settings.denoiseStrength * 100))%")
                        .font(.system(size: 11.5 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                }
                Slider(value: $controller.settings.denoiseStrength, in: 0...1).tint(.white)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Sharpen (CAS)")
                        .font(.system(size: 12.5 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Text("\(Int(controller.settings.sharpenStrength * 100))%")
                        .font(.system(size: 11.5 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                }
                Slider(value: $controller.settings.sharpenStrength, in: 0...1).tint(.white)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Trim Clip")
                        .font(.system(size: 12.5 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Text(String(format: "%.1fs – %.1fs", controller.settings.trimStartSec, controller.settings.trimEndSec > 0 ? controller.settings.trimEndSec : maxDur))
                        .font(.system(size: 11.5 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                }
                HStack(spacing: 8) {
                    Slider(value: $controller.settings.trimStartSec, in: 0...max(0.2, maxDur - 0.2)).tint(.white)
                    Slider(value: $controller.settings.trimEndSec, in: min(maxDur, max(0.2, controller.settings.trimStartSec + 0.2))...maxDur).tint(.white)
                }
            }

            HStack {
                Text("Codec")
                    .font(.system(size: 13 * txtS, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                ForEach(ExportCodecChoice.allCases) { c in
                    let active = controller.settings.codec == c
                    Button(c.rawValue) {
                        controller.settings.codec = c
                    }
                    .font(.system(size: 11.5 * txtS, weight: active ? .semibold : .medium, design: .rounded))
                    .foregroundStyle(active ? .black : .white.opacity(0.8))
                    .padding(.horizontal, 11 * uiS)
                    .padding(.vertical, 5.5 * uiS)
                    .background(Capsule().fill(active ? Color.white : Color.white.opacity(0.08)))
                }
            }
        }
        .padding(14 * uiS)
        .background(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))
    }

    // MARK: - Floating Tab Bar & Glass Helpers

    private var floatingGlassTabBar: some View {
        HStack(spacing: 6 * uiS) {
            ForEach(FluxaTab.allCases) { tab in
                let active = selectedTab == tab
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 6 * uiS) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 13 * uiS, weight: .semibold))
                        Text(tab.rawValue)
                            .font(.system(size: 12.5 * txtS, weight: active ? .semibold : .medium, design: .rounded))
                    }
                    .foregroundStyle(active ? .black : .white.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9 * uiS)
                    .background(Capsule().fill(active ? Color.white : Color.clear))
                }
            }
        }
        .padding(4 * uiS)
        .background(liquidGlassCapsule)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .padding(.top, 4)
    }

    private var liquidGlassCapsule: some View {
        Capsule()
            .fill(.ultraThinMaterial)
            .overlay(
                Capsule().stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.22), Color.white.opacity(0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
            )
    }

    private var liquidGlassCircle: some View {
        Circle()
            .fill(.ultraThinMaterial)
            .overlay(
                Circle().stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.22), Color.white.opacity(0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
            )
    }
}

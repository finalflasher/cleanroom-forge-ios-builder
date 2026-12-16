import SwiftUI

struct GalleryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [SavedSphereItem] = []
    @State private var viewerPayload: GalleryViewerPayload?
    @State private var isLoadingItem = false

    private let accentGold = Color(red: 1.0, green: 0.84, blue: 0.04)

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.04, green: 0.05, blue: 0.08).ignoresSafeArea()

                if items.isEmpty {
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
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(items) { item in
                                SphereThumbnailCard(item: item, accentGold: accentGold) {
                                    openItem(item)
                                } onDelete: {
                                    try? FileManager.default.removeItem(at: item.url)
                                    reload()
                                }
                            }
                        }
                        .padding(16)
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
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(accentGold)
                }
            }
            .onAppear { reload() }
            // Using item-bound fullScreenCover guarantees payload is ALWAYS non-nil (never a blank black screen!)
            .fullScreenCover(item: $viewerPayload) { payload in
                SphereViewer360Sheet(
                    edrImage: payload.image,
                    fileURL: payload.url,
                    isEDR: true
                )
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
    }
}

private struct SphereThumbnailCard: View {
    let item: SavedSphereItem
    let accentGold: Color
    let onTap: () -> Void
    let onDelete: () -> Void

    @State private var thumb: UIImage?

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    if let uiImage = thumb {
                        Image(uiImage: uiImage)
                            .resizable()
                            .allowedDynamicRange(.high)
                            .scaledToFill()
                            .frame(height: 112)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                            .frame(height: 112)
                    }

                    Text("EDR 360°")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(accentGold, in: Capsule())
                        .padding(6)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(item.width)×\(item.height)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    Spacer()
                }
            }
            .padding(8)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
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

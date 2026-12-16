import SwiftUI

struct GalleryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [SavedSphereItem] = []
    @State private var selectedImage: UIImage?
    @State private var selectedURL: URL?
    @State private var showViewer = false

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
                                    if let img = GPanoMetadataWriter.loadEDRUIImage(from: item.url) {
                                        selectedImage = img
                                        selectedURL = item.url
                                        showViewer = true
                                    }
                                } onDelete: {
                                    try? FileManager.default.removeItem(at: item.url)
                                    reload()
                                }
                            }
                        }
                        .padding(16)
                    }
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
            .fullScreenCover(isPresented: $showViewer) {
                if let img = selectedImage {
                    SphereViewer360Sheet(edrImage: img, fileURL: selectedURL, isEDR: true)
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

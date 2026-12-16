import SwiftUI

struct GalleryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [SavedSphereItem] = []
    @State private var selectedImage: UIImage?
    @State private var selectedURL: URL?
    @State private var showViewer = false

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.05, green: 0.07, blue: 0.11).ignoresSafeArea()

                if items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "globe.americas.fill")
                            .font(.system(size: 46))
                            .foregroundStyle(.cyan.opacity(0.75))
                        Text("No PhotoSpheres Yet")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("Align the center ring over the blue target dots to capture your first 360° HDR PhotoSphere.")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.65))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 36)
                    }
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(items) { item in
                                SphereThumbnailCard(item: item) {
                                    if let img = UIImage(contentsOfFile: item.url.path) {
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
                        .foregroundStyle(.cyan)
                }
            }
            .onAppear { reload() }
            .fullScreenCover(isPresented: $showViewer) {
                if let img = selectedImage {
                    SphereViewer360Sheet(image: img, fileURL: selectedURL)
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
    let onTap: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    if let uiImage = UIImage(contentsOfFile: item.url.path) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFill()
                            .frame(height: 112)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.white.opacity(0.08))
                            .frame(height: 112)
                    }

                    Text("360°")
                        .font(.caption2.bold())
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.cyan, in: Capsule())
                        .padding(6)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(item.width)×\(item.height)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Spacer()
                }
            }
            .padding(8)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
        }
        .contextMenu {
            Button(role: .destructive, action: onDelete) {
                Label("Delete PhotoSphere", systemImage: "trash")
            }
        }
    }
}

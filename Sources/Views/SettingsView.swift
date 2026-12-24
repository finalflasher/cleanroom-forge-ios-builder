import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings = KinoSettings.shared
    @ObservedObject var repo = KinoRepository.shared
    @State private var showResetConfirm = false

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
                    // Playback & Casting
                    settingsGroup("PLAYBACK & CASTING") {
                        HStack(spacing: 12) {
                            settingsIcon("sparkles.tv.fill", color: .blue)
                            Text("Default Quality")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                            Spacer()
                            Picker("", selection: $settings.preferredQuality) {
                                ForEach(StreamQualityPreference.allCases) { q in
                                    Text(q.rawValue).tag(q)
                                }
                            }
                            .labelsHidden()
                            .tint(.blue)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)

                        glassDivider

                        HStack(spacing: 12) {
                            settingsIcon("lock.shield.fill", color: .green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Lock-Screen / Screen-Off Playback")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                Text("Keeps movies playing on TV & External Displays when locked")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            Spacer()
                            Toggle("", isOn: $settings.lockScreenCastKeepAlive)
                                .labelsHidden()
                                .tint(.green)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)

                        glassDivider

                        HStack(spacing: 12) {
                            settingsIcon("pip.fill", color: .indigo)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Auto Picture-in-Picture")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                Text("Continues local video in floating PiP when switching apps")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            Spacer()
                            Toggle("", isOn: $settings.autoPiP)
                                .labelsHidden()
                                .tint(.green)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }

                    // Content & Safety
                    settingsGroup("CONTENT & SAFETY") {
                        HStack(spacing: 12) {
                            settingsIcon("hand.raised.fill", color: .red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Restrict 18+ Content")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                Text("Hides adult or mature titles from Home, Library & Search")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            Spacer()
                            Toggle("", isOn: $settings.restrict18Plus)
                                .labelsHidden()
                                .tint(.green)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }

                    // Kino Google Photos Albums
                    settingsGroup("KINO GOOGLE PHOTOS ALBUMS") {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Main 1080p/4K Library URL", systemImage: "photo.stack.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.62))
                            TextField("https://photos.google.com/share/...", text: $settings.mainAlbumUrl)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.footnote.monospaced())
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(10)
                                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .padding(14)

                        glassDivider

                        VStack(alignment: .leading, spacing: 6) {
                            Label("4K Vault Album URL", systemImage: "4k.tv.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.62))
                            TextField("https://photos.google.com/share/...", text: $settings.vault4KAlbumUrl)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.footnote.monospaced())
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(10)
                                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .padding(14)

                        glassDivider

                        Button {
                            settings.resetDefaultAlbums()
                        } label: {
                            HStack(spacing: 12) {
                                settingsIcon("arrow.uturn.backward", color: .orange)
                                Text("Restore Default Kino Albums")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.orange)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                        }
                    }

                    // Optional Credentials
                    settingsGroup("OPTIONAL CREDENTIALS") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Google Photos Cookie (Optional for private albums)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.62))
                            TextField("Paste Cookie header if needed", text: $settings.cookieHeader)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.footnote)
                                .padding(10)
                                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .padding(14)

                        glassDivider

                        VStack(alignment: .leading, spacing: 6) {
                            Text("TMDB API Key (Optional — Zero-key IMDb & Wikipedia active)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.62))
                            TextField("TMDB v3 API key", text: $settings.tmdbApiKey)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.footnote)
                                .padding(10)
                                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .padding(14)
                    }

                    // Library Status & Actions
                    settingsGroup("LIBRARY & SYNC") {
                        HStack(spacing: 12) {
                            settingsIcon("film.stack.fill", color: .purple)
                            Text("Main Library")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                            Spacer()
                            Text("\(repo.groupedMainCatalog.count) items (\(repo.mainMovies.count) files)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)

                        glassDivider

                        HStack(spacing: 12) {
                            settingsIcon("4k.tv.fill", color: .cyan)
                            Text("4K Vault")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                            Spacer()
                            Text("\(repo.vault4KMovies.count) titles")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)

                        glassDivider

                        Button {
                            Task { await repo.refreshAll(force: true) }
                        } label: {
                            HStack(spacing: 12) {
                                settingsIcon("arrow.clockwise", color: .blue)
                                Text("Sync All Albums Now")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.blue)
                                Spacer()
                                if repo.isLoadingMain || repo.isLoadingVault {
                                    ProgressView().tint(.white)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                        }

                        glassDivider

                        Button {
                            showResetConfirm = true
                        } label: {
                            HStack(spacing: 12) {
                                settingsIcon("trash.fill", color: .red)
                                Text("Clear Metadata Cache & Resync")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.red)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                        }
                    }

                    // Version Footer
                    HStack {
                        Spacer()
                        Text("Kino iOS · v1.1.0 (Build 2) · Liquid Glass")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.38))
                        Spacer()
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 120)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Settings")
            .alert("Clear Cache & Resync?", isPresented: $showResetConfirm) {
                Button("Cancel", role: .cancel) {}
                Button("Clear & Sync", role: .destructive) {
                    Task { await repo.clearCacheAndReload() }
                }
            } message: {
                Text("This will refresh all movie titles, nested series, and posters from your Kino albums.")
            }
        }
    }

    private func settingsGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.bold))
                .tracking(0.8)
                .foregroundStyle(.white.opacity(0.48))
                .padding(.leading, 8)

            VStack(spacing: 0) {
                content()
            }
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(.white.opacity(0.14), lineWidth: 0.6)
            )
        }
    }

    private func settingsIcon(_ systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var glassDivider: some View {
        Rectangle()
            .fill(.white.opacity(0.09))
            .frame(height: 0.6)
            .padding(.leading, 56)
    }
}

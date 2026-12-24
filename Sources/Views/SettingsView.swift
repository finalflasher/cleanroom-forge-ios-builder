import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings = KinoSettings.shared
    @ObservedObject var repo = KinoRepository.shared
    @State private var showResetConfirm = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Playback & Casting") {
                    Picker("Default Quality", selection: $settings.preferredQuality) {
                        ForEach(StreamQualityPreference.allCases) { q in
                            Text(q.rawValue).tag(q)
                        }
                    }

                    Toggle(isOn: $settings.lockScreenCastKeepAlive) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Lock-Screen / Screen-Off Playback")
                            Text("Keeps movies running on TV & External Displays when iPhone locks")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $settings.autoPiP) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Auto Picture-in-Picture")
                            Text("Continues local playback in floating PiP when switching apps")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Content & Safety") {
                    Toggle("Restrict 18+ Content", isOn: $settings.restrict18Plus)
                }

                Section("Kino Google Photos Albums") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Main 1080p/4K Library URL")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("https://photos.google.com/share/...", text: $settings.mainAlbumUrl)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("4K Vault Album URL")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("https://photos.google.com/share/...", text: $settings.vault4KAlbumUrl)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote)
                    }

                    Button("Restore Default Kino Albums") {
                        settings.resetDefaultAlbums()
                    }
                }

                Section("Optional Credentials") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Google Photos Cookie (Optional for private albums)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Paste Cookie header if needed", text: $settings.cookieHeader)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("TMDB API Key (Optional — Zero-key IMDb & Wikipedia active)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("TMDB v3 API key", text: $settings.tmdbApiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote)
                    }
                }

                Section("Library Status") {
                    HStack {
                        Text("Main Library")
                        Spacer()
                        Text("\(repo.mainMovies.count) titles")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("4K Vault")
                        Spacer()
                        Text("\(repo.vault4KMovies.count) titles")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await repo.refreshAll(force: true) }
                    } label: {
                        Label("Sync All Albums Now", systemImage: "arrow.clockwise")
                    }
                    Button(role: .destructive) {
                        showResetConfirm = true
                    } label: {
                        Label("Clear Metadata Cache & Resync", systemImage: "trash")
                    }
                }

                Section("About Kino") {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text("1.0.0 (Build 1)")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
            .alert("Clear Cache & Resync?", isPresented: $showResetConfirm) {
                Button("Cancel", role: .cancel) {}
                Button("Clear & Sync", role: .destructive) {
                    Task { await repo.clearCacheAndReload() }
                }
            } message: {
                Text("This will refresh all movie titles and posters from your Kino albums.")
            }
        }
    }
}

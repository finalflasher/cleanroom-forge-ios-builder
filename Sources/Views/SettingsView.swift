import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings = KinoSettings.shared
    @ObservedObject var repo = KinoRepository.shared
    @ObservedObject var downloads = OfflineDownloadManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showResetConfirm = false
    @State private var showDeleteDownloadsConfirm = false
    @State private var showPinSetupAlert = false
    @State private var showPinUnlockAlert = false
    @State private var pinInput = ""
    @State private var pinError: String? = nil

    var body: some View {
        NavigationStack {
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.14, green: 0.18, blue: 0.28))

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        // Appearance & Panels
                        settingsGroup("PANELS & DISPLAY") {
                            HStack(spacing: 12) {
                                settingsIcon("archivebox")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Show Archives Panel")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Text("Adds Archives shortcut to the top bar")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                Spacer()
                                Toggle("", isOn: $settings.showArchivesTab)
                                    .labelsHidden()
                                    .tint(Color.white.opacity(0.42))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            frostedDivider

                            HStack(spacing: 12) {
                                settingsIcon("magnifyingglass")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Include Archives in Search")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Text("Show archived titles in Home search results")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                Spacer()
                                Toggle("", isOn: $settings.includeArchivesInSearch)
                                    .labelsHidden()
                                    .tint(Color.white.opacity(0.42))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            frostedDivider

                            HStack(spacing: 12) {
                                settingsIcon("sparkles")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Portrait Cinema Ambient Glow")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Text("Soft ambient color behind portrait playback")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                Spacer()
                                Toggle("", isOn: $settings.ambientGlowEnabled)
                                    .labelsHidden()
                                    .tint(Color.white.opacity(0.42))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }

                        // Playback & Audio
                        settingsGroup("PLAYBACK & AUDIO") {
                            HStack(spacing: 12) {
                                settingsIcon("sparkles.tv")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Stream Quality")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Text("Automatic quality & fast seek optimization")
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.5))
                                }
                                Spacer()
                                Picker("", selection: $settings.preferredQuality) {
                                    ForEach(StreamQualityPreference.allCases) { q in
                                        Text(q.displayName).tag(q)
                                    }
                                }
                                .labelsHidden()
                                .tint(.white.opacity(0.85))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            frostedDivider

                            HStack(spacing: 12) {
                                settingsIcon("waveform")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Default Audio Delay")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    let sign = settings.defaultAudioDelayMs > 0 ? "+" : ""
                                    Text("\(sign)\(settings.defaultAudioDelayMs) ms (Bluetooth / Soundbar sync)")
                                        .font(.caption)
                                        .foregroundStyle(settings.defaultAudioDelayMs == 0 ? .white.opacity(0.55) : .cyan)
                                }
                                Spacer()
                                HStack(spacing: 6) {
                                    Button {
                                        settings.defaultAudioDelayMs = max(-500, settings.defaultAudioDelayMs - 50)
                                    } label: {
                                        Image(systemName: "minus")
                                            .font(.caption.bold())
                                            .foregroundStyle(.white)
                                            .frame(width: 28, height: 28)
                                            .background(Color.white.opacity(0.10), in: Circle())
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        settings.defaultAudioDelayMs = min(1000, settings.defaultAudioDelayMs + 50)
                                    } label: {
                                        Image(systemName: "plus")
                                            .font(.caption.bold())
                                            .foregroundStyle(.white)
                                            .frame(width: 28, height: 28)
                                            .background(Color.white.opacity(0.10), in: Circle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            frostedDivider

                            HStack(spacing: 12) {
                                settingsIcon("moon.stars")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Night Mode (Dialogue Boost)")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Text("Clarifies voices & softens loud explosions")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                Spacer()
                                Toggle("", isOn: $settings.nightModeEnabled)
                                    .labelsHidden()
                                    .tint(Color.white.opacity(0.42))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            frostedDivider

                            HStack(spacing: 12) {
                                settingsIcon("forward.end")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Auto-Next Episode")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Text("10s countdown before playing next episode")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                Spacer()
                                Toggle("", isOn: $settings.autoNextEpisode)
                                    .labelsHidden()
                                    .tint(Color.white.opacity(0.42))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            frostedDivider

                            HStack(spacing: 12) {
                                settingsIcon("lock.shield")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Lock-Screen / Screen-Off Playback")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Text("Keeps movies playing on TV & displays when locked")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                Spacer()
                                Toggle("", isOn: $settings.lockScreenCastKeepAlive)
                                    .labelsHidden()
                                    .tint(Color.white.opacity(0.42))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            frostedDivider

                            HStack(spacing: 12) {
                                settingsIcon("pip")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Auto Picture-in-Picture")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Text("Starts PiP on home swipe & auto-restores on return")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                Spacer()
                                Toggle("", isOn: $settings.autoPiP)
                                    .labelsHidden()
                                    .tint(Color.white.opacity(0.42))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }

                        // Content & Safety (with 4-digit 18+ PIN Lock)
                        settingsGroup("CONTENT & SAFETY") {
                            HStack(spacing: 12) {
                                settingsIcon("hand.raised")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Restrict 18+ Content")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Text(settings.kidsPin.isEmpty ? "Hides adult titles across Home, Archives & Search" : "Protected by 4-digit PIN lock")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.55))
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { settings.restrict18Plus },
                                    set: { newValue in
                                        if !newValue && !settings.kidsPin.isEmpty {
                                            pinInput = ""
                                            pinError = nil
                                            showPinUnlockAlert = true
                                        } else {
                                            settings.restrict18Plus = newValue
                                        }
                                    }
                                ))
                                .labelsHidden()
                                .tint(Color.white.opacity(0.42))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)

                            frostedDivider

                            Button {
                                pinInput = ""
                                pinError = nil
                                showPinSetupAlert = true
                            } label: {
                                HStack(spacing: 12) {
                                    settingsIcon("lock")
                                    Text(settings.kidsPin.isEmpty ? "Set 4-Digit 18+ PIN Lock" : "Change / Remove 18+ PIN Lock")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Spacer()
                                    Text(settings.kidsPin.isEmpty ? "Off" : "Active")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(settings.kidsPin.isEmpty ? .white.opacity(0.45) : .green)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            }
                        }

                        // Offline Downloads Storage
                        settingsGroup("OFFLINE DOWNLOADS") {
                            HStack(spacing: 12) {
                                settingsIcon("arrow.down.circle")
                                Text("Downloaded Titles")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                Spacer()
                                Text("\(downloads.downloads.count) · \(MovieTitleFormatter.formatSize(downloads.totalDownloadedBytes))")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)

                            if !downloads.downloads.isEmpty {
                                frostedDivider
                                Button {
                                    showDeleteDownloadsConfirm = true
                                } label: {
                                    HStack(spacing: 12) {
                                        settingsIcon("trash", isDestructive: true)
                                        Text("Delete All Offline Downloads")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.red.opacity(0.92))
                                        Spacer()
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                }
                            }
                        }

                        // Kino Google Photos Albums
                        settingsGroup("CINEMON GOOGLE PHOTOS ALBUMS") {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("Main Library URL", systemImage: "photo.stack")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.62))
                                TextField("https://photos.google.com/share/...", text: $settings.mainAlbumUrl)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.footnote)
                                    .foregroundStyle(.white.opacity(0.9))
                                    .padding(10)
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .padding(14)

                            frostedDivider

                            VStack(alignment: .leading, spacing: 6) {
                                Label("Archives Album URL", systemImage: "archivebox")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.62))
                                TextField("https://photos.google.com/share/...", text: $settings.vault4KAlbumUrl)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.footnote)
                                    .foregroundStyle(.white.opacity(0.9))
                                    .padding(10)
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .padding(14)

                            frostedDivider

                            Button {
                                settings.resetDefaultAlbums()
                            } label: {
                                HStack(spacing: 12) {
                                    settingsIcon("arrow.uturn.backward")
                                    Text("Restore Default Cinemon Albums")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white.opacity(0.88))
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
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .padding(14)

                            frostedDivider

                            VStack(alignment: .leading, spacing: 6) {
                                Text("TMDB API Key (Optional — Cinemeta + IMDb active)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.62))
                                TextField("TMDB v3 API key", text: $settings.tmdbApiKey)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.footnote)
                                    .padding(10)
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .padding(14)

                            frostedDivider

                            VStack(alignment: .leading, spacing: 6) {
                                Text("OpenSubtitles API Key (Optional for faster .srt downloads)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.62))
                                TextField("OpenSubtitles REST API key", text: $settings.openSubtitlesApiKey)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .font(.footnote)
                                    .padding(10)
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .padding(14)
                        }

                        // Library Status & Actions
                        settingsGroup("LIBRARY & SYNC") {
                            HStack(spacing: 12) {
                                settingsIcon("film.stack")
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

                            frostedDivider

                            HStack(spacing: 12) {
                                settingsIcon("archivebox")
                                Text("Archives")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                Spacer()
                                Text("\(repo.vault4KMovies.count) titles")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)

                            frostedDivider

                            HStack(spacing: 12) {
                                settingsIcon("checkmark.circle")
                                Text("Watched History")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                Spacer()
                                Text("\(repo.watchedCount) completed")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)

                            frostedDivider

                            Button {
                                Task { await repo.refreshAll(force: true) }
                            } label: {
                                HStack(spacing: 12) {
                                    settingsIcon("arrow.clockwise")
                                    Text("Sync All Albums Now")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                    Spacer()
                                    if repo.isLoadingMain || repo.isLoadingVault {
                                        ProgressView().tint(.white)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            }

                            frostedDivider

                            Button {
                                showResetConfirm = true
                            } label: {
                                HStack(spacing: 12) {
                                    settingsIcon("trash", isDestructive: true)
                                    Text("Clear Poster Cache & Resync")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.red.opacity(0.92))
                                    Spacer()
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            }
                        }

                        // Version Footer
                        HStack {
                            Spacer()
                            Text("Cinemon · v1.11.1 (Build 13)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.36))
                            Spacer()
                        }
                        .padding(.top, 4)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 44)
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .frostedCircle(strokeOpacity: 0.14)
                    }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .alert("Clear Cache & Resync?", isPresented: $showResetConfirm) {
                Button("Cancel", role: .cancel) {}
                Button("Clear & Sync", role: .destructive) {
                    Task { await repo.clearCacheAndReload() }
                }
            } message: {
                Text("This will refresh all movie titles, nested series, and multi-source posters from your Cinemon albums.")
            }
            .alert("Delete All Offline Downloads?", isPresented: $showDeleteDownloadsConfirm) {
                Button("Cancel", role: .cancel) {}
                Button("Delete All", role: .destructive) {
                    downloads.deleteAllDownloads()
                }
            } message: {
                Text("This will free up \(MovieTitleFormatter.formatSize(downloads.totalDownloadedBytes)) of storage on your iPhone.")
            }
            .alert("18+ PIN Lock", isPresented: $showPinSetupAlert) {
                SecureField("Enter 4-digit PIN (or leave empty to remove)", text: $pinInput)
                    .keyboardType(.numberPad)
                Button("Cancel", role: .cancel) {}
                Button("Save PIN") {
                    let digits = pinInput.filter { $0.isNumber }
                    if digits.isEmpty {
                        settings.kidsPin = ""
                    } else if digits.count == 4 {
                        settings.kidsPin = digits
                        settings.restrict18Plus = true
                    }
                }
            } message: {
                Text("Enter a 4-digit PIN to lock the 18+ restriction toggle. Leave blank and tap Save to remove PIN.")
            }
            .alert("Enter 4-Digit PIN", isPresented: $showPinUnlockAlert) {
                SecureField("PIN", text: $pinInput)
                    .keyboardType(.numberPad)
                Button("Cancel", role: .cancel) {}
                Button("Unlock") {
                    if pinInput == settings.kidsPin {
                        settings.restrict18Plus = false
                    }
                }
            } message: {
                Text("Enter your 18+ PIN to turn off content restriction.")
            }
        }
    }

    private func settingsGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .tracking(0.9)
                .foregroundStyle(.white.opacity(0.45))
                .padding(.leading, 8)

            VStack(spacing: 0) {
                content()
            }
            .frostedSurface(cornerRadius: 18, strokeOpacity: 0.09)
        }
    }

    private func settingsIcon(_ systemName: String, isDestructive: Bool = false) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(isDestructive ? Color.red.opacity(0.88) : Color.white.opacity(0.86))
            .frame(width: 28, height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isDestructive ? Color.red.opacity(0.11) : Color.white.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isDestructive ? Color.red.opacity(0.20) : Color.white.opacity(0.10), lineWidth: 0.5)
            )
    }

    private var frostedDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.07))
            .frame(height: 0.5)
            .padding(.leading, 54)
    }
}

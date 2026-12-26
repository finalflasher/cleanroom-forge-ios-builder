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

    var body: some View {
        ZStack(alignment: .top) {
        NavigationStack {
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.14, green: 0.18, blue: 0.28))

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        // Primary Categories (Clean Apple-style Hub)
                        settingsGroup("GENERAL") {
                            NavigationLink {
                                playbackSettingsPage
                            } label: {
                                categoryRow(
                                    icon: "play.circle",
                                    title: "Playback & Casting",
                                    subtitle: "Quality, Night Mode, PiP & Lock-Screen",
                                    trailing: settings.preferredQuality.displayName
                                )
                            }
                            .buttonStyle(.plain)

                            frostedDivider

                            NavigationLink {
                                librarySettingsPage
                            } label: {
                                categoryRow(
                                    icon: "archivebox",
                                    title: "Library & Archives",
                                    subtitle: "Archives visibility, search & album sync",
                                    trailing: "\(repo.groupedMainCatalog.count) titles"
                                )
                            }
                            .buttonStyle(.plain)

                            frostedDivider

                            NavigationLink {
                                safetySettingsPage
                            } label: {
                                categoryRow(
                                    icon: "hand.raised",
                                    title: "Parental Controls",
                                    subtitle: "18+ restriction & 4-digit PIN lock",
                                    trailing: settings.restrict18Plus ? "18+ On" : "Off"
                                )
                            }
                            .buttonStyle(.plain)

                            frostedDivider

                            NavigationLink {
                                downloadsSettingsPage
                            } label: {
                                categoryRow(
                                    icon: "arrow.down.circle",
                                    title: "Downloads & Storage",
                                    subtitle: "Offline movies & local storage",
                                    trailing: downloads.downloads.isEmpty ? "Empty" : MovieTitleFormatter.formatSize(downloads.totalDownloadedBytes)
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        // Sources & Quick Actions
                        settingsGroup("SOURCES & SYNC") {
                            NavigationLink {
                                sourcesSettingsPage
                            } label: {
                                categoryRow(
                                    icon: "link",
                                    title: "Albums & API Keys",
                                    subtitle: "Google Photos URLs & optional keys",
                                    trailing: nil
                                )
                            }
                            .buttonStyle(.plain)

                            frostedDivider

                            Button {
                                Task { await repo.refreshAll(force: true) }
                            } label: {
                                HStack(spacing: 12) {
                                    settingsIcon("arrow.clockwise")
                                    Text("Sync All Albums Now")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Spacer()
                                    if repo.isLoadingMain || repo.isLoadingVault {
                                        ProgressView()
                                            .tint(.white)
                                            .scaleEffect(0.85)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            }
                            .buttonStyle(.plain)
                        }

                        // Minimal App Version Footer
                        HStack {
                            Spacer()
                            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.12.2"
                            Text("Cinemon \(version)")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white.opacity(0.32))
                            Spacer()
                        }
                        .padding(.top, 4)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 40)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.88))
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

        // Extended top obsidian bleed (-110pt above top bezel to +44pt) for zero top edge line on swipe-down
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0.0),
                .init(color: Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.85), location: 0.32),
                .init(color: Color(red: 0.03, green: 0.035, blue: 0.05), location: 0.68),
                .init(color: Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.0), location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: 154)
        .offset(y: -110)
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
        }
    }

    // MARK: - Sub-Page 1: Playback & Casting

    private var playbackSettingsPage: some View {
        settingsSubPage(title: "Playback & Casting") {
            settingsGroup("VIDEO & AUDIO") {
                HStack(spacing: 12) {
                    settingsIcon("sparkles.tv")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Stream Quality")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                        Text("Automatic quality & fast seek optimization")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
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

                toggleRow(
                    icon: "moon.stars",
                    title: "Night Mode (Dialogue Boost)",
                    subtitle: "Clarifies voices & softens loud explosions",
                    isOn: $settings.nightModeEnabled
                )

                frostedDivider

                toggleRow(
                    icon: "forward.end",
                    title: "Auto-Next Episode",
                    subtitle: "10s countdown before playing next episode",
                    isOn: $settings.autoNextEpisode
                )
            }

            settingsGroup("BACKGROUND & TV CASTING") {
                toggleRow(
                    icon: "lock.shield",
                    title: "Lock-Screen / Screen-Off Playback",
                    subtitle: "Keeps movies playing on TV & displays when locked",
                    isOn: $settings.lockScreenCastKeepAlive
                )

                frostedDivider

                toggleRow(
                    icon: "pip",
                    title: "Auto Picture-in-Picture",
                    subtitle: "Starts PiP on home swipe & auto-restores on return",
                    isOn: $settings.autoPiP
                )
            }
        }
    }

    // MARK: - Sub-Page 2: Library & Archives

    private var librarySettingsPage: some View {
        settingsSubPage(title: "Library & Archives") {
            settingsGroup("ARCHIVES VISIBILITY") {
                toggleRow(
                    icon: "archivebox",
                    title: "Show Archives Panel",
                    subtitle: "Adds Archives shortcut to the top bar",
                    isOn: $settings.showArchivesTab
                )

                frostedDivider

                toggleRow(
                    icon: "magnifyingglass",
                    title: "Include Archives in Search",
                    subtitle: "Show archived titles in Home search results",
                    isOn: $settings.includeArchivesInSearch
                )
            }

            settingsGroup("LIBRARY STATUS") {
                infoRow(icon: "film.stack", title: "Main Library", value: "\(repo.groupedMainCatalog.count) items (\(repo.mainMovies.count) files)")
                frostedDivider
                infoRow(icon: "archivebox", title: "Archives", value: "\(repo.vault4KMovies.count) titles")
                frostedDivider
                infoRow(icon: "checkmark.circle", title: "Watched History", value: "\(repo.watchedCount) completed")
            }

            settingsGroup("MAINTENANCE") {
                Button {
                    showResetConfirm = true
                } label: {
                    HStack(spacing: 12) {
                        settingsIcon("trash", isDestructive: true)
                        Text("Clear Cache & Resync Library")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.red.opacity(0.92))
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Sub-Page 3: Parental Controls

    private var safetySettingsPage: some View {
        settingsSubPage(title: "Parental Controls") {
            settingsGroup("CONTENT RESTRICTION") {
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
                            .foregroundStyle(settings.kidsPin.isEmpty ? .white.opacity(0.45) : .white.opacity(0.92))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Sub-Page 4: Downloads & Storage

    private var downloadsSettingsPage: some View {
        settingsSubPage(title: "Downloads & Storage") {
            settingsGroup("OFFLINE STORAGE") {
                infoRow(
                    icon: "arrow.down.circle",
                    title: "Downloaded Titles",
                    value: "\(downloads.downloads.count) · \(MovieTitleFormatter.formatSize(downloads.totalDownloadedBytes))"
                )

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
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Sub-Page 5: Albums & API Keys

    private var sourcesSettingsPage: some View {
        settingsSubPage(title: "Albums & API Keys") {
            settingsGroup("GOOGLE PHOTOS ALBUMS") {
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
                .buttonStyle(.plain)
            }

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
        }
    }

    // MARK: - Reusable Minimal Monochrome Components

    private func settingsSubPage<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        ZStack {
            KinoAmbientBackdrop(accent: Color(red: 0.14, green: 0.18, blue: 0.28))

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    content()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 40)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
    }

    private func categoryRow(icon: String, title: String, subtitle: String, trailing: String?) -> some View {
        HStack(spacing: 12) {
            settingsIcon(icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.52))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.48))
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.32))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private func toggleRow(icon: String, title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            settingsIcon(icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(Color.white.opacity(0.42))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func infoRow(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 12) {
            settingsIcon(icon)
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
            Spacer()
            Text(value)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.55))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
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

import SwiftUI
import UIKit

struct AppManagerView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case user = "User"
        case bloat = "Bloatware"
        case system = "System"
        case disabled = "Disabled"
        var id: String { rawValue }
    }

    @ObservedObject var controller: TVPilotController
    @State private var filter: Filter = .user
    @State private var searchText: String = ""
    @State private var actionFeedback: String? = nil

    private var uiS: CGFloat { CGFloat(controller.uiScale) }
    private var txtS: CGFloat { CGFloat(controller.textScale) }

    private var filteredApps: [TVAppItem] {
        let base: [TVAppItem]
        switch filter {
        case .user:
            base = controller.tvApps.filter { !$0.isSystem && !$0.isDisabled }
        case .bloat:
            base = controller.tvApps.filter { $0.isLikelyBloat }
        case .system:
            base = controller.tvApps.filter { $0.isSystem && !$0.isDisabled }
        case .disabled:
            base = controller.tvApps.filter { $0.isDisabled }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter { $0.packageName.lowercased().contains(q) || $0.displayName.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 10 * uiS) {
            searchAndFilterBar

            if let fb = actionFeedback {
                Text(fb)
                    .font(.system(size: 11.5 * txtS, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 12 * uiS)
                    .padding(.vertical, 6 * uiS)
                    .background(Capsule().fill(.ultraThinMaterial))
                    .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75))
            }

            if controller.isLoadingApps {
                Spacer()
                ProgressView("Loading TV packages…")
                    .font(.system(size: 13 * txtS, design: .rounded))
                    .tint(.white)
                Spacer()
            } else if controller.connectedDevice == nil {
                Spacer()
                Text("Connect to your Android TV first to manage apps & safe debloat.")
                    .font(.system(size: 13.5 * txtS, design: .rounded))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Spacer()
            } else if filteredApps.isEmpty {
                Spacer()
                VStack(spacing: 10 * uiS) {
                    Text(controller.tvApps.isEmpty ? "Tap Refresh to scan installed TV apps." : "No matching packages in \(filter.rawValue).")
                        .font(.system(size: 13 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.55))
                    if controller.tvApps.isEmpty {
                        Button("Scan TV Apps") {
                            Task { await controller.loadTVApps() }
                        }
                        .font(.system(size: 13 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 16 * uiS)
                        .padding(.vertical, 8 * uiS)
                        .background(Capsule().fill(Color.white))
                    }
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 9 * uiS) {
                        ForEach(filteredApps) { app in
                            appRow(app)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
        }
        .onAppear {
            if controller.connectedDevice != nil && controller.tvApps.isEmpty && !controller.isLoadingApps {
                Task { await controller.loadTVApps() }
            }
        }
    }

    private var searchAndFilterBar: some View {
        VStack(spacing: 8 * uiS) {
            HStack(spacing: 8 * uiS) {
                HStack(spacing: 6 * uiS) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13 * uiS))
                        .foregroundStyle(.white.opacity(0.5))
                    TextField("Search package or app…", text: $searchText)
                        .font(.system(size: 13.5 * txtS, design: .rounded))
                        .foregroundStyle(.white)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                .padding(.horizontal, 12 * uiS)
                .padding(.vertical, 8 * uiS)
                .background(Capsule().fill(.ultraThinMaterial))
                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.75))

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task { await controller.loadTVApps() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13.5 * uiS, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34 * uiS, height: 34 * uiS)
                        .background(Circle().fill(.ultraThinMaterial))
                        .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.75))
                }
                .disabled(controller.isLoadingApps || controller.connectedDevice == nil)
            }

            HStack(spacing: 6 * uiS) {
                ForEach(Filter.allCases) { f in
                    let active = filter == f
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        filter = f
                    } label: {
                        Text(f.rawValue)
                            .font(.system(size: 11.5 * txtS, weight: active ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(active ? .black : .white.opacity(0.8))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6.5 * uiS)
                            .background(Capsule().fill(active ? Color.white : Color.white.opacity(0.08)))
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private func appRow(_ app: TVAppItem) -> some View {
        VStack(alignment: .leading, spacing: 8 * uiS) {
            HStack(spacing: 8 * uiS) {
                VStack(alignment: .leading, spacing: 2 * uiS) {
                    Text(app.displayName)
                        .font(.system(size: 14 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(app.packageName)
                        .font(.system(size: 11 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                Spacer()
                if app.isDisabled {
                    Text("Disabled")
                        .font(.system(size: 10 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8 * uiS)
                        .padding(.vertical, 3 * uiS)
                        .background(Capsule().fill(Color.orange.opacity(0.14)))
                }
            }

            HStack(spacing: 8 * uiS) {
                if !app.isDisabled {
                    miniBtn("Launch", icon: "play.fill", filled: true) {
                        runAppAction("Launched \(app.displayName)") {
                            await controller.launchTVApp(app.packageName)
                        }
                    }
                    miniBtn("Stop", icon: "stop.fill") {
                        runAppAction("Stopped \(app.displayName)") {
                            await controller.forceStopTVApp(app.packageName)
                        }
                    }
                    miniBtn("Disable", icon: "minus.circle", destructive: true) {
                        runAppAction("Disabled \(app.displayName) (reversible)") {
                            await controller.setTVAppEnabled(app.packageName, enabled: false)
                        }
                    }
                } else {
                    miniBtn("Restore", icon: "arrow.uturn.backward.circle.fill", filled: true) {
                        runAppAction("Restored \(app.displayName)") {
                            await controller.setTVAppEnabled(app.packageName, enabled: true)
                        }
                    }
                }
            }
        }
        .padding(13 * uiS)
        .background(
            RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.75)
                )
        )
    }

    private func miniBtn(
        _ title: String,
        icon: String,
        filled: Bool = false,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 11.5 * txtS, weight: .semibold, design: .rounded))
                .foregroundStyle(filled ? .black : (destructive ? Color.red.opacity(0.9) : .white.opacity(0.88)))
                .padding(.horizontal, 11 * uiS)
                .padding(.vertical, 5.5 * uiS)
                .background(
                    Capsule().fill(filled ? Color.white : (destructive ? Color.red.opacity(0.14) : Color.white.opacity(0.09)))
                )
        }
    }

    private func runAppAction(_ label: String, op: @escaping () async -> Void) {
        Task {
            await op()
            actionFeedback = label
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if actionFeedback == label { actionFeedback = nil }
        }
    }
}

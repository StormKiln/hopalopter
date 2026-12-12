import MWPCore
import MWPKit
import SwiftUI

/// Family tab: listeners, family sync and downloads. Changes sit behind a grown-up check: press
/// and hold the grown-ups card for 2 seconds to unlock editing for 5 minutes
/// (`GrownUpCheck.swift`). The hold is on the card, not the page, so the page scrolls freely.
struct FamilyView: View {
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @State private var editing: Profile?
  @State private var adding = false
  @State private var addingDevice = false

  var body: some View {
    TimelineView(.periodic(from: .now, by: 10)) { context in
      let unlocked = app.familyGate.isUnlocked()
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          Text("Family")
            .font(.serif(34, .largeTitle))
            .foregroundStyle(palette.ink)
            .padding(.top, 6)
            .padding(.bottom, 14)
            .accessibilityAddTraits(.isHeader)

          GrownUpCard(gate: Bindable(app).familyGate)

          if !unlocked, app.pendingPairingURL != nil {
            Text(
              "To join your family, press and hold the box above for "
                + "\(GrownUpGate.spoken(app.familyGate.holdDuration))."
            )
            .font(.sans(15, .semibold, .subheadline))
            .foregroundStyle(palette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .accessibilityIdentifier("family.pendingLink")
          }

          SectionHeader(title: "Listeners")
          VStack(spacing: 0) {
            ForEach(app.who.profiles) { profile in
              Button {
                editing = profile
              } label: {
                HStack(spacing: 14) {
                  AvatarView(
                    symbol: profile.avatar.symbol, colorHex: profile.avatar.colorHex, size: 48,
                    ringWidth: 0)
                  Text(profile.name)
                    .font(.sans(19, .bold, .title3))
                    .foregroundStyle(palette.ink)
                  Spacer()
                  if unlocked {
                    Image(systemName: "chevron.right")
                      .font(.system(size: 15, weight: .semibold))
                      .foregroundStyle(palette.inkSoft)
                  }
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 68)
                .contentShape(Rectangle())
              }
              .buttonStyle(RowButtonStyle())
              .disabled(!unlocked || app.isPairing)
              .accessibilityLabel(profile.name)
              .accessibilityHint(unlocked ? "Edit" : "Unlock changes above to edit")
              if unlocked || profile.id != app.who.profiles.last?.id {
                Rectangle().fill(palette.line).frame(height: 1).padding(.leading, 78)
              }
            }
            if unlocked {
              Button {
                adding = true
              } label: {
                HStack(spacing: 14) {
                  Image(systemName: "plus")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 48, height: 48)
                    .overlay(
                      Circle().strokeBorder(
                        palette.line, style: StrokeStyle(lineWidth: 2, dash: [5, 4])))
                  Text("Add someone").font(.sans(19, .bold, .title3))
                  Spacer()
                }
                .foregroundStyle(palette.inkSoft)
                .padding(.horizontal, 16)
                .frame(minHeight: 68)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .disabled(app.isPairing)
            }
          }
          .background(RoundedRectangle(cornerRadius: 24).fill(palette.surface))
          .clipShape(RoundedRectangle(cornerRadius: 24))

          if unlocked { StartKidModeSection() }

          SyncSection(
            unlocked: unlocked, now: context.date,
            connect: { app.connectRequest = AppContainer.ConnectRequest() },
            addDevice: { addingDevice = true })

          DownloadsSection(unlocked: unlocked)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 32)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
        .grownUpHold(Bindable(app).familyGate)
      }
      .clearsMiniPlayer()
    }
    .background(palette.bg.ignoresSafeArea())
    .rootNavigationBar()
    .sheet(item: $editing) { profile in ProfileEditorView(mode: .edit(profile)) }
    .sheet(isPresented: $adding) { ProfileEditorView(mode: .add) }
    .sheet(isPresented: $addingDevice) { AddDeviceView() }
    .onAppear(perform: takePendingLink)
    .onChange(of: app.pendingPairingURL) { takePendingLink() }
    .onChange(of: app.familyGate) { takePendingLink() }
    .onChange(of: app.isPairing) { takePendingLink() }
    #if DEBUG
      .task(id: app.sync.status) {
        guard DebugLaunch.takeShowAddDevice(status: app.sync.status) else { return }
        app.connectRequest = nil  // close "Connected" first
        try? await Task.sleep(for: .seconds(1))
        addingDevice = true
      }
    #endif
  }

  /// A `mwp://pair` link waits for the grown-up check, then opens Connect to confirm it.
  private func takePendingLink() {
    guard let url = app.pendingPairingURL, app.familyGate.isUnlocked(),
      !app.isPairing
    else {
      return
    }
    app.pendingPairingURL = nil
    editing = nil
    adding = false
    addingDevice = false
    app.connectRequest = AppContainer.ConnectRequest(url: url)
  }
}

/// Storage used, Download everything, mobile data, keeping the next stories ready, and
/// per-collection removal.
private struct DownloadsSection: View {
  let unlocked: Bool
  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @State private var usage: Int64?
  @State private var downloaded: [String: Int] = [:]
  @State private var removing: StoryCollection?

  private var doneCount: Int { app.downloads.state.values.filter { $0 == .done }.count }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SectionHeader(
        title: "Downloads",
        caption: usage.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) })
      VStack(spacing: 0) {
        Button {
          if let index = app.catalog.index { app.downloads.downloadEverything(index: index) }
        } label: {
          Label("Download everything", systemImage: "arrow.down.circle")
            .font(.sans(17, .semibold))
            .foregroundStyle(palette.ink)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .padding(.horizontal, 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!unlocked || app.catalog.index == nil)
        .opacity(unlocked ? 1 : 0.5)
        divider
        Toggle(isOn: Binding(get: { app.downloads.allowCellular }, set: app.setAllowCellular)) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Use mobile data").font(.sans(17, .semibold)).foregroundStyle(palette.ink)
            Text("Otherwise stories download on Wi-Fi.")
              .font(.sans(13, .regular, .footnote))
              .foregroundStyle(palette.inkSoft)
          }
        }
        .tint(palette.firefly)
        .padding(.horizontal, 16)
        .frame(minHeight: 64)
        .disabled(!unlocked)
        divider
        keepReadyRows
        ForEach(app.catalog.index?.collections ?? []) { collection in
          divider
          collectionRow(collection)
        }
      }
      .background(RoundedRectangle(cornerRadius: 24).fill(palette.surface))
      .clipShape(RoundedRectangle(cornerRadius: 24))
    }
    .task(id: doneCount) { await reload() }
    .confirmationDialog(
      "Remove downloads?",
      isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
      titleVisibility: .visible, presenting: removing
    ) { collection in
      Button("Remove \(collection.title)", role: .destructive) {
        Task {
          if let index = app.catalog.index {
            // The playing story may be one of these files: unload it (place saved, listeners
            // kept so Continue still offers it) rather than delete audio out from under the
            // player.
            if let current = app.engine.current,
              index.collection(forEpisode: current.id)?.id == collection.id
            {
              await app.engine.unload()
            }
            await app.downloads.remove(collectionId: collection.id, index: index)
          }
          await reload()
        }
      }
    } message: { _ in
      Text("Stories will stream until they download again.")
    }
  }

  /// "Keep the next stories ready" and how many; with the reason when it is held back.
  @ViewBuilder private var keepReadyRows: some View {
    @Bindable var auto = app.autoDownloads
    Toggle(isOn: $auto.isEnabled) {
      VStack(alignment: .leading, spacing: 2) {
        Text("Keep the next stories ready").font(.sans(17, .semibold)).foregroundStyle(palette.ink)
        Text("Downloads each listener's story and the ones after it.")
          .font(.sans(13, .regular, .footnote))
          .foregroundStyle(palette.inkSoft)
      }
    }
    .tint(palette.firefly)
    .padding(.horizontal, 16)
    .frame(minHeight: 64)
    .disabled(!unlocked)
    .accessibilityIdentifier("downloads.keepReady")
    if auto.isEnabled {
      divider
      VStack(alignment: .leading, spacing: 8) {
        Text("Stories ready for each listener")
          .font(.sans(17, .semibold)).foregroundStyle(palette.ink)
          .accessibilityAddTraits(.isHeader)
        HStack(spacing: 8) {
          ForEach(Array(AutoDownloader.windowRange), id: \.self) { n in
            let selected = auto.window == n
            Button {
              auto.window = n
            } label: {
              Text("\(n)")
                .font(.sans(17, .bold, .body))
                .foregroundStyle(palette.ink)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(
                  RoundedRectangle(cornerRadius: 12)
                    .fill(selected ? palette.firefly : palette.bg)
                )
                .overlay(
                  RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(
                      selected ? palette.ink : palette.line, lineWidth: selected ? 2 : 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(n == 1 ? "1 story" : "\(n) stories")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("downloads.window.\(n)")
          }
        }
        .opacity(unlocked ? 1 : 0.5)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .disabled(!unlocked)
    }
    if let reason = Self.reason(for: auto.status) {
      divider
      Label(reason, systemImage: "exclamationmark.circle")
        .font(.sans(15, .semibold, .subheadline))
        .foregroundStyle(palette.berry)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .padding(.horizontal, 16)
        .accessibilityIdentifier("downloads.autoStatus")
    }
    divider
  }

  /// Why the next stories are not being fetched, when it is not the user's own doing.
  private static func reason(for status: AutoDownloadStatus) -> String? {
    switch status {
    case .off, .ready: nil
    case .lowPowerMode: "Paused while Low Power Mode is on"
    case .notEnoughSpace: "Not enough free space"
    }
  }

  private var divider: some View {
    Rectangle().fill(palette.line).frame(height: 1).padding(.leading, 16)
  }

  private func collectionRow(_ collection: StoryCollection) -> some View {
    let total = episodeCount(collection.id)
    let have = downloaded[collection.id] ?? 0
    return HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(collection.title).font(.sans(17, .semibold)).foregroundStyle(palette.ink)
        Text("\(have) of \(total) stories downloaded")
          .font(.sans(13, .regular, .footnote))
          .foregroundStyle(palette.inkSoft)
      }
      Spacer()
      if unlocked && have > 0 {
        Button("Remove") { removing = collection }
          .font(.sans(15, .semibold, .subheadline))
          .foregroundStyle(palette.berry)
          .frame(minHeight: 44)
          .accessibilityLabel("Remove downloads of \(collection.title)")
      }
    }
    .padding(.horizontal, 16)
    .frame(minHeight: 64)
  }

  private func episodeCount(_ id: String) -> Int {
    guard let index = app.catalog.index else { return 0 }
    return index.seasons(inCollection: id).reduce(0) { $0 + index.episodes(inSeason: $1.id).count }
  }

  private func reload() async {
    usage = await app.files.usage()
    guard let index = app.catalog.index else { return }
    var counts: [String: Int] = [:]
    for collection in index.collections {
      var n = 0
      for season in index.seasons(inCollection: collection.id) {
        for episode in index.episodes(inSeason: season.id) {
          if await app.files.localURL(for: episode) != nil { n += 1 }
        }
      }
      counts[collection.id] = n
    }
    downloaded = counts
  }
}

import MWPCore
import MWPKit
import SwiftUI

/// Add or edit a listener: name, kid or grown-up, animal and colour (from `AvatarCatalog`).
struct ProfileEditorView: View {
  enum Mode {
    case add
    case edit(Profile)
  }

  let mode: Mode
  /// Called after a save with the created profile (nil after an edit or delete).
  var onSaved: (Profile?) -> Void = { _ in }
  /// Shown inline (onboarding) rather than in a sheet: no Cancel, bigger title.
  var inline = false

  @Environment(AppContainer.self) private var app
  @Environment(\.palette) private var palette
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var symbol = AvatarCatalog.symbols[0]
  @State private var colorHex = AvatarCatalog.colors[0]
  /// A new listener is a kid, as this is a family story app.
  @State private var kind = ListenerKind.kid
  @State private var error: String?
  @State private var saving = false
  @State private var confirmDelete = false
  @FocusState private var nameFocused: Bool

  init(mode: Mode, inline: Bool = false, onSaved: @escaping (Profile?) -> Void = { _ in }) {
    self.mode = mode
    self.inline = inline
    self.onSaved = onSaved
    if case .edit(let p) = mode {
      _name = State(initialValue: p.name)
      _symbol = State(initialValue: p.avatar.symbol)
      _colorHex = State(initialValue: p.avatar.colorHex)
      _kind = State(initialValue: p.kind)
    }
  }

  private var isEdit: Bool {
    if case .edit = mode { return true }
    return false
  }

  private var canSave: Bool {
    !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !saving && !app.isPairing
  }

  var body: some View {
    if inline {
      content
    } else {
      NavigationStack {
        content
          .navigationTitle(isEdit ? "Edit listener" : "Add someone")
          .navigationBarTitleDisplayMode(.inline)
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              Button("Cancel") { dismiss() }
            }
          }
      }
      .presentationDetents([.large])
    }
  }

  private var content: some View {
    ScrollView {
      VStack(spacing: 24) {
        AvatarView(symbol: symbol, colorHex: colorHex, size: 112, ringWidth: 0)
          .padding(.top, inline ? 4 : 16)
          .animation(.spring(response: 0.3, dampingFraction: 0.6), value: symbol)

        VStack(alignment: .leading, spacing: 8) {
          Text("Name").font(.sans(15, .semibold, .subheadline)).foregroundStyle(palette.inkSoft)
          TextField("Name", text: $name, prompt: Text("Their name"))
            .font(.sans(20, .bold, .title3))
            .foregroundStyle(palette.ink)
            .textInputAutocapitalization(.words)
            .submitLabel(.done)
            .focused($nameFocused)
            .padding(.horizontal, 18)
            .frame(minHeight: 56)
            .background(RoundedRectangle(cornerRadius: 18).fill(palette.surface))
        }

        kindPicker

        picker(title: "Animal") {
          ForEach(AvatarCatalog.symbols, id: \.self) { s in
            Button {
              symbol = s
            } label: {
              Text(s)
                .font(.system(size: 30))
                .frame(width: 56, height: 56)
                .background(Circle().fill(s == symbol ? palette.fireflyGlow : palette.surface))
                .overlay(
                  Circle().strokeBorder(s == symbol ? palette.firefly : .clear, lineWidth: 3))
            }
            .buttonStyle(SquishButtonStyle(scale: 0.9))
            .accessibilityLabel(Self.animalName(s))
            .accessibilityAddTraits(s == symbol ? .isSelected : [])
          }
        }

        picker(title: "Colour") {
          ForEach(Array(AvatarCatalog.colors.enumerated()), id: \.element) { i, hex in
            Button {
              colorHex = hex
            } label: {
              Circle()
                .fill(Color(hexString: hex) ?? .gray)
                .frame(width: 48, height: 48)
                .overlay(Circle().strokeBorder(palette.ink, lineWidth: hex == colorHex ? 3 : 0))
                .frame(width: 56, height: 56)
            }
            .buttonStyle(SquishButtonStyle(scale: 0.9))
            .accessibilityLabel("Colour \(i + 1)")
            .accessibilityAddTraits(hex == colorHex ? .isSelected : [])
          }
        }

        if let error {
          Text(error).font(.sans(15)).foregroundStyle(palette.berry)
        }

        Button(action: save) {
          Text(isEdit ? "Save" : (inline ? "Add listener" : "Add"))
            .font(.sans(20, .bold, .title3))
            .foregroundStyle(palette.surface)
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(Capsule().fill(palette.ink))
        }
        .buttonStyle(SquishButtonStyle())
        .disabled(!canSave)
        .opacity(canSave ? 1 : 0.4)

        if case .edit(let profile) = mode {
          Button(role: .destructive) {
            confirmDelete = true
          } label: {
            Text("Remove \(profile.name)")
              .font(.sans(17, .semibold))
              .foregroundStyle(palette.berry)
              .frame(maxWidth: .infinity, minHeight: 56)
          }
          .confirmationDialog(
            "Remove \(profile.name)?", isPresented: $confirmDelete, titleVisibility: .visible
          ) {
            Button("Remove", role: .destructive) { delete(profile) }
          } message: {
            Text("Their places and story counts are removed from every device.")
          }
        }
      }
      .padding(.horizontal, 24)
      .padding(.bottom, 32)
      .frame(maxWidth: 560)
      .frame(maxWidth: .infinity)
    }
    .scrollDismissesKeyboard(.interactively)
    .background(palette.bg.ignoresSafeArea())
  }

  /// "Kid / Grown-up": two big options, one always chosen. Kid mode only offers kids.
  private var kindPicker: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Kid / Grown-up")
        .font(.sans(15, .semibold, .subheadline)).foregroundStyle(palette.inkSoft)
        // Read as words, not "slash".
        .accessibilityLabel("Kid or grown-up")
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) { kindButtons }
        VStack(spacing: 8) { kindButtons }
      }
    }
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder private var kindButtons: some View {
    ForEach(ListenerKind.offered, id: \.self) { option in
      // A kind this build does not know counts as a kid, and stays as it is unless one is tapped.
      let selected = option.isGrownUp == kind.isGrownUp
      Button {
        kind = option
      } label: {
        HStack(spacing: 8) {
          if selected {
            Image(systemName: "checkmark")
              .font(.system(size: 15, weight: .bold))
              .accessibilityHidden(true)
          }
          Text(Self.kindTitle(option)).font(.sans(17, .bold, .headline))
        }
        .foregroundStyle(palette.ink)
        .frame(maxWidth: .infinity, minHeight: 56)
        .background(
          RoundedRectangle(cornerRadius: 18).fill(selected ? palette.fireflyGlow : palette.surface)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 18)
            .strokeBorder(selected ? palette.firefly : .clear, lineWidth: 3))
      }
      .buttonStyle(SquishButtonStyle(scale: 0.95))
      .accessibilityLabel(Self.kindTitle(option))
      .accessibilityHint(Self.kindHint(option))
      .accessibilityAddTraits(selected ? .isSelected : [])
      .accessibilityIdentifier("profile.kind.\(option.rawValue)")
    }
  }

  static func kindTitle(_ kind: ListenerKind) -> String {
    kind.isGrownUp ? "Grown-up" : "Kid"
  }

  static func kindHint(_ kind: ListenerKind) -> String {
    kind.isGrownUp ? "Kid mode will not offer them" : "Kid mode can be started for them"
  }

  private func picker<C: View>(title: String, @ViewBuilder _ items: () -> C) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(title).font(.sans(15, .semibold, .subheadline)).foregroundStyle(palette.inkSoft)
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 56), spacing: 8)], spacing: 8) {
        items()
      }
    }
  }

  private func save() {
    saving = true
    error = nil
    Task {
      defer { saving = false }
      do {
        switch mode {
        case .add:
          let p = try await app.createProfile(
            name: name, symbol: symbol, colorHex: colorHex, kind: kind)
          onSaved(p)  // the caller selects the new listener before the change is applied
          await app.profilesChanged()
        case .edit(var p):
          p.name = name
          p.avatar = Avatar(symbol: symbol, colorHex: colorHex)
          p.kind = kind
          try await app.updateProfile(p)
          await app.profilesChanged()
          onSaved(nil)
        }
        if !inline { dismiss() }
      } catch let e as ProfileValidationError {
        error = Self.message(e)
      } catch is AppContainer.PairingInProgress {
        error = Self.pairingText
      } catch {
        self.error = "Couldn't save. Please try again."
      }
    }
  }

  private func delete(_ profile: Profile) {
    Task {
      do {
        try await app.deleteProfile(id: profile.id)
        await app.profilesChanged()
        onSaved(nil)
        dismiss()
      } catch is AppContainer.PairingInProgress {
        self.error = Self.pairingText
      } catch {
        self.error = "Couldn't remove. Please try again."
      }
    }
  }

  static let pairingText = "This device is joining your family. Try again in a moment."

  static func message(_ e: ProfileValidationError) -> String {
    switch e {
    case .nameEmpty: "Add a name."
    case .nameTooLong: "That name is too long (60 letters at most)."
    case .nameInvalidCharacters: "That name has characters that can't be used."
    case .symbolTooLong: "Pick an animal."
    case .badColor: "Pick a colour."
    }
  }

  static func animalName(_ symbol: String) -> String {
    let names: [String: String] = [
      "🐰": "Rabbit", "🐻": "Bear", "🦉": "Owl", "🦊": "Fox", "🐸": "Frog", "🦔": "Hedgehog",
      "🐢": "Tortoise", "🦄": "Unicorn", "🐝": "Bee", "🐞": "Ladybird", "🦋": "Butterfly",
      "🐿️": "Squirrel",
    ]
    return names[symbol] ?? symbol
  }
}

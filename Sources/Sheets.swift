import SwiftUI

@MainActor struct PlaylistChooser: View {
    let library: Library
    let song: Track
    let added: (String) -> Void
    @State private var playlists: [MusicPlaylist]
    @State private var working: Bool
    @State private var saving = false
    @State private var failure: String?

    init(library: Library, song: Track, added: @escaping (String) -> Void) {
        self.library = library
        self.song = song
        self.added = added
        if let server = library.server, let cached = library.cachedPlaylists {
            _playlists = State(initialValue: cached.filter { $0.owner == nil || $0.owner == server.username })
            _working = State(initialValue: false)
        } else {
            _playlists = State(initialValue: [])
            _working = State(initialValue: true)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if working && playlists.isEmpty { DelayedProgressView() }
            if let failure {
                Text(failure).font(.callout).foregroundStyle(mutedText)
            } else if !working && playlists.isEmpty {
                Text("No editable playlists.").foregroundStyle(mutedText)
            }
            if !playlists.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(playlists) { playlist in
                            Button {
                                saving = true
                                failure = nil
                                Task {
                                    defer { saving = false }
                                    do {
                                        try await library.addToPlaylist(song, playlist: playlist)
                                        added(playlist.name)
                                    } catch {
                                        failure = error.localizedDescription
                                    }
                                }
                            } label: {
                                Label(playlist.name, systemImage: "music.note.list")
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(SubtleButton(row: true))
                            .disabled(saving)
                        }
                    }
                }
                .frame(height: min(240, CGFloat(playlists.count) * 34))
            }
        }
        .padding(15)
        .frame(width: 255)
        .task {
            defer { working = false }
            guard let server = library.server else { return }
            do {
                let result = try await server.request("getPlaylists").playlists?.playlist ?? []
                try Task.checkCancellation()
                library.cachePlaylists(result)
                playlists = result.filter { $0.owner == nil || $0.owner == server.username }
            } catch {
                if !Task.isCancelled && playlists.isEmpty { failure = error.localizedDescription }
            }
        }
    }
}

enum ServerConnectionMode: Identifiable {
    case existing, newServer, newUser
    var id: Self { self }
}

@MainActor struct ConnectionSheet: View {
    let library: Library
    let mode: ServerConnectionMode
    let close: () -> Void

    private enum ProtocolChoice: String, CaseIterable, Identifiable {
        case https, http
        var id: Self { self }
    }
    enum Field: Hashable { case address, username, password }
    enum ReturnOutcome: Equatable { case focus(Field), connect, none }

    nonisolated static func returnOutcome(
        from field: Field?,
        address: String,
        username: String,
        password: String,
        working: Bool
    ) -> ReturnOutcome {
        guard !working else { return .none }
        let hasAddress = !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasUsername = !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasPassword = !password.isEmpty
        switch field {
        case .address:
            return .focus(.username)
        case .username:
            return .focus(.password)
        case .password, nil:
            if hasAddress && hasUsername && hasPassword { return .connect }
            if !hasAddress { return .focus(.address) }
            if !hasUsername { return .focus(.username) }
            return .focus(.password)
        }
    }

    @Environment(\.appClock) private var clock
    @FocusState private var focused: Field?
    @State private var scheme = ProtocolChoice.https
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var remember = false
    @State private var error: String?
    @State private var working = false

    private var initialField: Field { mode == .newUser ? .username : .address }

    private var canSubmit: Bool {
        !working
            && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !password.isEmpty
    }

    private var usesDefaultActionShortcut: Bool {
        canSubmit && focused != .address && focused != .username
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(mode == .newUser ? "Add User" : mode == .newServer ? "Add Server" : "Connect to a Music Server")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Grid(alignment: .leading, horizontalSpacing: 13, verticalSpacing: 9) {
                GridRow {
                    fieldLabel("Server")
                    field(focus: .address) {
                        HStack(spacing: 4) {
                            let protocolShape = RoundedRectangle(cornerRadius: Radius.small)
                            Menu {
                                ForEach(ProtocolChoice.allCases) { choice in
                                    Button(choice.rawValue + "://") { scheme = choice }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(scheme.rawValue + "://")
                                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                                }
                                .font(.callout)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(.white.opacity(0.055), in: protocolShape)
                            }
                            .menuStyle(.button)
                            .buttonStyle(.plain)
                            .menuIndicator(.hidden)
                            .modifier(ButtonFeedback(highlight: AnyShape(protocolShape)))
                            .accessibilityLabel("Protocol")
                            .accessibilityValue(scheme.rawValue + "://")
                            .fixedSize()
                            TextField("", text: $address, prompt: Text("music.example.com"))
                                .textFieldStyle(.plain)
                                .accessibilityLabel("Server Address")
                                .focused($focused, equals: .address)
                                .onSubmit { handleReturn(from: .address) }
                        }
                    }
                    .disabled(mode == .newUser)
                }
                GridRow {
                    fieldLabel("Username")
                    field(focus: .username) {
                        TextField("", text: $username)
                            .textFieldStyle(.plain)
                            .accessibilityLabel("Username")
                            .focused($focused, equals: .username)
                            .onSubmit { handleReturn(from: .username) }
                    }
                }
                GridRow {
                    fieldLabel("Password")
                    field(focus: .password) {
                        SecureField("", text: $password)
                            .textFieldStyle(.plain)
                            .accessibilityLabel("Password")
                            .focused($focused, equals: .password)
                            .onSubmit { handleReturn(from: .password) }
                    }
                }
                GridRow {
                    Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
                    Toggle("Remember Password in Keychain", isOn: $remember)
                        .toggleStyle(.checkbox)
                }
            }
            .disabled(working)
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button(action: close) {
                    Text("Cancel").padding(.horizontal, 6).padding(.vertical, 5)
                }
                    .buttonStyle(SubtleButton())
                    .keyboardShortcut(.cancelAction)
                    .disabled(working)
                Button(mode == .newUser ? "Add User" : "Connect") { Task { await connect() } }
                    .buttonStyle(SubtleButton(prominent: true, framed: true))
                    .keyboardShortcut(usesDefaultActionShortcut ? .defaultAction : nil)
                    .disabled(!canSubmit)
            }
        }
        .padding(24)
        .frame(width: 465)
        .foregroundStyle(textColor)
        .presentationBackground(surface)
        .interactiveDismissDisabled(working)
        .defaultFocus($focused, initialField)
        .onExitCommand { if !working { close() } }
        .onChange(of: address) { usePastedProtocol(address) }
        .onAppear {
            if mode != .newServer, let server = library.server ?? library.profile {
                usePastedProtocol(server.root.absoluteString)
                if mode == .existing { username = server.username }
            }
            remember = mode == .newUser || (mode == .existing && library.profile != nil)
        }
        .task {
            focused = initialField
            do { try await clock.sleep(for: .milliseconds(50)) } catch { return }
            if !Task.isCancelled && focused == nil {
                focused = initialField
            }
        }
    }

    private func handleReturn(from field: Field) {
        switch Self.returnOutcome(from: field, address: address, username: username, password: password, working: working) {
        case .focus(let next): focused = next
        case .connect: Task { await connect() }
        case .none: break
        }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title).font(.callout).foregroundStyle(mutedText).gridColumnAlignment(.trailing)
    }

    private func field<Content: View>(focus target: Field, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(.black.opacity(0.32), in: RoundedRectangle(cornerRadius: Radius.control))
            .contentShape(RoundedRectangle(cornerRadius: Radius.control))
            .onTapGesture { focused = target }
    }

    private func usePastedProtocol(_ input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = trimmed.range(of: "://"),
              let explicit = ProtocolChoice(rawValue: trimmed[..<separator.lowerBound].lowercased()) else { return }
        scheme = explicit
        address = String(trimmed[separator.upperBound...])
    }

    private func connect() async {
        working = true
        error = nil
        defer { working = false }
        do {
            let endpoint = address.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = endpoint.contains("://") ? endpoint : scheme.rawValue + "://" + endpoint
            let connection = try Server(address: url, username: username, password: password, allowLocalHTTP: scheme == .http)
            try await library.connect(connection, remember: remember)
            close()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

import SwiftUI

/// Kept by Settings while the user visits another pane. Only explicit saves
/// reach TrackerDirectory. Browser links never configure the API server.
struct TrackerSetup {
    var connections: [TrackerConnection]
    var editing: String?
    var adding = false
    var name = ""
    var url = ""
    var endpointDrafts: [String: String] = [:]
    var refreshing = false
    var status = ""

    var nameProblem: String? {
        guard !name.isEmpty else { return nil }
        guard let candidate = TrackerConnection.validated(name: name, endpoints: []) else {
            return "Start with a letter or digit. Use up to 64 letters, digits, hyphens or underscores. The name gh is reserved."
        }
        return connections.contains { $0.id == candidate.id } ? "This profile is already listed. Edit its browser links below." : nil
    }

    var newConnection: TrackerConnection? {
        guard nameProblem == nil else { return nil }
        let endpoints = url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [url]
        return TrackerConnection.validated(name: name, endpoints: endpoints)
    }

    func otherProfile(for address: String, excluding tracker: Tracker) -> String? {
        TrackerDirectory.matchingConnections(forBaseURL: address, in: connections)
            .first { $0.tracker != tracker }?.id
    }

    mutating func add() -> Bool {
        guard !refreshing, let newConnection else { return false }
        connections.append(newConnection)
        name = ""
        url = ""
        adding = false
        return true
    }

    func apply(to directory: TrackerDirectory, clearCache: () -> Void) {
        directory.replace(connections: connections, projects: directory.projects)
        clearCache()
    }

    /// The index identifies a particular occurrence even for duplicate legacy
    /// aliases. It is only valid for the original profile list and revision.
    struct LinkRemoval {
        let connection: TrackerConnection
        let index: Int
        let snapshot: TrackerDirectory.Configuration

        init?(_ connection: TrackerConnection, at index: Int, in directory: TrackerDirectory) {
            let snapshot = directory.configuration
            guard connection.endpoints.indices.contains(index), snapshot.connections.contains(connection) else { return nil }
            self.connection = connection
            self.index = index
            self.snapshot = snapshot
        }

        var message: String {
            let impact: String
            if connection.endpoints.count == 1 {
                impact = "Tickets will no longer open in a browser from this profile. Lookups will still work."
            } else if index == 0 {
                impact = "Tickets will open at \(connection.endpoints[1]) instead."
            } else {
                impact = "Tickets will still open at \(connection.endpoints[0])."
            }
            return "\(connection.endpoints[index])\n\n\(impact)\n\nRemoving the link stops detection, closes the card and clears cached titles, your pinned ticket, saved context and Developer notes."
        }

        private static let sheetID = NSUserInterfaceItemIdentifier("Nuncid.RemoveBrowserLink")

        // Detection owns a global Escape shortcut. Give only the focused
        // removal sheet first refusal, without changing registrations.
        @MainActor static func handleEscape(in keyWindow: NSWindow?, otherwise escapeInspection: () -> Void) {
            guard let sheet = keyWindow?.attachedSheet ?? keyWindow, sheet.identifier == sheetID,
                  let parent = sheet.sheetParent else {
                escapeInspection()
                return
            }
            parent.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        }

        @MainActor @discardableResult
        func present(on window: NSWindow?, confirm: @escaping () -> Void) -> NSAlert? {
            guard let window, window.isVisible, window.attachedSheet == nil else { return nil }
            let alert = NSAlert()
            alert.messageText = "Remove browser link from \(connection.id)?"
            alert.informativeText = message
            let cancel = alert.addButton(withTitle: "Cancel")
            cancel.keyEquivalent = "\u{1b}"
            let remove = alert.addButton(withTitle: "Remove Link")
            remove.hasDestructiveAction = true
            remove.keyEquivalent = ""
            alert.window.identifier = Self.sheetID
            alert.beginSheetModal(for: window) { [weak window] response in
                guard response == .alertSecondButtonReturn, window?.isVisible == true else { return }
                confirm()
            }
            return alert
        }
    }

    mutating func confirm(_ removal: LinkRemoval, in directory: TrackerDirectory) -> Bool {
        guard !refreshing, directory.configuration == removal.snapshot,
              connections == removal.snapshot.connections,
              let position = connections.firstIndex(of: removal.connection) else {
            status = "Trackers changed. Review the browser links and try again."
            return false
        }
        connections[position] = removal.connection.removingEndpoint(at: removal.index)
        return true
    }

    mutating func remove(_ connection: TrackerConnection) {
        connections.removeAll { $0.id == connection.id }
        endpointDrafts[connection.id] = nil
        if editing == connection.id { editing = nil }
    }
}

struct TrackerSettingsPage: View {
    @Binding var setup: TrackerSetup
    let settingsWindow: () -> NSWindow?
    let clearFailed: Bool
    let clearCache: () -> Void
    @State private var removing: TrackerConnection?
    @State private var counts: [Tracker: Int] = [:]

    private let saveHint = "Changing profiles or browser links stops detection, closes the card and clears cached titles and learned context."
    private let urlHint = "Use an HTTPS address without credentials, a query or a fragment."

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Trackers").font(.largeTitle.weight(.bold))
                Text("Choose the local paimos profiles Nuncid reads.").font(.title3).foregroundStyle(.secondary)
            }
            HStack {
                Button { refresh() } label: {
                    Label(setup.refreshing ? "Refreshing…" : "Refresh Projects", systemImage: "arrow.clockwise")
                }
                Spacer()
                Button {
                    setup.adding.toggle()
                    if setup.adding { setup.editing = nil }
                } label: {
                    Label(setup.adding ? "Cancel" : "Add Instance", systemImage: setup.adding ? "xmark" : "plus")
                }
            }
            .disabled(setup.refreshing)
            if clearFailed {
                HStack {
                    Label("Couldn’t clear all titles and context.", systemImage: "exclamationmark.triangle")
                    Button("Retry Forget", action: clearCache)
                }
            }
            if setup.adding { addForm }
            if !setup.status.isEmpty {
                Text(setup.status).font(.callout).lineLimit(3).help(setup.status)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if setup.connections.isEmpty {
                        Text("No instances selected. Add a profile to look up Paimos tickets.").foregroundStyle(.secondary)
                    }
                    ForEach(setup.connections) { connection in
                        profile(connection)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Read-only access", systemImage: "lock").font(.headline)
                        Text("Nuncid uses your existing paimos sign-in. Credentials stay in Keychain. Projects refresh at launch, when detection starts and when a new project key appears.")
                        Text("For plain ticket keys on screen, Nuncid checks the profiles that list the project. A matching ticket URL selects its profile directly. Numbers need nearby project context.")
                    }
                    .font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(1)
            }
        }
        .padding(.horizontal, 28).padding(.vertical, 24)
        .onAppear { updateCounts() }
        .onReceive(NotificationCenter.default.publisher(for: .nuncidProjectsRefreshed).receive(on: RunLoop.main)) { _ in
            updateCounts()
        }
        .alert("Remove \(removing?.id ?? "") from Nuncid?",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { connection in
            Button("Cancel", role: .cancel) {}
            Button("Remove from Nuncid", role: .destructive) {
                setup.remove(connection)
                save()
            }
        } message: { _ in
            Text("This removes its browser links and cached projects from Nuncid. Your local paimos profile and sign-in stay in place. \(saveHint)")
        }
    }

    private var addForm: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("Sign in first with paimos auth login.").font(.callout).foregroundStyle(.secondary)
                TextField("Local paimos profile name", text: $setup.name)
                if let problem = setup.nameProblem { warning(problem) }
                HStack {
                    TextField("Browser URL (optional)", text: $setup.url)
                    Button("Add Instance") {
                        if setup.add() { save() }
                    }
                    .disabled(setup.newConnection == nil)
                }
                if !setup.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   TrackerConnection.validatedEndpoint(setup.url) == nil {
                    warning(urlHint)
                } else if let new = setup.newConnection, let address = new.endpoints.first,
                          let other = setup.otherProfile(for: address, excluding: new.tracker) {
                    sharedAddressWarning(other)
                }
                Text(saveHint).font(.callout).foregroundStyle(.secondary)
            }
        }
        .disabled(setup.refreshing)
    }

    private func profile(_ connection: TrackerConnection) -> some View {
        let count = counts[connection.tracker, default: 0]
        return SettingsCard {
            DisclosureGroup(isExpanded: Binding(
                get: { setup.editing == connection.id },
                set: { expanded in
                    setup.editing = expanded ? connection.id : nil
                    if expanded { setup.adding = false }
                }
            )) {
                editor(connection)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(connection.id).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text(connection.endpoints.first ?? "No browser link")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        if setup.editing != connection.id, connection.endpoints.contains(where: {
                            setup.otherProfile(for: $0, excluding: connection.tracker) != nil
                        }) {
                            warning("Shared address. Expand to review.")
                        }
                    }
                    Spacer()
                    Text(count == 1 ? "1 cached project" : "\(count) cached projects")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                }
            }
        }
    }

    private func editor(_ connection: TrackerConnection) -> some View {
        let draft = setup.endpointDrafts[connection.id] ?? ""
        let candidate = connection.addingEndpoint(draft)
        return VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text("Tickets open at the primary URL. Links must match exactly one profile. Your local profile chooses the API server.")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(Array(connection.endpoints.enumerated()), id: \.offset) { index, endpoint in
                HStack {
                    Text(endpoint).textSelection(.enabled).font(.callout)
                    Spacer()
                    if index == 0 {
                        Text("Primary").font(.callout.weight(.medium))
                    } else {
                        Button("Make Primary") { update(connection.makingPrimary(at: index)) }
                            .accessibilityLabel("Make \(endpoint) primary")
                    }
                    Button {
                        guard let removal = TrackerSetup.LinkRemoval(connection, at: index, in: .shared) else { return }
                        removal.present(on: settingsWindow()) {
                            if setup.confirm(removal, in: .shared) { save() }
                        }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove browser link…")
                    .accessibilityLabel("Remove browser link \(endpoint) from \(connection.id)…")
                }
                if let other = setup.otherProfile(for: endpoint, excluding: connection.tracker) {
                    sharedAddressWarning(other)
                }
            }
            HStack {
                TextField("New HTTPS browser endpoint", text: Binding(
                    get: { setup.endpointDrafts[connection.id] ?? "" },
                    set: { setup.endpointDrafts[connection.id] = $0 }
                ))
                Button("Add Endpoint") {
                    guard let candidate else { return }
                    setup.endpointDrafts[connection.id] = nil
                    update(candidate)
                }
                .disabled(candidate == nil)
            }
            if !draft.isEmpty, candidate == nil {
                warning(TrackerConnection.validatedEndpoint(draft) == nil ? urlHint : "This address is already listed.")
            } else if let address = candidate?.endpoints.last,
                      let other = setup.otherProfile(for: address, excluding: connection.tracker) {
                sharedAddressWarning(other)
            }
            Text(saveHint).font(.callout).foregroundStyle(.secondary)
            Button("Remove from Nuncid…", role: .destructive) { removing = connection }
                .accessibilityLabel("Remove \(connection.id) from Nuncid")
        }
        .padding(.top, 10)
        .disabled(setup.refreshing)
    }

    private func sharedAddressWarning(_ profile: String) -> some View {
        warning("Also listed on \(profile). To look up tickets by link, keep this address on just one profile.")
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle").font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func update(_ connection: TrackerConnection) {
        guard let index = setup.connections.firstIndex(where: { $0.id == connection.id }) else { return }
        setup.connections[index] = connection
        save()
    }

    private func save() {
        setup.apply(to: .shared, clearCache: clearCache)
        updateCounts()
        refresh()
    }

    private func updateCounts() {
        counts = Dictionary(grouping: TrackerDirectory.shared.projects, by: \.tracker).mapValues(\.count)
    }

    private func refresh() {
        setup.refreshing = true
        setup.status = ""
        Task {
            setup.status = await TrackerDiscovery.shared.refresh(force: true)
            setup.refreshing = false
        }
    }
}

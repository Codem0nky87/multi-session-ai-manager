import SwiftUI

/// Create or edit a `Host`. Pure UI glue over `HostStore` (CRUD) and `KeyStore`
/// (generate / import / export key material). KeyStore calls are synchronous and
/// throwing — wrapped in do/catch and surfaced via an alert.
///
/// Presented in a dark "command-center" layout: a `ScrollView` of `GlassCard`
/// sections over `AppBackground`, with a pinned primary Save action. On a
/// successful save it fires a success toast via the shared `ToastCenter`.
struct HostEditView: View {
    let store: HostStore
    let keyStore: KeyStore
    let knownHosts: KnownHostsStore
    let onSaved: (Host, Bool) -> Void
    /// In the add-host wizard, validate and hand off the draft without saving.
    private let onContinue: ((Host) -> Void)?
    private let draftID: UUID

    /// nil ⇒ creating a new host; non-nil ⇒ editing the host with this id.
    private let existingID: UUID?

    @State private var name: String
    @State private var address: String
    @State private var port: Int
    @State private var username: String
    @State private var defaultWorkdir: String
    @State private var keyID: String
    @State private var agentUpdaterSetup: HostAgentUpdaterSetup
    @State private var gatekeeperPolicy: HostGatekeeperPolicy
    /// Not a field of the form: it is chosen in the add-host wizard, and
    /// changed only by setting Herdr up from here.
    @State private var kind: HostKind

    @State private var keyIDs: [String] = []

    // Import-key paste sheet.
    @State private var showImportSheet = false
    @State private var pastedPEM = ""

    // Show-public-key sheet.
    @State private var publicKeyText: String?

    // Install-key sheet payload (nil ⇒ closed).
    @State private var installPayload: InstallPayload?

    // Workdir picker sheet payload (nil ⇒ closed).
    @State private var workdirPayload: WorkdirPayload?

    // Error surfacing.
    @State private var errorMessage: String?
    @State private var showHostSetup = false
    @State private var showPortForwarding = false
    @State private var showAIAgents = false
    @State private var showPlugins = false
    @State private var showHostService = false
    @State private var showHerdrSetup = false
    @Environment(\.portForwardingManager) private var portForwarding
    /// Set while a key deletion is awaiting confirmation.
    @State private var pendingKeyDeletion: String?

    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toasts

    /// Pass `host` to edit an existing one; omit for a new host.
    init(
        store: HostStore,
        keyStore: KeyStore,
        knownHosts: KnownHostsStore,
        host: Host? = nil,
        onContinue: ((Host) -> Void)? = nil,
        onSaved: @escaping (Host, Bool) -> Void = { _, _ in }
    ) {
        self.store = store
        self.keyStore = keyStore
        self.knownHosts = knownHosts
        self.onSaved = onSaved
        self.onContinue = onContinue
        self.draftID = host?.id ?? UUID()
        self.existingID = onContinue == nil ? host?.id : nil
        _name = State(initialValue: host?.name ?? "")
        _address = State(initialValue: host?.address ?? "")
        _port = State(initialValue: host?.port ?? 22)
        _username = State(initialValue: host?.username ?? "")
        _defaultWorkdir = State(initialValue: host?.defaultWorkdir ?? "")
        _keyID = State(initialValue: host?.keyID ?? "")
        _agentUpdaterSetup = State(initialValue: host?.agentUpdaterSetup ?? .unchecked)
        _gatekeeperPolicy = State(initialValue: host?.gatekeeperPolicy ?? .manualApproval)
        _kind = State(initialValue: host?.kind ?? .herdr)
    }

    private var isValid: Bool {
        validationError == nil
    }

    private var validationError: Host.ValidationError? {
        do {
            _ = try candidateHost.validated()
            return nil
        } catch let error as Host.ValidationError {
            return error
        } catch {
            // `validated()` only ever throws `Host.ValidationError`; this arm
            // exists solely because the throw is untyped. Gate Save shut rather
            // than open on an impossible error.
            return .missingName
        }
    }

    /// Label for newly created/imported keys: the host name if given, else "ipad".
    private var keyLabel: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "ipad" : trimmed
    }

    private var editorContent: some View {
        ZStack {
            AppBackground()

            ScrollView {
                VStack(spacing: Theme.Space.lg) {
                    privateSSHSection
                    authSection
                    workdirSection
                    if onContinue == nil {
                        // The service, the agents and the plugins all live in
                        // Herdr or beside it. A terminal-only host has neither,
                        // and says so in their place.
                        if kind == .terminal {
                            terminalOnlySection
                        } else {
                            hostServiceSection
                            aiAgentsSection
                            pluginsSection
                        }
                        portForwardingSection
                    }
                    validationFeedback
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.vertical, Theme.Space.md)
            }
            .accessibilityIdentifier("host.editor.form")
            .scrollDismissesKeyboard(.interactively)
            // The Save/Next bar is a bottom INSET, not an overlay: the form ends
            // above it and scrolls clear of it, so no row is ever drawn underneath
            // (on a phone the overlay sat across the last fields of the form).
            .safeAreaInset(edge: .bottom, spacing: 0) { saveBar }
        }
    }

    private var editorWithKeySheets: some View {
        editorContent
        .navigationTitle(onContinue != nil ? "Add Host - Step 1 of 4" : (existingID == nil ? "Add Host" : "Edit Host"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.bg, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .onAppear { refreshKeyIDs() }
        // NOTE: SwiftUI only reliably presents ONE `.sheet` modifier per view —
        // stacking several on the same view makes all but the last flaky/dropped
        // (the install sheet would intermittently fail to present). Each sheet is
        // therefore hung off its OWN zero-size background view so they never
        // contend for the single presentation slot.
        .background(
            Color.clear.sheet(isPresented: $showImportSheet) { importSheet }
        )
        .background(
            Color.clear.sheet(item: Binding(
                get: { publicKeyText.map(IdentifiedText.init) },
                set: { if $0 == nil { publicKeyText = nil } }
            )) { wrapped in
                publicKeySheet(wrapped.text)
            }
        )
        .background(
            Color.clear.sheet(item: $installPayload) { payload in
                InstallKeySheet(
                    host: payload.host,
                    publicKey: payload.publicKey,
                    keyMaterial: payload.keyMaterial,
                    knownHosts: knownHosts,
                    initialUsername: username,
                    onDone: { newUsername in
                        username = newUsername
                        installPayload = nil
                    }
                )
            }
        )
        .background(
            Color.clear.sheet(item: $workdirPayload) { payload in
                WorkdirPickerSheet(
                    host: payload.host,
                    keyMaterial: payload.keyMaterial,
                    knownHosts: knownHosts,
                    startPath: defaultWorkdir,
                    onPick: { picked in
                        defaultWorkdir = picked
                        workdirPayload = nil
                    }
                )
            }
        )
    }

    var body: some View {
        editorWithKeySheets
        .background(
            Color.clear.sheet(isPresented: $showAIAgents) {
                if let host = pluginsHost {
                    HostAIAgentsSheet(
                        host: host,
                        keyStore: keyStore,
                        knownHosts: knownHosts,
                        onSetupChanged: persistUpdaterSetup
                    )
                }
            }
        )
        .background(
            Color.clear.sheet(isPresented: $showHostService) {
                if let host = pluginsHost {
                    HostServiceSheet(host: host, keyStore: keyStore, knownHosts: knownHosts,
                                     onSetupChanged: persistUpdaterSetup)
                }
            }
        )
        .background(
            Color.clear.sheet(isPresented: $showHerdrSetup) {
                if let host = savedHost {
                    AddHostWizardView(store: store, keyStore: keyStore, knownHosts: knownHosts,
                                      upgrading: host) { updated, _ in
                        // The wizard has saved it; the form follows, so that
                        // "Save" here does not put the old kind back.
                        kind = updated.kind
                        agentUpdaterSetup = updated.agentUpdaterSetup
                        gatekeeperPolicy = updated.gatekeeperPolicy
                    }
                    .preferredColorScheme(.dark)
                }
            }
        )
        .background(
            Color.clear.sheet(isPresented: $showPlugins) {
                if let host = pluginsHost {
                    HostPluginsSheet(host: host, keyStore: keyStore, knownHosts: knownHosts)
                }
            }
        )
        .background(
            Color.clear.sheet(isPresented: $showHostSetup) {
                HostSetupHelpSheet(
                    host: setupHost,
                    keyStore: keyStore,
                    knownHosts: knownHosts,
                    onUpdaterSetupChanged: persistUpdaterSetup
                )
            }
        )
        .background(
            Color.clear.sheet(isPresented: $showPortForwarding) {
                // The session belongs to the app's manager, so forwards started
                // here outlive this sheet and the host editor.
                if let host = portForwardingHost, let session = portForwarding?.session(for: host) {
                    HerdrPortForwardingSheet(session: session)
                        .preferredColorScheme(.dark)
                }
            }
        )

        .background(
            Color.clear.alert(
                SSHKeyDeletion.confirmationTitle,
                isPresented: Binding(
                    get: { pendingKeyDeletion != nil },
                    set: { if !$0 { pendingKeyDeletion = nil } }
                )
            ) {
                Button("Cancel", role: .cancel) { pendingKeyDeletion = nil }
                Button("Delete", role: .destructive) { confirmKeyDeletion() }
            } message: {
                Text(SSHKeyDeletion.confirmationMessage)
            }
        )
        .alert(
            "Host Setup Error",
            isPresented: errorIsPresented
        ) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var errorIsPresented: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }

    // MARK: - Sections

    private var privateSSHSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                SectionLabel(text: "SSH")
                Text("This address and port must be reachable from this device — over your VPN, tunnel, or local network.")
                    .font(Theme.body(13))
                    .foregroundStyle(Theme.textSecondary)
                DarkField(label: "Name", text: $name,
                          placeholder: "My server", autocapitalize: false,
                          accessibilityID: "host.name")
                DarkField(label: "Address", text: $address,
                          placeholder: "example.com", keyboard: .URL,
                          autocapitalize: false, autocorrect: false,
                          accessibilityID: "host.address")
                DarkField(label: "Port", value: $port,
                          accessibilityID: "host.port")
                DarkField(label: "Username", text: $username,
                          placeholder: "root", autocapitalize: false, autocorrect: false,
                          accessibilityID: "host.username")
            }
        }
    }

    @ViewBuilder
    private var validationFeedback: some View {
        if let validationError {
            Label(validationError.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.body(13))
                .foregroundStyle(Theme.warning)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Space.xs)
                .accessibilityIdentifier("host.validation.error")
        }
    }

    @ViewBuilder
    private var authSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                SectionLabel(text: "Authentication")

                if keyIDs.isEmpty {
                    Text("No keys yet. Generate or import one.")
                        .font(Theme.body(15))
                        .foregroundStyle(Theme.textSecondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("SSH KEY")
                            .font(Theme.label(12))
                            .foregroundStyle(Theme.textMuted)
                        Picker("Key", selection: $keyID) {
                            Text("None").tag("")
                            ForEach(keyIDs, id: \.self) { id in
                                Text(displayName(for: id)).tag(id)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(Theme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                                .fill(Theme.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 1)
                        )
                    }
                }

                VStack(spacing: Theme.Space.sm) {
                    GhostButton(title: "Generate new key", systemImage: "key.fill") {
                        generateKey()
                    }
                    GhostButton(title: "Import key…", systemImage: "square.and.arrow.down") {
                        pastedPEM = ""
                        showImportSheet = true
                    }
                    GhostButton(title: "Show public key", systemImage: "eye") {
                        showPublicKey()
                    }
                    .disabled(keyID.isEmpty)
                    .opacity(keyID.isEmpty ? 0.5 : 1)

                    GhostButton(title: "Delete key…", systemImage: "trash") {
                        requestKeyDeletion()
                    }
                    .disabled(keyID.isEmpty)
                    .opacity(keyID.isEmpty ? 0.5 : 1)
                    .accessibilityIdentifier("host.key.delete")
                }

                NeonButton(title: "Install key on host…",
                           systemImage: "arrow.up.forward.app",
                           enabled: !address.trimmingCharacters(in: .whitespaces).isEmpty) {
                    installKey()
                }
            }
        }
    }

    /// Forward a port on THIS host to the iPad.
    ///
    /// Lives here rather than in app settings because a tunnel is a property of
    /// one host: the ports worth forwarding on a dev box are not the ports worth
    /// forwarding on a build server, and the app-level version had to guess
    /// which host you meant from whichever tab happened to be active.
    ///
    /// Needs a SAVED host with a key: the sheet opens an authenticated SSH
    /// connection, and neither an unsaved draft nor a host without a key can
    /// provide one.
    private var portForwardingSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                SectionLabel(text: "Port forwarding")
                Text(portForwardingHost == nil
                     ? "Save this host and install a key first — a tunnel runs over an authenticated SSH connection."
                     : "Forward a port on this host to this device and open it in the in-app browser. A started tunnel keeps running after this window closes; stop it here or in the manager.")
                    .font(Theme.body(13))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    showPortForwarding = true
                } label: {
                    Label("Manage port forwarding", systemImage: "arrow.left.arrow.right")
                        .font(.system(.body, design: .rounded, weight: .medium))
                        .foregroundStyle(portForwardingHost == nil ? Theme.textMuted : Theme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(portForwardingHost == nil)
                .accessibilityIdentifier("host.port-forwarding.manage")

                // Live state for this host's forwards, if the user left any running.
                if let host = portForwardingHost, let running = portForwarding?.activeTunnelCount(for: host.id), running > 0 {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Theme.success)
                            .frame(width: 8, height: 8)
                        Text(running == 1 ? "1 forward running on this host" : "\(running) forwards running on this host")
                            .font(Theme.body(13))
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button(role: .destructive) {
                            Task { await portForwarding?.remove(hostID: host.id) }
                        } label: {
                            Label(running == 1 ? "Stop" : "Stop all", systemImage: "stop.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("host.port-forwarding.stop")
                    }
                    .accessibilityIdentifier("host.port-forwarding.running")
                }
            }
        }
    }

    /// The saved host these tunnels belong to, or nil while it cannot support one.
    private var portForwardingHost: Host? {
        let candidate = candidateHost
        guard HostPortForwardingAvailability.isOfferable(
            host: candidate, isSaved: existingID != nil
        ) else { return nil }
        return try? candidate.validated()
    }

    /// The host as it is saved, whatever the form shows: setting Herdr up acts
    /// on the host that exists, not on edits that have not been saved.
    private var savedHost: Host? {
        guard let existingID else { return nil }
        return store.hosts.first(where: { $0.id == existingID })
    }

    private var terminalOnlySection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                SectionLabel(text: "Herdr")
                Text("Terminal only. Herdr is not set up on this host, so its tab is a login shell and nothing is installed on it. The host service, AI agents and plugins need Herdr.")
                    .font(Theme.body(13))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button { showHerdrSetup = true } label: {
                    Label("Set up Herdr", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(minHeight: 44)
                }
                .disabled(savedHost == nil)
                .accessibilityIdentifier("host.herdr.setup")
            }
        }
    }

    private var hostServiceSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                SectionLabel(text: "Host Service")
                Text("Manage the background service for LLM agents, updates, and hardware metrics.")
                    .font(Theme.body(13))
                    .foregroundStyle(Theme.textSecondary)
                Button { showHostService = true } label: {
                    Label("Manage host service", systemImage: "server.rack")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(minHeight: 44)
                }
                .disabled(pluginsHost == nil)
                .accessibilityIdentifier("host.service.manage")
            }
        }
    }


    private var pluginsSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                SectionLabel(text: "Plugins")
                Text(pluginsHost == nil
                     ? "Save this host and install a key first."
                     : "Browse, install, and manage Herdr plugins on this host.")
                    .font(Theme.body(13))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    showPlugins = true
                } label: {
                    Label("Manage plugins", systemImage: "puzzlepiece.extension")
                        .font(.system(.body, design: .rounded, weight: .medium))
                        .foregroundStyle(pluginsHost == nil ? Theme.textMuted : Theme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(pluginsHost == nil)
                .accessibilityIdentifier("host.plugins.manage")
            }
        }
    }

    private var pluginsHost: Host? {
        guard existingID != nil else { return nil }
        return try? candidateHost.validated()
    }

    private var aiAgentsSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                SectionLabel(text: "AI Agents")
                    .accessibilityIdentifier("host.agent-updates.section")
                Text(pluginsHost == nil
                     ? "Save this host and install a key first."
                     : "Install and verify the agent CLIs, check versions, and queue host-owned rolling updates or re-launches on this host.")
                    .font(Theme.body(13))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let warning = HostAgentUpdaterPresentation.warning(for: agentUpdaterSetup) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(Theme.body(12))
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("host.agent-updates.degraded")
                }

                Button {
                    showAIAgents = true
                } label: {
                    Label("Manage AI agents", systemImage: "terminal")
                        .font(.system(.body, design: .rounded, weight: .medium))
                        .foregroundStyle(pluginsHost == nil ? Theme.textMuted : Theme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(pluginsHost == nil)
                .accessibilityIdentifier("host.ai-agents.manage")
            }
        }
    }

    private var workdirSection: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                SectionLabel(text: "Working directory")
                if onContinue != nil {
                    Text(defaultWorkdir.isEmpty ? "Use the host's default directory, or choose a remote folder." : defaultWorkdir)
                        .font(Theme.mono(13))
                        .foregroundStyle(Theme.textSecondary)
                        .textSelection(.enabled)
                    GhostButton(title: "Browse remote folders…", systemImage: "folder") {
                        browseWorkdir()
                    }
                    .disabled(!canBrowseWorkdir)
                    .accessibilityIdentifier("host.workdir.browse")
                    if !defaultWorkdir.isEmpty {
                        Button("Use host default") { defaultWorkdir = "" }
                            .tint(Theme.accent)
                    }
                } else {
                    HStack(alignment: .bottom, spacing: Theme.Space.sm) {
                        DarkField(label: "Default workdir", text: $defaultWorkdir,
                                  placeholder: "~/projects", autocapitalize: false, autocorrect: false)
                        Button {
                            browseWorkdir()
                        } label: {
                            Image(systemName: "folder")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(keyID.isEmpty ? Theme.textMuted : Theme.accent)
                                .frame(width: 48, height: 48)
                                .background(
                                    RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                                        .fill(Theme.surface)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                                        .strokeBorder(Theme.hairline, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .pressable()
                        .disabled(!canBrowseWorkdir)
                        .accessibilityLabel("Browse for folder")
                    }
                }
            }
        }
    }

    private var canBrowseWorkdir: Bool {
        !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (1...65_535).contains(port) && !keyID.isEmpty
    }

    // MARK: - Save bar

    private var saveBar: some View {
        NeonButton(title: onContinue == nil ? "Save host" : "Next",
                   systemImage: onContinue == nil ? "checkmark" : "arrow.right", enabled: isValid) {
            save()
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.top, Theme.Space.sm)
        .padding(.bottom, Theme.Space.xs)
        .background(Theme.bg.ignoresSafeArea(edges: .bottom))
    }

    // MARK: - Sheets

    private var importSheet: some View {
        NavigationStack {
            VStack(alignment: .leading) {
                Text("Paste an unencrypted OpenSSH ed25519 private key:")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                TextEditor(text: $pastedPEM)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .border(.quaternary)
                    .padding()
            }
            .navigationTitle("Import Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showImportSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { importKey() }
                        .disabled(pastedPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func publicKeySheet(_ text: String) -> some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("Add this line to the host's ~/.ssh/authorized_keys")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                ScrollView {
                    Text(text)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Button {
                        UIPasteboard.general.string = text
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    ShareLink(item: text) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .padding()
            .navigationTitle("Public Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { publicKeyText = nil }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Actions

    /// Refuses rather than asks when another saved host still depends on the key
    /// -- a confirmation the user cannot evaluate ("does anything use this?") is
    /// not a safeguard.
    private func requestKeyDeletion() {
        let blocking = SSHKeyDeletion.blockingHosts(
            keyID: keyID, hosts: store.hosts, editedHostID: existingID
        )
        guard blocking.isEmpty else {
            errorMessage = SSHKeyDeletion.refusalMessage(for: blocking)
            return
        }
        pendingKeyDeletion = keyID
    }

    private func confirmKeyDeletion() {
        guard let id = pendingKeyDeletion else { return }
        pendingKeyDeletion = nil
        keyStore.delete(id: id)
        // Clear the selection: the editor requires a key to save, so this
        // surfaces as "choose another" rather than a host silently pointing at
        // a key that no longer exists.
        if keyID == id { keyID = "" }
        refreshKeyIDs()
    }

    private func refreshKeyIDs() {
        keyIDs = keyStore.allKeyIDs().sorted()
    }

    private func generateKey() {
        do {
            let id = try keyStore.generateEd25519(label: keyLabel)
            refreshKeyIDs()
            keyID = id
        } catch {
            errorMessage = "Could not generate key: \(error)"
        }
    }

    private func importKey() {
        do {
            let id = try keyStore.importOpenSSHEd25519(pem: pastedPEM, label: keyLabel)
            refreshKeyIDs()
            keyID = id
            showImportSheet = false
        } catch {
            showImportSheet = false
            errorMessage = "Could not import key: \(error)"
        }
    }

    private func showPublicKey() {
        do {
            publicKeyText = try keyStore.openSSHPublicKey(id: keyID)
        } catch {
            errorMessage = "Could not export public key: \(error)"
        }
    }

    /// Build a `Host` from the form's current values (for the install / picker
    /// sheets — only address/port/username matter for connecting).
    private var candidateHost: Host {
        Host(
            id: draftID,
            name: name.trimmingCharacters(in: .whitespaces),
            address: address.trimmingCharacters(in: .whitespaces),
            port: port,
            username: username.trimmingCharacters(in: .whitespaces),
            keyID: keyID,
            defaultWorkdir: defaultWorkdir,
            agentUpdaterSetup: agentUpdaterSetup,
            gatekeeperPolicy: gatekeeperPolicy,
            kind: kind
        )
    }

    /// A non-persisting snapshot for Help. Unlike `candidateHost`, it retains
    /// exactly what is currently displayed in the draft fields.
    private var setupHost: Host {
        Host(
            id: existingID ?? UUID(),
            name: name,
            address: address,
            port: port,
            username: username,
            keyID: keyID,
            defaultWorkdir: defaultWorkdir,
            agentUpdaterSetup: agentUpdaterSetup,
            gatekeeperPolicy: gatekeeperPolicy,
            kind: kind
        )
    }

    private func formHost() -> Host { candidateHost }

    /// Install the selected (or freshly generated) key on the host. Generates a
    /// key first when none is selected, then presents the install sheet.
    private func installKey() {
        if keyID.isEmpty {
            do {
                let id = try keyStore.generateEd25519(label: keyLabel)
                refreshKeyIDs()
                keyID = id
            } catch {
                errorMessage = "Could not generate key: \(error)"
                return
            }
        }
        do {
            let publicKey = try keyStore.openSSHPublicKey(id: keyID)
            let keyMaterial = SSHKeyMaterial(ed25519Seed: try keyStore.ed25519Seed(id: keyID))
            installPayload = InstallPayload(
                host: formHost(),
                publicKey: publicKey,
                keyMaterial: keyMaterial
            )
        } catch {
            errorMessage = "Could not prepare key for install: \(error)"
        }
    }

    /// Present the remote folder picker for the selected key.
    private func browseWorkdir() {
        do {
            let keyMaterial = SSHKeyMaterial(ed25519Seed: try keyStore.ed25519Seed(id: keyID))
            workdirPayload = WorkdirPayload(host: formHost(), keyMaterial: keyMaterial)
        } catch {
            errorMessage = "Could not prepare key for browsing: \(error)"
        }
    }

    private func save() {
        do {
            let host = try candidateHost.validated()
            if let onContinue {
                onContinue(host)
                return
            }
            let isNew = existingID == nil
            if isNew {
                store.add(host)
            } else {
                store.update(host)
            }
            onSaved(host, isNew)
            toasts.success("Host saved")
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func persistUpdaterSetup(
        _ setup: HostAgentUpdaterSetup,
        _ policy: HostGatekeeperPolicy
    ) {
        agentUpdaterSetup = setup
        gatekeeperPolicy = policy
        guard let existingID,
              let saved = store.hosts.first(where: { $0.id == existingID }) else { return }
        let checked = candidateHost
        // A status refresh must only persist service state, not unsaved edits
        // to the host form or a result checked against a different SSH account.
        guard saved.address == checked.address, saved.port == checked.port,
              saved.username == checked.username, saved.keyID == checked.keyID else { return }
        store.update(HostAgentUpdaterPresentation.applying(
            setup: setup,
            policy: policy,
            to: saved
        ))
    }

    /// Friendly label for a key id (`ed25519-<label>-<uuid>`) — show label + short suffix.
    private func displayName(for id: String) -> String {
        let parts = id.split(separator: "-")
        // ed25519 / label.../ uuid (5 dash-separated groups)
        guard parts.count >= 6 else { return id }
        let label = parts[1...(parts.count - 6)].joined(separator: "-")
        let shortUUID = parts.suffix(1).joined()
        let suffix = String(shortUUID.prefix(6))
        return label.isEmpty ? "\(id.prefix(16))…" : "\(label) (\(suffix))"
    }
}

// MARK: - Dark text field

/// A dark, labelled text field used across the editor sections: a small label
/// above a `Theme.surface` rounded field with an accent focus ring. Supports a
/// text binding or a numeric (Int) binding.
struct DarkField: View {
    let label: String
    var text: Binding<String>?
    var value: Binding<Int>?
    var placeholder: String = ""
    var keyboard: UIKeyboardType = .default
    var autocapitalize: Bool = true
    var autocorrect: Bool = true
    /// Optional stable identifier for UI testing (the visible field has no label
    /// text in its accessibility tree, so queries need this).
    var accessibilityID: String?

    @FocusState private var focused: Bool

    /// Text-field initializer.
    init(label: String, text: Binding<String>, placeholder: String = "",
         keyboard: UIKeyboardType = .default,
         autocapitalize: Bool = true, autocorrect: Bool = true,
         accessibilityID: String? = nil) {
        self.label = label
        self.text = text
        self.placeholder = placeholder
        self.keyboard = keyboard
        self.autocapitalize = autocapitalize
        self.autocorrect = autocorrect
        self.accessibilityID = accessibilityID
    }

    /// Numeric (Int) initializer — used for the port.
    init(label: String, value: Binding<Int>, accessibilityID: String? = nil) {
        self.label = label
        self.value = value
        // Not `.numberPad`: on a phone that pad has no Return key, so nothing but
        // tapping another field could dismiss it, and it hid the fields below.
        self.keyboard = .numbersAndPunctuation
        self.accessibilityID = accessibilityID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label.uppercased())
                .font(Theme.label(12))
                .foregroundStyle(Theme.textMuted)

            field
                .font(Theme.body(16))
                .foregroundStyle(Theme.textPrimary)
                .tint(Theme.accent)
                .keyboardType(keyboard)
                .textInputAutocapitalization(autocapitalize ? .sentences : .never)
                .autocorrectionDisabled(!autocorrect)
                .focused($focused)
                .frame(minHeight: 26)
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                        .fill(Theme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                        .strokeBorder(focused ? Theme.accent : Theme.hairline,
                                      lineWidth: focused ? 1.5 : 1)
                        // Animate only the border overlay (not the text field
                        // itself). Animating a modifier that wraps the editable
                        // TextField can cause SwiftUI to drop in-flight keystrokes
                        // during the focus transition; scoping the animation to the
                        // overlay keeps the focus ring lively without that risk.
                        .animation(Theme.springSnappy, value: focused)
                )
        }
    }

    @ViewBuilder
    private var field: some View {
        if let text {
            TextField(placeholder, text: text)
                .accessibilityIdentifier(accessibilityID ?? "")
        } else if let value {
            // A port is not a quantity: no digit grouping ("2 222").
            TextField(label, value: value, format: .number.grouping(.never))
                .accessibilityIdentifier(accessibilityID ?? "")
        }
    }
}

/// Wraps a String so it can drive a `.sheet(item:)`.
private struct IdentifiedText: Identifiable {
    let text: String
    var id: String { text }
}

/// Drives the install-key `.sheet(item:)`.
private struct InstallPayload: Identifiable {
    let id = UUID()
    let host: Host
    let publicKey: String
    let keyMaterial: SSHKeyMaterial
}

/// Drives the workdir-picker `.sheet(item:)`.
private struct WorkdirPayload: Identifiable {
    let id = UUID()
    let host: Host
    let keyMaterial: SSHKeyMaterial
}

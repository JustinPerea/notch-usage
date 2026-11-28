import SwiftUI
import ServiceManagement

/// The settings page inside the panel: accounts, add-account, launch-at-login, quit.
struct SettingsView: View {
    @ObservedObject var store: Store
    let expanded: Bool
    var topPad: CGFloat = 0
    var onBack: () -> Void = {}
    var onQuit: () -> Void = { NSApp.terminate(nil) }
    /// Debug seam: the back button's frame in window coords for --selftest-back.
    var onBackFrame: (CGRect) -> Void = { _ in }

    @State private var backHover = false

    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var addingClaude = false
    @State private var addMenuOpen = false
    @State private var scanning = false
    @State private var detectMessage: String? = nil
    @State private var showDismissed = false

    private var sortedAccounts: [Account] {
        store.accounts.sorted { $0.order < $1.order }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(action: onBack) {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Settings")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(minHeight: 28)
                    .background(.white.opacity(backHover ? 0.08 : 0), in: Capsule())
                    .animation(backHover ? nil : .easeOut(duration: 0.12), value: backHover)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .onHover { backHover = $0 }
                .help("Back")
                .overlay(
                    GeometryReader { g in
                        Color.clear.preference(key: BackButtonFrameKey.self,
                                               value: g.frame(in: .global))
                    }
                )
                .onPreferenceChange(BackButtonFrameKey.self, perform: onBackFrame)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider().overlay(.white.opacity(0.15))

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("ACCOUNTS")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                    if sortedAccounts.isEmpty {
                        Text("No accounts yet — scan or add one below.")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    ForEach(sortedAccounts) { account in
                        AccountRowView(account: account,
                                       record: store.records[account.id],
                                       store: store)
                    }

                    HStack(spacing: 8) {
                        Button { addMenuOpen = true } label: {
                            settingsButtonLabel(icon: "plus", text: "Add account")
                        }
                        .buttonStyle(PressableStyle())
                        .popover(isPresented: $addMenuOpen, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 2) {
                                Button("Claude account…") {
                                    addMenuOpen = false
                                    addingClaude = true
                                }
                                ForEach(addableProviders, id: \.self) { kind in
                                    Button(providerName(kind)) {
                                        addMenuOpen = false
                                        Task { await detect(kind) }
                                    }
                                }
                            }
                            .buttonStyle(PressableStyle())
                            .font(.system(size: 11))
                            .padding(8)
                        }
                        Button {
                            scanning = true
                            Task {
                                await store.scan()
                                scanning = false
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if scanning {
                                    ProgressView().scaleEffect(0.5).frame(width: 12, height: 12)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                                Text("Scan for accounts")
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.white.opacity(0.08), in: Capsule())
                        }
                        .buttonStyle(PressableStyle())
                        .disabled(scanning)
                        Spacer(minLength: 0)
                    }
                    if let detectMessage {
                        Text(detectMessage)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    if addingClaude {
                        ClaudeAddForm(store: store) { addingClaude = false }
                    }
                    if !store.dismissedDrafts.isEmpty {
                        Button(showDismissed ? "Hide dismissed" : "Show dismissed (\(store.dismissedDrafts.count))") {
                            showDismissed.toggle()
                        }
                        .font(.system(size: 10))
                        .buttonStyle(PressableStyle())
                        .foregroundStyle(.white.opacity(0.55))
                        if showDismissed {
                            ForEach(store.dismissedDrafts) { draft in
                                HStack(spacing: 6) {
                                    ProviderIcon(kind: draft.provider)
                                    Text(draft.label).font(.system(size: 10))
                                    Spacer(minLength: 0)
                                    Button("Re-add") { store.reAdd(draft) }
                                        .font(.system(size: 10))
                                        .buttonStyle(PressableStyle())
                                        .foregroundStyle(.white.opacity(0.7))
                                }
                            }
                        }
                    }

                    Divider().overlay(.white.opacity(0.15))

                    Toggle("Launch at login", isOn: $launchAtLogin)
                        .font(.system(size: 10))
                        .toggleStyle(.checkbox)
                        .onChange(of: launchAtLogin) { _, on in
                            do {
                                if on { try SMAppService.mainApp.register() }
                                else { try SMAppService.mainApp.unregister() }
                            } catch {
                                launchAtLogin = SMAppService.mainApp.status == .enabled
                            }
                        }
                    HStack {
                        Spacer(minLength: 0)
                        Button("Quit", action: onQuit)
                            .font(.system(size: 10))
                            .buttonStyle(PressableStyle())
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
        .foregroundStyle(.white)
        .padding(.top, topPad)
        .frame(width: 420)
    }

    private func settingsButtonLabel(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(text)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.white.opacity(0.08), in: Capsule())
        .fixedSize()
    }

    /// Providers other than Claude, shown as detect-again menu items.
    private var addableProviders: [String] {
        store.providers.keys.filter { $0 != "claude" }.sorted()
    }

    private func providerName(_ kind: String) -> String {
        store.providers[kind]?.displayName ?? kind.capitalized
    }

    private func detect(_ kind: String) async {
        detectMessage = nil
        if kind == "krea" {
            // Krea's consent screen has a Workspace picker — the workspace
            // chosen there is the one whose compute units are shown.
            detectMessage = "Pick a workspace on Krea's consent screen — its compute units are the ones shown."
            if let err = await store.signInKrea() { detectMessage = err }
            return
        }
        let added = await store.detectProvider(kind)
        if added == 0 {
            detectMessage = "Sign in to \(providerName(kind)) on this Mac first"
        }
    }
}

/// One account in Settings: icon, editable label, status dot, hide, order, delete.
struct AccountRowView: View {
    let account: Account
    let record: ReadingRecord?
    @ObservedObject var store: Store

    @State private var draft: String = ""
    @State private var kreaPlan: String = ""
    @State private var kreaDay: String = ""
    @State private var confirmingDelete = false
    @State private var editingRenewal = false
    @State private var renewDate = Date()
    @State private var renewPeriod = "monthly"
    @FocusState private var focused: Bool

    init(account: Account, record: ReadingRecord?, store: Store,
         confirmingDelete: Bool = false) {
        self.account = account
        self.record = record
        self._store = ObservedObject(wrappedValue: store)
        self._confirmingDelete = State(initialValue: confirmingDelete)
    }

    // access:color.use-of-color — symbol + color, not color alone.
    private var statusSymbol: (name: String, color: Color) {
        guard let record else { return ("clock.fill", .gray.opacity(0.6)) }
        if record.error == nil { return ("checkmark.circle.fill", .green) }
        return record.reading != nil
            ? ("clock.fill", .orange) : ("exclamationmark.triangle.fill", .red)
    }

    var body: some View {
        HStack(spacing: 8) {
            ProviderIcon(kind: account.provider)
            Image(systemName: statusSymbol.name)
                .font(.system(size: 11))
                .foregroundStyle(statusSymbol.color)
                .help(record?.error ?? (record?.readAt.map { "read \(relativeAge($0))" } ?? "not read yet"))
            VStack(alignment: .leading, spacing: 1) {
                TextField("label", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .focused($focused)
                    .onSubmit { commit() }
                    .onChange(of: focused) { _, on in if !on { commit() } }
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let caption = accountCaption(account, among: store.accounts) {
                    Text(caption)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
                if account.provider == "krea" {
                    // Optional plan fields: with a plan size the row shows a
                    // month bar; empty fields stay optional.
                    HStack(spacing: 6) {
                        Text("CU/month").font(.system(size: 9))
                            .foregroundStyle(.white.opacity(0.45))
                        TextField("—", text: $kreaPlan)
                            .textFieldStyle(.plain)
                            .font(.system(size: 10))
                            .frame(width: 44)
                            .onSubmit(commitKrea)
                        Text("Units refill day").font(.system(size: 9))
                            .foregroundStyle(.white.opacity(0.45))
                        TextField("—", text: $kreaDay)
                            .textFieldStyle(.plain)
                            .font(.system(size: 10))
                            .frame(width: 24)
                            .onSubmit(commitKrea)
                    }
                }
                renewalControl
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            Button { store.move(account, direction: -1) } label: {
                Image(systemName: "chevron.up").font(.system(size: 10)).hoverPill()
            }.buttonStyle(PressableStyle(iconOnly: true)).foregroundStyle(.white.opacity(0.6))
            Button { store.move(account, direction: +1) } label: {
                Image(systemName: "chevron.down").font(.system(size: 10)).hoverPill()
            }.buttonStyle(PressableStyle(iconOnly: true)).foregroundStyle(.white.opacity(0.6))
            Button { store.setHidden(account, !account.hidden) } label: {
                Image(systemName: account.hidden ? "eye.slash" : "eye")
                    .font(.system(size: 10))
                    .hoverPill()
            }
            .buttonStyle(PressableStyle(iconOnly: true))
            .foregroundStyle(.white.opacity(0.6))
            .help(account.hidden ? "Show in panel" : "Hide from panel")
            // Crossfade trash <-> confirm: the new buttons come in from
            // scale 0.97 + opacity 0, never from scale 0. A ZStack (not an
            // if/else + .transition) keeps the row's fitting size stable.
            ZStack(alignment: .trailing) {
                Button { confirmingDelete = true } label: {
                    Image(systemName: "trash").font(.system(size: 10)).hoverPill()
                }
                .buttonStyle(PressableStyle(iconOnly: true))
                .foregroundStyle(.white.opacity(0.6))
                .help("Remove this account (its login is untouched)")
                .opacity(confirmingDelete ? 0 : 1)
                .allowsHitTesting(!confirmingDelete)
                HStack(spacing: 8) {
                    Button("Delete") {
                        store.delete(account)
                        confirmingDelete = false
                    }
                    .font(.system(size: 10))
                    .buttonStyle(PressableStyle())
                    .foregroundStyle(.red)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.red.opacity(0.15), in: Capsule())
                    Button("Cancel") { confirmingDelete = false }
                        .font(.system(size: 10))
                        .buttonStyle(PressableStyle())
                        .foregroundStyle(.white.opacity(0.6))
                }
                .scaleEffect(confirmingDelete ? 1 : 0.97)
                .opacity(confirmingDelete ? 1 : 0)
                .allowsHitTesting(confirmingDelete)
            }
            .animation(.easeOut(duration: 0.15), value: confirmingDelete)
        }
        .opacity(account.hidden ? 0.5 : 1)
        .onAppear {
            draft = account.label
            kreaPlan = account.config["kreaPlan"] ?? ""
            kreaDay = account.config["kreaRenewsDay"] ?? ""
        }
        .onChange(of: account.label) { _, label in if !focused { draft = label } }
    }

    /// "renews Dec 24 · from Cursor" (provider value, click to override),
    /// "renews Dec 24 · custom" (user value), or a set/clear inline editor.
    private var renewalControl: some View {
        let provider = record?.reading?.renewal
        let user = account.renewal
        return Group {
            if editingRenewal {
                HStack(spacing: 6) {
                    DatePicker("", selection: $renewDate, displayedComponents: .date)
                        .datePickerStyle(.field)
                        .labelsHidden()
                        .font(.system(size: 10))
                        .frame(maxWidth: 110)
                    Picker("", selection: $renewPeriod) {
                        Text("Monthly").tag("monthly")
                        Text("Yearly").tag("yearly")
                        Text("Once").tag("once")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .font(.system(size: 10))
                    .frame(maxWidth: 170)
                    Button("Save") {
                        store.setRenewal(account, date: renewDate, period: renewPeriod)
                        editingRenewal = false
                    }
                    .font(.system(size: 10)).buttonStyle(PressableStyle())
                    Button("Clear") {
                        store.clearRenewal(account)
                        editingRenewal = false
                    }
                    .font(.system(size: 10)).buttonStyle(PressableStyle())
                    .foregroundStyle(.white.opacity(0.6))
                    Button("Cancel") { editingRenewal = false }
                        .font(.system(size: 10)).buttonStyle(PressableStyle())
                        .foregroundStyle(.white.opacity(0.6))
                }
            } else {
                Button { beginRenewalEdit() } label: {
                    HStack(spacing: 4) {
                        Text(renewalCaption(provider: provider, user: user))
                            .font(.system(size: 9))
                            .foregroundStyle(.white.opacity(0.45))
                        Image(systemName: "pencil")
                            .font(.system(size: 8))
                            .foregroundStyle(.white.opacity(0.3))
                    }
                }
                .buttonStyle(PressableStyle())
                .help("Plan renewal date")
            }
        }
    }

    private func renewalCaption(provider: Renewal?, user: Renewal?) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "MMM d"
        if let user { return "renews \(fmt.string(from: user.date)) · custom" }
        if let provider {
            let name = providerDisplayNames[account.provider] ?? account.provider
            return "renews \(fmt.string(from: provider.date)) · from \(name)"
        }
        return "renews —"
    }

    private func beginRenewalEdit() {
        renewDate = account.renewal?.date ?? record?.reading?.renewal?.date ?? Date()
        // A provider period (or Krea's billing_period hint) preselects the
        // segmented control when there's no user value yet.
        renewPeriod = account.renewal?.period
            ?? record?.reading?.renewal?.period
            ?? record?.reading?.billingPeriod
            ?? "monthly"
        editingRenewal = true
    }

    private func commitKrea() {
        store.updateKreaConfig(account, plan: Int(kreaPlan),
                               renewsDay: Int(kreaDay))
    }

    private func commit() {
        if draft != account.label, !draft.isEmpty {
            store.rename(account, to: draft)
        }
    }

    private func relativeAge(_ d: Date) -> String {
        let m = Int(-d.timeIntervalSinceNow / 60)
        return m < 120 ? "\(max(m, 1))m ago" : "\(m / 60)h ago"
    }
}

/// The "Claude account…" inline form: name -> dir, terminal login, poll Keychain.
struct ClaudeAddForm: View {
    @ObservedObject var store: Store
    var onDone: () -> Void

    @State private var name = ""
    @State private var error: String? = nil
    @State private var waiting = false
    @State private var succeeded = false

    private var slug: String { Store.claudeSlug(name) }
    private var targetDir: String {
        NSHomeDirectory() + (slug.isEmpty ? "/.claude" : "/.claude-" + slug)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if succeeded {
                Label("Signed in — account added", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.green)
            } else {
                HStack(spacing: 6) {
                    TextField("Name (e.g. work)", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 10))
                        .frame(width: 160)
                        .disabled(waiting)
                    if waiting {
                        ProgressView().scaleEffect(0.5).frame(width: 10, height: 10)
                        Text("finish signing in in Terminal…")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.5))
                    } else {
                        Button("Create") { create() }
                            .font(.system(size: 10))
                            .buttonStyle(PressableStyle())
                            .disabled(slug.isEmpty)
                        Button("Use existing folder…") { pick() }
                            .font(.system(size: 10))
                            .buttonStyle(PressableStyle())
                        Button("Cancel", action: onDone)
                            .font(.system(size: 10))
                            .buttonStyle(PressableStyle())
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
                Text("creates \(targetDir)")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
            }
            if let error {
                Text(error).font(.system(size: 10)).foregroundStyle(.red)
            }
        }
        .padding(8)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
    }

    private func create() {
        let dir = targetDir
        guard !FileManager.default.fileExists(atPath: dir) else {
            error = "\(URL(filePath: dir).lastPathComponent) already exists — use \"Use existing folder…\""
            return
        }
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false)
        } catch {
            self.error = "couldn't create the folder"
            return
        }
        begin(dir: dir)
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(filePath: NSHomeDirectory())
        guard panel.runModal() == .OK, let url = panel.url else { return }
        begin(dir: url.path)
    }

    /// Launch Terminal on the login script, then poll the Keychain item for up
    /// to 5 minutes. On success, add the account.
    private func begin(dir: String) {
        waiting = true
        error = nil
        do {
            try store.launchClaudeLogin(dir: dir)
        } catch {
            self.error = "couldn't open Terminal"
            waiting = false
            return
        }
        Task {
            let ok = await store.waitForClaudeLogin(dir: dir)
            if ok {
                let provider = (store.providers["claude"] as? ClaudeProvider) ?? ClaudeProvider()
                await store.addClaudeAccount(dir: dir, provider: provider)
                succeeded = true
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                onDone()
            } else {
                error = "timed out — the sign-in didn't finish"
                waiting = false
            }
        }
    }
}

import AppKit
import Combine
import SwiftUI
import Darwin

// The menu can disappear on focus changes. Recording belongs to a regular
// window so that reading the prompt never depends on keeping the menu open.
@main
@MainActor
private enum NivreluneApp {
    static func main() {
        var noCore = rlimit(rlim_cur: 0, rlim_max: 0)
        _ = setrlimit(RLIMIT_CORE, &noCore)
        #if NL_MAC_APP
        ManagedInstallation.prepare()
        #endif
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

private enum MicStatus: String {
    case unavailable = "入出力不可"
    case stopped = "停止中"
    case on = "分離中"
    case recovering = "CPU復旧中"
    case off = "分離オフ"

    init(error: String?, streaming: Bool, separating: Bool, recovering: Bool) {
        if error != nil { self = .unavailable }
        else if !streaming { self = .stopped }
        else if separating { self = .on }
        else if recovering { self = .recovering }
        else { self = .off }
    }

    var symbol: String {
        switch self {
        case .unavailable: return "exclamationmark.triangle.fill"
        case .stopped: return "stop.circle"
        case .on: return "waveform"
        case .recovering: return "arrow.clockwise.circle"
        case .off: return "mic.fill"
        }
    }

    var tint: Color {
        switch self {
        case .unavailable: return .red
        case .stopped: return .secondary
        case .on: return .primary
        case .recovering: return .orange
        case .off: return .orange
        }
    }
}

private extension Registration {
    var busy: Bool {
        switch self {
        case .recording, .processing: return true
        default: return false
        }
    }
}

@MainActor
private extension Controller {
    var comparisonBusy: Bool {
        comparisonPreparing || comparisonActive
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let controller = Controller()
    private lazy var updates: UpdateCoordinator = UpdateCoordinator(
        feedURL: {
            NivreluneUpdatePolicy.feedURL(driverInfoURL: NivreluneUpdatePolicy.driverInfoURL,
                                         canReplaceApp: UpdatePolicy.canReplaceApp(at: Bundle.main.bundleURL))
        },
        permitsUpdate: { item in
            guard let file = item.fileURL, !item.isInformationOnlyUpdate else { return false }
            return NivreluneUpdatePolicy.permitsUpdate(
                file: file, installationType: item.installationType,
                installedDriverVersion: NivreluneUpdatePolicy.installedDriverVersion(infoURL: NivreluneUpdatePolicy.driverInfoURL),
                canReplaceApp: UpdatePolicy.canReplaceApp(at: Bundle.main.bundleURL)
            )
        },
        reserveForUpdate: { [weak self] in self?.controller.reserveForUpdate() ?? false },
        releaseUpdateReservation: { [weak self] in self?.controller.releaseUpdateReservation() }
    )
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var observation: AnyCancellable?
    private var recording: NSWindow?
    private var settings: NSWindow?
    private var comparison: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover(_:))
        statusItem.button?.imagePosition = .imageLeading

        let states = Publishers.CombineLatest4(
            controller.$ioError, controller.$streaming, controller.$separating, controller.$recoveringSeparation
        )
        .map { MicStatus(error: $0.0, streaming: $0.1, separating: $0.2, recovering: $0.3) }
        .removeDuplicates()
        observation = states.combineLatest(controller.$comparisonCapture.map(\.isRecording).removeDuplicates())
            .sink { [weak self] state, recording in
                self?.setMenuStatus(state)
                if recording, let button = self?.statusItem.button {
                    button.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
                    button.title = " 比較録音中"
                    button.toolTip = "Nivrelune ・ 比較録音中"
                }
            }

        popover.behavior = .transient
        let hosting = NSHostingController(rootView: Controls(
            controller: controller,
            updates: updates,
            checkForUpdates: { [weak self] in self?.checkForUpdates() },
            register: { [weak self] in self?.showRecording() },
            remove: { [weak self] in self?.confirmDeletion() },
            notices: { [weak self] in self?.showNotices() },
            settings: { [weak self] in self?.showSettings() },
            comparison: { [weak self] in
                self?.showComparison()
            }
        ))
        hosting.sizingOptions = [.intrinsicContentSize, .preferredContentSize]
        popover.contentViewController = hosting
        controller.start()
        updates.start()
        if !UserDefaults.standard.bool(forKey: "didShowMicGuide"), let button = statusItem.button {
            UserDefaults.standard.set(true, forKey: "didShowMicGuide")
            togglePopover(button)
        }
    }

    private func setMenuStatus(_ state: MicStatus) {
        guard let button = statusItem.button else { return }
        button.image = NSImage(systemSymbolName: state.symbol, accessibilityDescription: nil)
        button.title = " " + state.rawValue
        button.toolTip = "Nivrelune Mic ・ " + state.rawValue
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let activeWindow = recording ?? comparison ?? settings
        if let window = activeWindow { window.makeKeyAndOrderFront(nil) }
        else if !popover.isShown, let button = statusItem.button { togglePopover(button) }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        observation?.cancel()
        controller.stop()
    }

    @objc private func togglePopover(_ button: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            NSApp.activate()
            if let view = popover.contentViewController?.view {
                popover.contentSize = view.fittingSize
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    private func present<Content: View>(_ content: Content, title: String) -> NSWindow {
        let host = NSHostingController(rootView: content)
        host.title = title
        host.sizingOptions = [.minSize, .intrinsicContentSize, .preferredContentSize]
        host.view.setFrameSize(host.view.fittingSize)
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.title = title
        window.delegate = self
        window.center()
        return window
    }

    private func showRecording() {
        popover.performClose(nil)
        NSApp.activate()
        if recording == nil {
            if !controller.registration.busy { controller.cancelRegistration() }
            recording = present(VoiceRegistration(
                controller: controller,
                close: { [weak self] in self?.recording?.close() }
            ), title: "Nivrelune ・ 声の登録")
        }
        recording?.makeKeyAndOrderFront(nil)
    }

    private func checkForUpdates() {
        guard updates.canCheck, controller.canPresentUpdate else { return }
        popover.performClose(nil)
        NSApp.activate()
        updates.checkForUpdates()
    }

    private func showSettings() {
        popover.performClose(nil)
        NSApp.activate()
        if settings == nil {
            settings = present(ProcessingSettings(controller: controller, updates: updates, checkForUpdates: { [weak self] in self?.checkForUpdates() }), title: "Nivrelune の設定")
        }
        settings?.makeKeyAndOrderFront(nil)
    }

    private func showComparison() {
        popover.performClose(nil)
        NSApp.activate()
        controller.refreshComparisonPlaybackDevices()
        if comparison == nil {
            comparison = present(ComparisonWindow(controller: controller), title: "Nivrelune ・ 原音と分離後の比較")
        }
        comparison?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === recording {
            controller.cancelRegistration()
            recording = nil
        } else if window === settings {
            settings = nil
        }
        if window === comparison {
            controller.cancelComparisonSession()
            comparison = nil
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === recording && controller.registration.busy { controller.cancelRegistration() }
        if window === comparison { controller.cancelComparisonSession() }
    }

    private func confirmDeletion() {
        popover.performClose(nil)
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "登録した声を削除しますか？"
        alert.informativeText = "このMacに保存した声の特徴データを削除します。再登録するまで、音声処理を開始すると周囲の声も届きます。"
        alert.addButton(withTitle: "キャンセル")
        alert.addButton(withTitle: "削除").hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn {
            recording?.close()
            controller.deleteVoice()
        }
    }

    private func showNotices() {
        popover.performClose(nil)
        if let directory = Bundle.main.resourceURL?.appendingPathComponent("Notices") {
            NSWorkspace.shared.open(directory)
        }
    }
}

@MainActor
private struct StreamingControl: View {
    @ObservedObject var controller: Controller

    var body: some View {
        Button {
            if controller.streaming { controller.stopStreaming() }
            else { controller.startStreaming() }
        } label: {
            Label(controller.streaming ? "音声処理を停止" : "音声処理を開始",
                  systemImage: controller.streaming ? "stop.fill" : "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("nl.streaming")
        .disabled(controller.registration.busy || controller.registrationPreparing || controller.comparisonBusy)
        .disabled(controller.comparisonPlayback != nil || controller.updateReserved)
    }
}

@MainActor
private struct InputSelection: View {
    @ObservedObject var controller: Controller

    var body: some View {
        Picker("処理する物理マイク", selection: Binding(
            get: { controller.selectedID },
            set: { controller.select($0) }
        )) {
            if !controller.microphones.contains(where: { $0.id == controller.selectedID }) {
                Text(controller.microphones.isEmpty ? "マイクがありません" : "選択してください")
                    .tag(controller.selectedID)
                    .disabled(true)
            }
            ForEach(controller.microphones) { mic in
                Text(verbatim: mic.name).lineLimit(1).truncationMode(.tail).tag(mic.id)
            }
        }
        .pickerStyle(.menu)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(controller.microphones.isEmpty || controller.registration.busy || controller.comparisonBusy)
    }
}

@MainActor
private struct SystemInputSelection: View {
    @ObservedObject var controller: Controller
    @State private var current: MacInputDevice.Current?
    @State private var requestedUID: String?
    @State private var requestedAt: Date?
    @State private var showError = false
    private let refreshTimer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    private func refresh() {
        current = MacInputDevice.current()
        guard let requestedUID, let requestedAt else { return }
        if current?.uid == requestedUID {
            self.requestedUID = nil
            self.requestedAt = nil
        } else if Date().timeIntervalSince(requestedAt) > 3 {
            self.requestedUID = nil
            self.requestedAt = nil
            showError = true
        }
    }

    private func change(to uid: String) {
        guard MacInputDevice.setDefaultUID(uid) else { showError = true; return }
        requestedUID = uid
        requestedAt = Date()
        refresh()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("macOS の既定入力").font(.caption).foregroundStyle(.secondary)
            Label(current?.name ?? "確認できません", systemImage: "mic")
                .accessibilityIdentifier("nl.systemInput.current")
                .lineLimit(2)
            if requestedUID != nil { ProgressView("切り替え中…").controlSize(.small) }
            HStack(spacing: 12) {
                if current?.uid != MacInputDevice.virtualUID {
                    Button("Nivrelune に切り替え") { change(to: MacInputDevice.virtualUID) }
                        .accessibilityIdentifier("nl.systemInput.virtual")
                }
                if current?.uid != controller.selectedID {
                    Button("物理マイクに切り替え") { change(to: controller.selectedID) }
                        .disabled(controller.selectedID.isEmpty || !controller.microphones.contains { $0.id == controller.selectedID })
                        .accessibilityIdentifier("nl.systemInput.physical")
                }
            }
            .buttonStyle(.borderless)
            .disabled(requestedUID != nil || controller.registration.busy || controller.comparisonBusy)
        }
        .onAppear { refresh() }
        .onReceive(refreshTimer) { _ in refresh() }
        .alert("macOS の入力を切り替えられませんでした。", isPresented: $showError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("システム設定のサウンドで入力先を確認してください。")
        }
    }
}

@MainActor
private struct Recovery: View {
    @ObservedObject var controller: Controller
    let message: String
    @State private var showingError = false

    var body: some View {
        HStack {
                Button("詳細") { showingError = true }
                Button("再試行") { controller.retryIO() }.disabled(controller.updateReserved)
                if controller.needsMicPermission {
                    Button("権限設定を開く") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
        }
        .controlSize(.small)
        .buttonStyle(.borderless)
        .alert("マイクに接続できません", isPresented: $showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message)
        }
    }
}

@MainActor
private struct Controls: View {
    @ObservedObject var controller: Controller
    @ObservedObject var updates: UpdateCoordinator
    let checkForUpdates: () -> Void
    let register: () -> Void
    let remove: () -> Void
    let notices: () -> Void
    let settings: () -> Void
    let comparison: () -> Void
    @State private var showingDetail = false

    private var status: MicStatus {
        MicStatus(error: controller.ioError, streaming: controller.streaming, separating: controller.separating,
                  recovering: controller.recoveringSeparation)
    }

    private var statusLine: String {
        if !controller.streaming { return "音声処理を開始するまで仮想マイクは無音です。" }
        if controller.recoveringSeparation { return "原音を出力しています。周囲の声も届きます。" }
        if controller.separating, let backend = controller.separationBackend {
            return "登録した声を分離しています · \(backend.rawValue)"
        }
        return controller.separating ? "登録した声を分離しています" : "周囲の声も届きます"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Nivrelune Mic").font(.headline)
                Spacer()
                StreamingControl(controller: controller)
            }
            VStack(alignment: .leading, spacing: 6) {
                Label(status.rawValue, systemImage: status.symbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(status.tint)
                if let error = controller.ioError {
                    Recovery(controller: controller, message: error)
                } else {
                    Text(statusLine)
                        .font(.callout.weight(controller.separating || !controller.streaming ? .regular : .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if !controller.detail.isEmpty && controller.detail != statusLine {
                        Button("詳細") { showingDetail = true }
                            .buttonStyle(.borderless)
                            .font(.callout)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if controller.updateReserved {
                Text("アップデートの確認画面を閉じると音声処理を開始できます。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            InputSelection(controller: controller)
            SystemInputSelection(controller: controller)
            Button {
                if controller.workerRequested || controller.recoveringSeparation { controller.disableSeparation() }
                else { controller.resumeSeparation() }
            } label: {
                Text(controller.recoveringSeparation ? "自動復旧を中止" :
                    (controller.separating ? "分離をオフにする" : (controller.workerRequested ? "分離の準備を中止" : "分離を再開")))
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("nl.separate")
            .controlSize(.large)
            .disabled(!controller.streaming || !controller.enrolled || controller.ioError != nil ||
                      controller.registration.busy || controller.comparisonBusy)

            Divider()
            HStack {
                Label(controller.enrolled ? "登録済み" : (controller.hasProfileFile ? "要再登録" : "未登録"), systemImage: "person.crop.circle")
                Spacer()
                Button(controller.registration.busy ? "登録画面を開く" : (controller.enrolled ? "声を再登録" : "声を登録"),
                       action: register)
                    .accessibilityIdentifier("nl.register")
                    .disabled(controller.comparisonBusy)
                if controller.hasProfileFile {
                    Button("削除", role: .destructive, action: remove)
                        .accessibilityIdentifier("nl.delete")
                        .disabled(controller.registration.busy || controller.comparisonBusy)
                        .help("登録した声を削除")
                }
            }
            .buttonStyle(.borderless)
            Button("録音・比較", action: comparison)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("nl.comparison.open")
            Divider()
            HStack {
                Button("設定", action: settings)
                    .accessibilityIdentifier("nl.settings")
                Button("ライセンス", action: notices)
                if updates.updateAvailable {
                    Button("アップデートがあります", action: checkForUpdates)
                        .disabled(!updates.canCheck || !controller.canPresentUpdate)
                        .accessibilityIdentifier("nl.update.available")
                }
                Spacer()
            }
            .buttonStyle(.borderless)
            .font(.callout)
            HStack(spacing: 12) {
                Text("終了後は通話先で物理マイクに切り替えてください。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("終了") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
        }
        .padding(16)
        .frame(width: 384)
        .fixedSize(horizontal: false, vertical: true)
        .alert("音声処理", isPresented: $showingDetail) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(controller.detail)
        }
    }
}

@MainActor
private struct ProcessingSettings: View {
    @ObservedObject var controller: Controller
    @ObservedObject var updates: UpdateCoordinator
    let checkForUpdates: () -> Void
    @State private var confirmSwitch = false
    @State private var requestedMLX = true

    private var status: String {
        if controller.recoveringSeparation { return "CPUで自動復旧中（原音を出力中）" }
        if let backend = controller.separationBackend {
            return controller.separating ? backend.rawValue : "\(backend.rawValue)で準備中"
        }
        return controller.streaming ? "原音を出力中" : "停止中"
    }

    private func changeMLX(_ enabled: Bool) {
        guard controller.canChangeMLX else { return }
        if controller.streaming && controller.workerRequested && !controller.recoveringSeparation {
            requestedMLX = enabled
            confirmSwitch = true
        } else {
            controller.setMLXEnabled(enabled)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("音声分離").font(.headline)
            Toggle("MLX（GPU）を使う", isOn: Binding(get: { controller.mlxEnabled }, set: { changeMLX($0) }))
                .toggleStyle(.switch)
                .disabled(!controller.canChangeMLX)
                .accessibilityIdentifier("nl.mlx.enabled")
            Text("MLXが利用できる環境ではGPUで分離します。声の登録はCPUで行います。障害時はCPUで自動復旧します。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            LabeledContent("現在の処理", value: status)
                .accessibilityIdentifier("nl.mlx.backend")
            if controller.mlxAvailable == false && controller.mlxEnabled {
                Text("この環境ではMLXを利用できないためCPUで処理します。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if controller.mlxAvailable == nil {
                Text("MLXの利用可否は、音声処理を開始すると確認できます。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !controller.canChangeMLX {
                Text("登録または比較の終了後に変更できます。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if controller.recoveringSeparation {
                Text("復旧中の変更は次回の分離開始時に適用されます。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if controller.streaming && controller.workerRequested {
                Text("処理中に方式を切り替えると、一時的に原音となり周囲の声も届きます。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Text("アップデート").font(.headline)
            LabeledContent("バージョン", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            Toggle("アップデートを自動的に確認", isOn: Binding(
                get: { updates.automaticallyChecks },
                set: { updates.setAutomaticChecks($0) }
            ))
            .toggleStyle(.switch)
            .disabled(!updates.enabled)
            .accessibilityIdentifier("nl.update.automatic")
            Toggle("アップデートを自動的にダウンロードし、終了時にインストール", isOn: Binding(
                get: { updates.automaticallyDownloads },
                set: { updates.setAutomaticDownloads($0) }
            ))
            .toggleStyle(.switch)
            .disabled(!updates.enabled || !updates.automaticallyChecks || !updates.allowsAutomaticDownloads)
            .accessibilityIdentifier("nl.update.download")
            Button(updates.updateAvailable ? "アップデートがあります" : "アップデートを確認", action: checkForUpdates)
                .buttonStyle(.borderless)
                .disabled(!updates.canCheck || !controller.canPresentUpdate)
                .accessibilityIdentifier("nl.update.check")
            if !updates.enabled {
                Text("この環境ではアプリ内の更新を利用できません。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if !controller.canPresentUpdate {
                Text("音声処理・録音・再生の終了後に確認できます。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(width: 430)
        .fixedSize(horizontal: false, vertical: true)
        .alert("音声分離の方式を切り替えますか？", isPresented: $confirmSwitch) {
            Button("切り替える") { controller.setMLXEnabled(requestedMLX) }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("再起動中は原音が出力され、周囲の声も通話先に届きます。")
        }
    }
}

@MainActor
private struct VoiceRegistration: View {
    @ObservedObject var controller: Controller
    let close: () -> Void
    @State private var showingFailure = false

    @ViewBuilder private var progress: some View {
        if controller.registrationPreparing {
            ProgressView("マイクを準備しています…").controlSize(.small)
        } else {
            registrationProgress
        }
    }

    @ViewBuilder private var registrationProgress: some View {
        switch controller.registration {
        case .idle:
            Text("静かな場所で「開始」を押し、普段の声で例文を約5秒間読み続けてください。録音は自動で止まります。")
        case .recording(let fraction):
            VStack(alignment: .leading, spacing: 7) {
                Label("録音中 ・ そのまま読み続けてください", systemImage: "record.circle")
                Text("残り約 \(max(0, Int(ceil(5 * (1-fraction))))) 秒").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                ProgressView(value: max(0, min(1, fraction)))
                    .accessibilityLabel("声の録音")
            }
        case .processing:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("このMacで声の特徴を抽出しています…")
            }
        case .success:
            Label("声を登録しました", systemImage: "checkmark.circle.fill")
                .font(.headline)
            if !controller.separating && controller.ioError == nil {
                Text("メニューバーから音声処理を開始できます。")
            }
        case .failure:
            Label("登録できませんでした", systemImage: "exclamationmark.triangle")
                .font(.headline)
            Button("詳細") { showingFailure = true }.buttonStyle(.borderless)
        }
    }

    var body: some View {
        content.fixedSize(horizontal: false, vertical: true)
            .alert("登録できませんでした", isPresented: $showingFailure) {
                Button("OK", role: .cancel) {}
            } message: {
                if case .failure(let reason) = controller.registration { Text(reason) }
            }
            .onChange(of: controller.registration) { _, registration in
                if case .failure = registration { showingFailure = true }
            }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            InputSelection(controller: controller)
            Text("今日は朝からよく晴れています。午後は近くの公園まで、ゆっくり歩いて行こうと思います。")
                .font(.system(size: 19, weight: .medium))
                .lineSpacing(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                if controller.registrationPreparing {
                    progress
                } else if let error = controller.ioError, controller.registration.busy {
                    Recovery(controller: controller, message: error)
                } else {
                    progress
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 70, alignment: .leading)
            Divider()
            Text("登録中は仮想マイクが無音になります。登録用の録音は保存も送信もしません。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                if controller.registration.busy || controller.registrationPreparing {
                    Button("中止") { controller.cancelRegistration() }.keyboardShortcut(.cancelAction)
                } else if controller.registration == .success {
                    Button("完了", action: close).keyboardShortcut(.defaultAction)
                } else {
                    Button("閉じる", action: close).keyboardShortcut(.cancelAction)
                    Button(controller.registration == .idle ? "開始" : "もう一度開始") {
                        controller.beginRegistration()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!controller.microphones.contains { $0.id == controller.selectedID })
                    .disabled(controller.comparisonActive || controller.comparisonPreparing || controller.updateReserved)
                }
            }
        }
        .padding(24)
        .frame(width: 466)
    }
}

private func levelLabel(_ peak: Float) -> String {
    guard peak.isFinite, peak > 0 else { return "−∞ dBFS" }
    return (20 * log10(Double(peak))).formatted(.number.precision(.fractionLength(1))) + " dBFS"
}

private struct ComparisonLevelMeters: View {
    let input: Float
    let output: Float
    let active: Bool

    private func meter(_ title: String, peak: Float, tint: Color) -> some View {
        let decibels = peak.isFinite && peak > 0 ? 20 * log10(Double(peak)) : -60
        let amount = active ? max(0, min(1, (decibels + 60) / 60)) : 0
        return HStack(spacing: 12) {
            Text(title).frame(width: 64, alignment: .leading)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule().fill(peak >= 1 ? Color.red : tint)
                        .frame(width: geometry.size.width * amount)
                }
            }
            .frame(height: 9)
            Text(active ? levelLabel(peak) : "—")
                .font(.caption.monospacedDigit())
                .frame(width: 86, alignment: .trailing)
        }
        .font(.callout)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title + "レベル")
        .accessibilityValue(active ? levelLabel(peak) : "停止中")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            meter("原音", peak: input, tint: .blue)
                .accessibilityIdentifier("nl.comparison.meter.input")
            meter("仮想出力", peak: output, tint: .teal)
                .accessibilityIdentifier("nl.comparison.meter.output")
        }
    }
}

private struct ComparisonWaveform: View {
    let peaks: [Float]
    let tint: Color
    let cursor: Double?

    var body: some View {
        Canvas { context, size in
            let middle = size.height / 2
            var centerLine = Path()
            centerLine.move(to: CGPoint(x: 0, y: middle))
            centerLine.addLine(to: CGPoint(x: size.width, y: middle))
            context.stroke(centerLine, with: .color(.secondary.opacity(0.25)), lineWidth: 1)
            if !peaks.isEmpty {
                let step = size.width / CGFloat(peaks.count)
                var path = Path()
                for (index, peak) in peaks.enumerated() where peak.isFinite && peak > 0 {
                    let x = (CGFloat(index) + 0.5) * step
                    let amplitude = min(1, CGFloat(peak)) * (middle - 2)
                    path.move(to: CGPoint(x: x, y: middle - amplitude))
                    path.addLine(to: CGPoint(x: x, y: middle + amplitude))
                }
                context.stroke(path, with: .color(tint), style: StrokeStyle(lineWidth: min(2.5, max(1, step * 0.65)), lineCap: .round))
            }
            if let cursor, cursor.isFinite {
                let x = max(1, min(size.width - 1, CGFloat(cursor) * size.width))
                var position = Path()
                position.move(to: CGPoint(x: x, y: 0))
                position.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(position, with: .color(.primary), lineWidth: 2)
            }
        }
        .frame(height: 80)
        .accessibilityHidden(true)
    }
}

@MainActor
private struct ComparisonWindow: View {
    @ObservedObject var controller: Controller
    @State private var confirmDeletion: Bool = false

    private var busy: Bool {
        controller.registration.busy || controller.registrationPreparing || controller.comparisonCapture.isRecording ||
        controller.comparisonPreparing
    }

    private var playbackAllowed: Bool { !busy && !controller.streaming && !controller.updateReserved && controller.comparisonPlaybackAvailable }

    private var comparisonPlaying: Bool {
        controller.comparisonPlayback != nil
    }

    private func seconds(_ time: TimeInterval) -> String {
        let value = time.isFinite ? max(0, time) : 0
        return value.formatted(.number.precision(.fractionLength(1))) + " 秒"
    }

    private func playButton(_ track: ComparisonPlayback) -> some View {
        let playing = controller.comparisonPlayback == track
        return Button {
            if playing { controller.stopComparisonPlayback() }
            else { controller.playComparisonClip(track) }
        } label: {
            Label(playing ? "停止" : "再生", systemImage: playing ? "stop.fill" : "play.fill")
        }
        .disabled(!playing && !playbackAllowed)
        .accessibilityLabel((playing ? "停止：" : "再生：") + track.title)
        .accessibilityIdentifier("nl.comparison.play.\(track.rawValue)")
    }

    private func comparisonTrack(_ track: ComparisonPlayback, title: String, tint: Color, peaks: [Float]?,
                                 peak: Float?, cursor: Double?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.headline)
                if controller.comparisonPlayback == track {
                    Label("再生中", systemImage: "waveform").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let peak { Text("録音ピーク " + levelLabel(peak)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                playButton(track).buttonStyle(.borderless)
            }
            if let peaks { ComparisonWaveform(peaks: peaks, tint: tint, cursor: cursor) }
        }
    }

    @ViewBuilder private var savedComparison: some View {
        if let analysis = controller.comparisonAnalysis {
            let duration = analysis.duration
            let elapsed = comparisonPlaying ? min(duration, controller.comparisonPlaybackTime) : 0
            let cursor = comparisonPlaying && duration > 0 ? elapsed / duration : nil
            HStack {
                Text(comparisonPlaying ? "再生中" : "停止中")
                Spacer()
                Text(seconds(elapsed) + " / " + seconds(duration))
                    .monospacedDigit()
                    .accessibilityIdentifier("nl.comparison.playbackTime")
            }
            .font(.callout)
            comparisonTrack(.input, title: "原音", tint: .blue, peaks: analysis.inputPeaks,
                            peak: analysis.inputPeak, cursor: cursor)
            comparisonTrack(.output, title: "分離後", tint: .teal, peaks: analysis.outputPeaks,
                            peak: analysis.outputPeak, cursor: cursor)
            HStack {
                Text("0 秒")
                Spacer()
                Text(seconds(duration / 2))
                Spacer()
                Text(seconds(duration))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            HStack {
                let gain = analysis.gainDecibels.formatted(.number.sign(strategy: .always()).precision(.fractionLength(1)))
                Text("共通再生ゲイン \(gain) dB")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("録音を削除", role: .destructive) { confirmDeletion = true }
                    .buttonStyle(.borderless)
                    .disabled(busy)
                    .accessibilityIdentifier("nl.comparison.delete")
            }
        } else {
            Text("録音すると原音と分離後を再生できます。")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var playbackControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("スピーカー", selection: Binding(
                get: { controller.comparisonPlaybackUID },
                set: { controller.selectComparisonPlaybackDevice($0) }
            )) {
                if !controller.comparisonPlaybackDevices.contains(where: { $0.uid == controller.comparisonPlaybackUID }) {
                    Text(controller.comparisonPlaybackUID.isEmpty ? "選択してください" : "選択中の出力は未接続")
                        .tag(controller.comparisonPlaybackUID).disabled(true)
                }
                ForEach(controller.comparisonPlaybackDevices, id: \.id) { device in
                    Text(verbatim: device.name).lineLimit(1).tag(device.uid)
                }
            }
            .pickerStyle(.menu)
            .disabled(busy || controller.comparisonPlaybackDevices.isEmpty)
            .accessibilityIdentifier("nl.comparison.playbackDevice")

            HStack(spacing: 12) {
                Text("アプリの再生音量")
                Slider(value: Binding(
                    get: { controller.comparisonPlaybackVolume },
                    set: { controller.setComparisonPlaybackVolume($0) }
                ), in: 0...1)
                .accessibilityLabel("このアプリの再生音量")
                .accessibilityIdentifier("nl.comparison.playbackVolume")
                Text("\(Int((controller.comparisonPlaybackVolume * 100).rounded()))%")
                    .font(.callout.monospacedDigit())
                    .frame(width: 42, alignment: .trailing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        ScrollView { comparisonContent }
            .frame(minWidth: 420, idealWidth: 540, minHeight: 360, idealHeight: 480)
    }

    private var comparisonContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("録音はアプリを終了すると消去されます。比較中は仮想マイクが無音になります。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            InputSelection(controller: controller)
            if controller.comparisonPreparing {
                HStack {
                    ProgressView("分離を準備しています…").controlSize(.small)
                    Button("中止") { controller.cancelComparison() }
                }
            } else if case .recording(let progress) = controller.comparisonCapture {
                ComparisonLevelMeters(input: controller.comparisonInputLevel, output: controller.comparisonOutputLevel, active: true)
                HStack {
                    Label("比較録音中", systemImage: "record.circle")
                    ProgressView(value: progress).accessibilityLabel("比較録音の進行状況")
                    Button("中止") { controller.cancelComparison() }
                }
            } else {
                Button { controller.beginComparison() } label: {
                    Label("原音と分離後を5秒間録音", systemImage: "record.circle")
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || controller.updateReserved || !controller.enrolled || controller.comparisonPlayback != nil || controller.selectedID.isEmpty)
                    .accessibilityIdentifier("nl.comparison.recordComparison")
                if !controller.enrolled {
                    Text("先に声を登録してください。").font(.caption).foregroundStyle(.secondary)
                } else if controller.streaming {
                    Text("比較を開始すると音声処理は停止します。").font(.caption).foregroundStyle(.secondary)
                }
            }
            playbackControls
            Divider()
            savedComparison
        }
        .padding(24)
        .alert("比較録音を削除しますか？", isPresented: $confirmDeletion) {
            Button("削除", role: .destructive) { controller.deleteComparisonClip() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("原音と分離後の録音を消去します。")
        }
        .alert("比較録音", isPresented: Binding(
            get: { controller.comparisonError != nil },
            set: { if !$0 { controller.comparisonError = nil } }
        )) {
            Button("OK", role: .cancel) { controller.comparisonError = nil }
        } message: {
            Text(controller.comparisonError ?? "")
        }
    }
}

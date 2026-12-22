import AVFoundation
import Combine
import Foundation
import Darwin

struct Mic: Identifiable, Equatable {
    let id: String
    let name: String
}
protocol ControllerPreferences {
    func string(forKey key: String) -> String?
    func bool(forKey key: String) -> Bool
    func set(_ value: Any?, forKey key: String)
}
extension UserDefaults: ControllerPreferences {}
enum Registration: Equatable {
    case idle, recording(Double), processing, success, failure(String)
}

enum SeparationBackend: String, Equatable {
    case cpu = "CPU"
    case mlx = "MLX（GPU）"
}

// Detached task retains this object until the core has reaped the worker. Cancellation
// is atomic and does not wait on the main thread.
private final class RegistrationJob: @unchecked Sendable {
    let handle: OpaquePointer
    init?() {
        guard let handle = nl_registration_create() else { return nil }
        self.handle = handle
    }
    func cancel() { nl_registration_cancel(handle) }
    deinit { nl_registration_destroy(handle) }
}

@MainActor
final class Controller: ObservableObject {
    @Published private(set) var updateReserved = false
    @Published private(set) var microphones: [Mic] = []
    @Published private(set) var selectedID: String
    @Published private(set) var streaming = false
    @Published private(set) var separating = false
    @Published private(set) var workerRequested = false
    @Published private(set) var recoveringSeparation = false
    @Published private(set) var mlxEnabled: Bool
    @Published private(set) var mlxAvailable: Bool?
    @Published private(set) var separationBackend: SeparationBackend?
    @Published private(set) var needsMicPermission = false
    @Published private(set) var enrolled = false
    @Published private(set) var hasProfileFile = false
    @Published private(set) var ioError: String?
    @Published private(set) var detail = ""
    @Published private(set) var registration: Registration = .idle
    @Published private(set) var registrationPreparing = false
    @Published private(set) var comparisonCapture: ComparisonCapture = .idle
    @Published private(set) var comparisonPreparing = false
    @Published private(set) var comparisonPlayback: ComparisonPlayback?
    @Published private(set) var comparisonPlaybackTime: TimeInterval = 0
    @Published private(set) var comparisonPlaybackDevices: [PlaybackDevice] = []
    @Published private(set) var comparisonPlaybackUID = ""
    @Published private(set) var comparisonPlaybackVolume: Float = 0.5
    @Published private(set) var comparisonAnalysis: ClipAnalysis?
    @Published private(set) var comparisonInputLevel: Float = 0
    @Published private(set) var comparisonOutputLevel: Float = 0
    @Published var comparisonError: String?
    private var comparisonClip: ComparisonClip?
    private var comparisonAudio: any ComparisonPlaybackRouting = ComparisonAudio()
    private var comparisonPlayer: (player: any ComparisonPlaybackPlayer, device: String)?

    private let worker = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/NivreluneWorker").path
    private let store: PrivateStore
    private let preferences: ControllerPreferences
    private let authorizationStatus: () -> AVAuthorizationStatus
    private let monotonicTime: () -> TimeInterval
    private var engine: OpaquePointer?
    private var activeProfile: Data?
    private var cpuFallbackInSession = false
    private static let recoveryDelays: [TimeInterval] = [1, 2, 4]
    private static let stableRecoveryInterval: TimeInterval = 30
    private var retryAt: TimeInterval?
    private var recoveryAttempts = 0
    private var stableSeparationSince: TimeInterval?
    private var timer: Timer?
    private var ticks = 0
    private var lastStats: NLStats?
    private var epoch = 0
    private var enrollmentJob: RegistrationJob?
    private var running = false
    private enum Operation { case stream, enrollment, comparison }
    private var operation: Operation?
    private var permissionRequestPending = false
    private var requiresResume: Bool {
        get { preferences.bool(forKey:"manualResume") }
        set { preferences.set(newValue, forKey:"manualResume") }
    }

    init(store: PrivateStore = PrivateStore(), preferences: ControllerPreferences = UserDefaults.standard,
         authorizationStatus: @escaping () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) },
         monotonicTime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         comparisonAudio: (any ComparisonPlaybackRouting)? = nil) {
        self.store = store
        self.preferences = preferences
        self.authorizationStatus = authorizationStatus
        self.monotonicTime = monotonicTime
        if let comparisonAudio { self.comparisonAudio = comparisonAudio }
        selectedID = preferences.string(forKey:"inputUID") ?? ""
        mlxEnabled = !preferences.bool(forKey: "mlxDisabled")
        comparisonPlaybackUID = preferences.string(forKey: "developmentPlaybackUID") ?? ""
        if let saved = preferences.string(forKey: "developmentPlaybackVolume"), let volume = Float(saved), volume.isFinite {
            comparisonPlaybackVolume = min(1, max(0, volume))
        }
    }

    func start() {
        guard !running else { return }
        running = true
        store.write(.start)
        refreshComparisonPlaybackDevices()
        hasProfileFile = FileManager.default.fileExists(atPath:store.profile.path)
        do { enrolled = try store.load() != nil }
        catch PrivateStore.Failure.keychain {
            detail = "登録データの鍵を利用できません。キーチェーンを確認してアプリを再起動してください。"
            store.write(.registration,.storage)
        } catch {
            detail = "登録データを使用できません。声を登録し直してください。"
            store.write(.registration,.incompatible)
        }
        refresh()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    var canPresentUpdate: Bool {
        guard engine == nil, !streaming, !permissionRequestPending, !registrationPreparing,
              operation != .enrollment, operation != .comparison,
              !comparisonPreparing, !comparisonActive, comparisonPlayback == nil else { return false }
        switch registration {
        case .recording, .processing: return false
        default: return true
        }
    }

    func reserveForUpdate() -> Bool {
        guard canPresentUpdate else { return false }
        updateReserved = true
        return true
    }

    func releaseUpdateReservation() {
        updateReserved = false
    }

    func stop() {
        running = false
        timer?.invalidate()
        timer = nil
        cancelRegistration()
        cancelComparisonSession()
        deleteComparisonClip()
        stopStreaming()
        store.write(.stop)
    }

    func retryIO() {
        guard !updateReserved, running else { return }
        guard let operation else {
            refresh()
            ioError = nil
            needsMicPermission = authorizationStatus() == .denied
            return
        }
        if operation != .enrollment { streaming = true }
        switch authorizationStatus() {
        case .notDetermined:
            needsMicPermission = true
            ioError = "マイクへのアクセスを許可してください。"
            guard !permissionRequestPending else { return }
            permissionRequestPending = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.permissionRequestPending = false
                    if self.engine == nil { self.retryIO() }
                }
            }
        case .authorized: needsMicPermission = false; connect()
        default: denied()
        }
    }

    private func denied() {
        needsMicPermission = true
        store.write(.authorization,.denied)
        failIO("マイクの権限がありません。システム設定でNivreluneを許可し、再試行してください。")
    }

    @discardableResult private func refresh() -> Bool {
        guard let devices = nl_devices() else { return false }
        defer { nl_free_devices(devices) }
        let list: [Mic] = (0..<nl_count(devices)).compactMap { i in
            guard let uid = nl_uid(devices,i), let name = nl_name(devices,i) else { return nil }
            return Mic(id: String(cString:uid), name: String(cString:name))
        }
        if list != microphones { microphones = list }
        if selectedID.isEmpty, let first = list.first {
            selectedID = first.id
            preferences.set(first.id, forKey:"inputUID")
        }
        return nl_has_driver(devices) != 0
    }

    func select(_ id: String) {
        guard microphones.contains(where: { $0.id == id }), id != selectedID else { return }
        selectedID = id
        preferences.set(id, forKey:"inputUID")
        if streaming && operation == .stream { retryIO() }
        else if operation == nil || operation == .stream {
            operation = nil
            ioError = nil
        }
    }

    private func connect() {
        guard let operation else { return }
        closeIO()
        guard refresh() else { hardwareError(2); return }
        guard microphones.contains(where: { $0.id == selectedID }) else { hardwareError(1); return }
        guard let e = nl_create(worker) else { hardwareError(3); return }
        // Enrollment never reaches the virtual mic. A comparison starts muted
        // until the streaming model has produced output.
        let code = nl_open(e,selectedID,operation == .stream ? 0 : 1)
        if code != 0 { nl_destroy(e); hardwareError(code); return }
        if operation == .comparison { nl_comparison_private(e, 1) }
        engine = e
        mlxAvailable = nl_mlx_available(e) != 0
        streaming = operation != .enrollment
        ioError = nil
        store.write(.hardware,rate: Int(nl_stats(e).inputRate))
        if operation == .enrollment {
            registrationPreparing = false
            nl_record(e)
            registration = .recording(0)
            return
        }
        if operation == .comparison {
            launch()
            if !workerRequested { interruptComparison() }
            return
        }
        if enrolled {
            if requiresResume { detail = "分離を再開するには「分離を再開」を押してください。" }
            else { launch() }
        } else if detail.isEmpty {
            detail = "声を登録すると分離を使えます。"
            store.write(.bypass,.noProfile)
        }
    }

    private func closeIO() {
        resetRecovery()
        if let e = engine {
            engine = nil
            nl_mute(e,1)
            if workerRequested { store.write(.workerExit,.interrupted) }
            store.write(.metrics,stats:nl_stats(e))
            nl_destroy(e)
        }
        clearActiveProfile()
        streaming = false
        workerRequested = false
        separating = false
        separationBackend = nil
        lastStats = nil
        comparisonInputLevel = 0
        comparisonOutputLevel = 0
    }

    private func hardwareError(_ code: Int32) {
        let reason: PrivateStore.Reason
        let message: String
        switch code {
        case 1: reason = .noInput; message = "選択したマイクがありません。接続し直すか、別の入力マイクを選んでください。"
        case 2: reason = .noDriver; message = "Nivrelune Mic が見つかりません。インストールを確認し、再試行してください。"
        case 4: reason = .render; message = "仮想マイクに出力できません。通話アプリを閉じ、再試行してください。"
        default: reason = .capture; message = "マイクの音を取得できません。入力マイクを確認し、再試行してください。"
        }
        store.write(.hardware,reason)
        failIO(message)
    }

    private func failIO(_ message: String) {
        if operation == .enrollment {
            cancelRegistration()
            registration = .failure(message)
        }
        if operation == .comparison { interruptComparison() }
        closeIO()
        ioError = message
    }

    private func tick() {
        guard running else { return }
        ticks += 1
        tickComparisonPlayback()
        if ticks % 20 == 0 { refreshComparisonPlaybackDevices() }
        guard let e = engine else {
            if ticks % 20 == 0 { refresh() }
            return
        }
        let s = nl_stats(e)
        if s.inputFailed != 0 {
            let code = nl_check_devices(e)
            if code == 5 && operation == .stream { store.write(.hardware,.sampleRate); connect() }
            else { hardwareError(code == 0 ? 3 : code) }
            return
        }
        if workerRequested {
            if s.mode < 0 { handleFault(s.mode); if engine == nil { return } }
            else if s.mode == 3 { separationIsLive() }
        }
        if case .recording = registration {
            if s.recording >= 80001 { processRecording(e); return }
            else { registration = .recording(Double(max(s.recording-1,0))/80000) }
        }
        if comparisonActive { tickComparisonLevels(e) }
        tickComparison(e)
        if engine == nil { return }
        if ticks % 10 == 0 {
            guard authorizationStatus() == .authorized else { denied(); return }
            let code = nl_check_devices(e)
            if code == 5 && operation == .stream { store.write(.hardware,.sampleRate); connect(); return }
            if code != 0 { hardwareError(code); return }
            if let old = lastStats {
                if s.inputs == old.inputs { hardwareError(3); return }
                if s.outputs == old.outputs { hardwareError(4); return }
            }
            lastStats = s
            if ticks % 20 == 0 { refresh() }
            if ticks % 300 == 0 { store.write(.metrics,stats:s) }
        }
        tickRecovery()
    }

    func startStreaming() {
        guard !updateReserved, running, engine == nil, operation != .enrollment else { return }
        switch registration {
        case .recording, .processing: return
        default: break
        }
        guard !comparisonActive else { return }
        stopComparisonPlayback()
        cpuFallbackInSession = false
        operation = .stream
        retryIO()
    }

    func stopStreaming() {
        if recoveringSeparation { store.write(.automaticRecovery,.cancelled) }
        if operation == .enrollment { cancelRegistration() }
        cancelComparison()
        operation = nil
        closeIO()
        cpuFallbackInSession = false
        ioError = nil
        needsMicPermission = false
    }

    private func launch(forceCPU: Bool = false) {
        guard let e = engine, !workerRequested, enrolled else { return }
        let data: Data
        do {
            if let activeProfile { data = activeProfile }
            else {
                guard let loaded = try store.load() else { throw PrivateStore.Failure.badProfile }
                activeProfile = loaded
                data = loaded
            }
        } catch {
            resetRecovery()
            clearActiveProfile()
            requiresResume = true
            enrolled = false
            hasProfileFile = FileManager.default.fileExists(atPath:store.profile.path)
            if case PrivateStore.Failure.keychain = error {
                detail = "登録データの鍵を利用できません。キーチェーンを確認してアプリを再起動してください。"
                store.write(.bypass,.storage)
            } else {
                detail = "登録データを使用できません。声を登録し直してください。"
                store.write(.bypass,.incompatible)
            }
            return
        }
        workerRequested = true
        let available = nl_mlx_available(e) != 0
        mlxAvailable = available
        if forceCPU { cpuFallbackInSession = true }
        nl_use_mlx(e, mlxEnabled && available && !cpuFallbackInSession ? 1 : 0)
        store.write(.workerStart)
        data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            nl_separate(e,p.bindMemory(to: UInt8.self).baseAddress,Int32(p.count))
        }
        let backend: SeparationBackend = nl_using_mlx(e) != 0 ? .mlx : .cpu
        separationBackend = backend
        store.write(.backend, backend == .mlx ? .mlx : .cpu)
        detail = recoveringSeparation ? "CPUで分離を再起動しています。" : "\(backend.rawValue)で分離を準備しています。"
    }

    var canChangeMLX: Bool {
        guard operation != .enrollment, operation != .comparison else { return false }
        switch registration {
        case .recording, .processing: return false
        default: return true
        }
    }

    func setMLXEnabled(_ enabled: Bool) {
        guard canChangeMLX, enabled != mlxEnabled else { return }
        mlxEnabled = enabled
        preferences.set(!enabled, forKey: "mlxDisabled")
        // Keep an automatic CPU retry bounded even when changing future preferences.
        guard operation == .stream, let e = engine, workerRequested, !recoveringSeparation else { return }
        let available = nl_mlx_available(e) != 0
        mlxAvailable = available
        let selected: SeparationBackend = enabled && available ? .mlx : .cpu
        guard selected != separationBackend else { return }
        cpuFallbackInSession = false
        resetRecovery()
        bypass(.user)
        launch()
    }

    func resumeSeparation() {
        guard operation == .stream, engine != nil && enrolled && !workerRequested && !recoveringSeparation else { return }
        resetRecovery()
        cpuFallbackInSession = false
        requiresResume = false
        store.write(.manualResume,.user)
        launch()
    }

    func disableSeparation() {
        guard operation == .stream else { return }
        requiresResume = true
        if recoveringSeparation { store.write(.automaticRecovery,.cancelled) }
        resetRecovery()
        bypass(.user)
        clearActiveProfile()
        detail = "手動で分離をオフにしました。"
    }

    private func clearActiveProfile() {
        if let count = activeProfile?.count { activeProfile?.resetBytes(in: 0..<count) }
        activeProfile = nil
    }

    private func resetRecovery() {
        retryAt = nil
        recoveryAttempts = 0
        stableSeparationSince = nil
        recoveringSeparation = false
    }

    private func separationIsLive() {
        if !separating {
            separating = true
            if recoveringSeparation { store.write(.automaticRecovery,.ok) }
            recoveringSeparation = false
            stableSeparationSince = monotonicTime()
            detail = ""
        }
        if let since = stableSeparationSince, monotonicTime() - since >= Self.stableRecoveryInterval {
            recoveryAttempts = 0
            stableSeparationSince = nil
        }
    }

    private func tickRecovery() {
        guard let retryAt, monotonicTime() >= retryAt else { return }
        guard operation == .stream, engine != nil, streaming, enrolled, !requiresResume,
              activeProfile != nil, !workerRequested, authorizationStatus() == .authorized else {
            resetRecovery()
            return
        }
        self.retryAt = nil
        store.write(.automaticRecovery,.retry)
        launch(forceCPU: true)
    }

    private func bypass(_ reason: PrivateStore.Reason) {
        if let e = engine {
            if workerRequested { store.write(.workerExit,reason) }
            nl_bypass(e)
        }
        workerRequested = false
        separating = false
        separationBackend = nil
        store.write(.bypass,reason)
    }

    private func handleFault(_ mode: Int32) {
        let failedMLX = engine.map { nl_using_mlx($0) != 0 } ?? false
        let reason: PrivateStore.Reason
        switch mode {
        case -2: reason = .deadline; detail = "分離音が期限に間に合わず、原音に切り替えました。"
        case -3: reason = .startFailure; detail = "分離ワーカーを起動できません。アプリのインストールを確認してください。"
        case -4: reason = .overload; detail = "分離処理が追いつかず、原音に切り替えました。"
        case -5: reason = .incompatible; detail = "分離結果または登録データが無効です。再登録してください。"
        default: reason = .exit; detail = "分離ワーカーが停止し、原音に切り替えました。"
        }
        if operation == .comparison {
            // Only a failed preparation can be retried. Once the user has
            // started the bounded capture, discard any partial comparison.
            if failedMLX && comparisonPreparing, activeProfile != nil {
                bypass(reason)
                launch(forceCPU: true)
                if workerRequested { return }
            }
            requiresResume = true
            interruptComparison()
            if failedMLX { comparisonError = "MLXの分離処理に失敗し、比較録音を中止しました。" }
            return
        }
        bypass(reason)
        stableSeparationSince = nil
        let retryable = failedMLX || [-1, -2, -3, -4].contains(mode)
        if operation == .stream && retryable && !requiresResume && activeProfile != nil {
            if failedMLX { cpuFallbackInSession = true }
            if recoveryAttempts < Self.recoveryDelays.count {
                let delay = Self.recoveryDelays[recoveryAttempts]
                recoveryAttempts += 1
                retryAt = monotonicTime() + delay
                recoveringSeparation = true
                detail = failedMLX ? "MLXで分離できなかったため、CPUで再試行します（\(recoveryAttempts)/\(Self.recoveryDelays.count)）。" :
                    "原音に切り替えました。CPUで分離を再試行します（\(recoveryAttempts)/\(Self.recoveryDelays.count)）。"
                return
            }
            detail = "CPUでの再試行に失敗しました。原音を出力しています。分離を手動で再開できます。"
            store.write(.automaticRecovery,.exhausted)
        }
        requiresResume = true
        resetRecovery()
        clearActiveProfile()
    }

    func beginRegistration() {
        guard !updateReserved, running else { return }
        guard !comparisonActive else { return }
        stopComparisonPlayback()
        cancelRegistration()
        stopStreaming()
        operation = .enrollment
        registrationPreparing = true
        registration = .recording(0)
        retryIO()
    }

    func cancelRegistration() {
        switch registration {
        case .recording, .processing: store.write(.registration,.cancelled)
        default: break
        }
        epoch += 1
        enrollmentJob?.cancel()
        enrollmentJob = nil
        registrationPreparing = false
        if operation == .enrollment {
            if let e = engine { nl_cancel(e) }
            operation = nil
            closeIO()
        }
        registration = .idle
    }

    private func processRecording(_ e: OpaquePointer) {
        var audio = [Float](repeating: 0,count:80000)
        let count = audio.withUnsafeMutableBufferPointer { nl_take_recording(e,$0.baseAddress,Int32($0.count)) }
        operation = nil
        closeIO()
        guard count == 80000 else { registrationFailure(.capture); return }
        guard let job = RegistrationJob() else { registrationFailure(.startFailure); return }
        enrollmentJob = job
        registration = .processing
        let token = epoch, path = worker, samples = audio
        store.write(.registrationWorkerStart)
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Data? in
                var n: Int32 = 0
                let bytes = samples.withUnsafeBufferPointer {
                    nl_enroll_job(job.handle,path,$0.baseAddress,Int32($0.count),&n)
                }
                guard let bytes else { return nil }
                defer { nl_free_profile(bytes,n) }
                return Data(bytes:bytes,count:Int(n))
            }.value
            guard let self, self.running else { return }
            guard self.epoch == token else {
                self.store.write(.registrationWorkerExit,.cancelled)
                return
            }
            self.enrollmentJob = nil
            self.store.write(.registrationWorkerExit, result == nil ? .invalidVoice : .ok)
            guard let result else { self.registrationFailure(.invalidVoice); return }
            do { try self.store.save(result) }
            catch { self.registrationFailure(.storage); return }
            self.enrolled = true
            self.hasProfileFile = true
            self.registration = .success
            self.store.write(.registration)
            self.detail = "声を登録しました。「開始」を押すと仮想マイクに音声を出力します。"
        }
    }
    private func registrationFailure(_ reason: PrivateStore.Reason) {
        requiresResume = true
        bypass(reason)
        let message: String
        switch reason {
        case .storage: message = "特徴データを保存できません。空き容量とキーチェーンを確認してください。"
        case .startFailure: message = "登録処理を起動できません。再試行してください。"
        default: message = "静かな場所で、5秒間続けて話してください。"
        }
        registration = .failure(message)
        detail = enrolled ? "再登録に失敗しました。以前の登録データを保持しています。" : "登録に失敗しました。"
        store.write(.registration,reason)
    }

    func deleteVoice() {
        deleteComparisonClip()
        cancelRegistration()
        stopStreaming()
        requiresResume = true
        do {
            let keyRemoved = try store.delete()
            enrolled = false
            hasProfileFile = false
            requiresResume = false
            detail = keyRemoved ? "登録データを削除しました。" :
                "登録データを削除しました。暗号鍵が残っている可能性があります。キーチェーンを確認してください。"
            store.write(.deleted,keyRemoved ? .ok : .storage)
        } catch {
            detail = "登録データを削除できませんでした。ディスクの権限を確認してください。"
            store.write(.deleted,.storage)
        }
    }
    func diagnostics() -> String {
        if let e = engine { store.write(.metrics,stats:nl_stats(e)) }
        return store.diagnostics()
    }

    var comparisonActive: Bool {
        if case .recording = comparisonCapture { return true }
        return false
    }

    func beginComparison() {
        guard !updateReserved, running, enrolled, operation != .enrollment, !comparisonCapture.isRecording else { return }
        switch registration {
        case .recording, .processing: return
        default: break
        }
        stopComparisonPlayback()
        stopStreaming()
        operation = .comparison
        comparisonPreparing = true
        comparisonCapture = .recording(0)
        retryIO()
    }

    func cancelComparisonSession() {
        cancelComparison()
        stopComparisonPlayback()
    }

    func cancelComparison() {
        guard comparisonActive else { return }
        if let e = engine {
            nl_debug_cancel(e)
            _ = nl_debug_recording(e)
        }
        comparisonPreparing = false
        comparisonCapture = .idle
        operation = nil
        closeIO()
    }

    private func interruptComparison() {
        guard comparisonActive else { return }
        cancelComparison()
        comparisonError = "入力または分離状態を確認できず、比較録音を中止しました。"
    }

    private func tickComparisonLevels(_ e: OpaquePointer) {
        var raw: Float = 0
        var wet: Float = 0
        nl_debug_levels(e, &raw, &wet)
        comparisonInputLevel = raw
        comparisonOutputLevel = wet
    }

    private func tickComparison(_ e: OpaquePointer) {
        guard comparisonActive else { return }
        if comparisonPreparing {
            guard separating else { return }
            nl_mute(e,0)
            guard nl_debug_record(e) == 1 else { interruptComparison(); return }
            comparisonPreparing = false
        }
        let progress = Int(nl_debug_recording(e))
        let frames = ComparisonClip.frameCount
        guard progress > 0 else { interruptComparison(); return }
        guard progress == frames + 1 else {
            comparisonCapture = .recording(Double(progress - 1) / Double(frames))
            return
        }
        var input = [Float](repeating: 0, count: frames)
        var output = [Float](repeating: 0, count: frames)
        defer {
            input.withUnsafeMutableBytes { bytes in
                if let address = bytes.baseAddress { _ = memset_s(address, bytes.count, 0, bytes.count) }
            }
            output.withUnsafeMutableBytes { bytes in
                if let address = bytes.baseAddress { _ = memset_s(address, bytes.count, 0, bytes.count) }
            }
        }
        let count = input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { rendered in
                nl_debug_take_recording(e, source.baseAddress, rendered.baseAddress, Int32(frames))
            }
        }
        guard count == frames else { interruptComparison(); return }
        // End the temporary stream before touching persistent storage or enabling playback.
        cancelComparison()
        do {
            let clip = try ComparisonClip(input: input, output: output)
            comparisonClip = clip
            comparisonAnalysis = clip.analysis
        } catch {
            comparisonError = "比較録音を作成できませんでした。再度お試しください。"
        }
    }

    func deleteComparisonClip() {
        stopComparisonPlayback()
        comparisonClip = nil
        comparisonAnalysis = nil
    }

    var comparisonPlaybackAvailable: Bool {
        comparisonPlaybackDevices.contains { $0.uid == comparisonPlaybackUID }
    }

    func refreshComparisonPlaybackDevices() {
        let devices = comparisonAudio.availableDevices()
        if comparisonPlaybackDevices != devices { comparisonPlaybackDevices = devices }
        if comparisonPlaybackUID.isEmpty, let uid = comparisonAudio.defaultDeviceUID(), devices.contains(where: { $0.uid == uid }) {
            comparisonPlaybackUID = uid
            preferences.set(uid, forKey: "developmentPlaybackUID")
        }
    }

    func selectComparisonPlaybackDevice(_ uid: String) {
        guard uid != comparisonPlaybackUID, comparisonPlaybackDevices.contains(where: { $0.uid == uid }) else { return }
        stopComparisonPlayback()
        comparisonPlaybackUID = uid
        preferences.set(uid, forKey: "developmentPlaybackUID")
        if !comparisonAudio.isDeviceAvailable(uid) {
            refreshComparisonPlaybackDevices()
            comparisonError = "選択した再生先が切断されています。接続を確認するか、別の出力先を選んでください。"
        }
    }

    func setComparisonPlaybackVolume(_ volume: Float) {
        guard volume.isFinite else { return }
        let value = min(1, max(0, volume))
        comparisonPlaybackVolume = value
        comparisonPlayer?.player.volume = value
        preferences.set(String(value), forKey: "developmentPlaybackVolume")
    }

    private func canPlayComparisonAudio() -> Bool {
        guard !updateReserved, running, !streaming, engine == nil, operation != .enrollment, !comparisonCapture.isRecording else { return false }
        switch registration {
        case .recording, .processing: return false
        default: break
        }
        refreshComparisonPlaybackDevices()
        guard comparisonPlaybackAvailable, comparisonAudio.isDeviceAvailable(comparisonPlaybackUID) else {
            comparisonError = "選択した再生先を利用できません。接続を確認するか、別の出力先を選んでください。"
            return false
        }
        return true
    }

    private func startComparisonAudio(_ wave: Data) throws {
        let uid = comparisonPlaybackUID
        let player = try comparisonAudio.play(wave, deviceUID: uid, volume: comparisonPlaybackVolume)
        comparisonPlayer = (player, uid)
    }

    func playComparisonClip(_ track: ComparisonPlayback) {
        guard let clip = comparisonClip, canPlayComparisonAudio() else { return }
        stopComparisonPlayback()
        do {
            var wave = try clip.wave(input: track == .input)
            defer { wave.resetBytes(in: 0..<wave.count) }
            try startComparisonAudio(wave)
            comparisonPlayback = track
        } catch ComparisonAudio.Failure.localOutputUnavailable {
            comparisonError = "選択した再生先を利用できません。接続を確認するか、別の出力先を選んでください。"
        } catch {
            comparisonError = "比較録音を再生できませんでした。"
        }
    }

    func stopComparisonPlayback() {
        comparisonPlayer?.player.stop()
        comparisonPlayer = nil
        comparisonPlayback = nil
        comparisonPlaybackTime = 0
    }

    private func tickComparisonPlayback() {
        guard let playback = comparisonPlayer else { return }
        guard playback.player.currentDevice == playback.device, comparisonAudio.isDeviceAvailable(playback.device) else {
            stopComparisonPlayback()
            refreshComparisonPlaybackDevices()
            comparisonError = "選択した再生先が切断されたため、再生を停止しました。"
            return
        }
        guard !streaming, engine == nil, playback.player.isPlaying else { stopComparisonPlayback(); return }
        comparisonPlaybackTime = min(max(0, playback.player.currentTime), playback.player.duration)
    }
}

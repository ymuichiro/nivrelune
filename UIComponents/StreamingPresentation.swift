import NotelligentUI
import SwiftUI

public enum MicStatus: String, Equatable {
    case unavailable = "入出力不可"
    case stopped = "停止中"
    case on = "分離中"
    case recovering = "CPU復旧中"
    case off = "分離オフ"

    public init(error: String?, streaming: Bool, separating: Bool, recovering: Bool) {
        if error != nil { self = .unavailable }
        else if !streaming { self = .stopped }
        else if separating { self = .on }
        else if recovering { self = .recovering }
        else { self = .off }
    }

    public var symbol: String {
        switch self {
        case .unavailable: return "exclamationmark.triangle.fill"
        case .stopped: return "stop.circle"
        case .on: return "waveform"
        case .recovering: return "arrow.clockwise.circle"
        case .off: return "mic.fill"
        }
    }

    public var tint: Color {
        switch self {
        case .unavailable: return .red
        case .stopped: return .secondary
        case .on: return .primary
        case .recovering: return .orange
        case .off: return .orange
        }
    }

    public func outputMessage(backend: String?) -> String? {
        switch self {
        case .unavailable: return nil
        case .stopped: return "音声処理を開始するまで仮想マイクは無音です。"
        case .recovering: return "原音を出力しています。周囲の声も届きます。"
        case .off: return "周囲の声も届きます"
        case .on:
            if let backend { return "登録した声を分離しています · \(backend)" }
            return "登録した声を分離しています"
        }
    }

}

public struct MicPresentation: Equatable {
    public let status: MicStatus
    public let outputMessage: String?
    public let outputEmphasized: Bool

    public init(error: String?, streaming: Bool, separating: Bool, recovering: Bool, backend: String?) {
        status = MicStatus(error: error, streaming: streaming, separating: separating, recovering: recovering)
        // Recovery and separation are published separately. Preserve the raw-audio warning
        // until recovery is cleared, including the brief transition into live separation.
        let outputStatus: MicStatus = error == nil && streaming && recovering ? .recovering : status
        outputMessage = outputStatus.outputMessage(backend: backend)
        outputEmphasized = streaming && !separating
    }
}

public struct StreamingPresentation: Equatable {
    public enum Action: Equatable {
        case start, stop

        public var title: String { self == .start ? "音声処理を開始" : "音声処理を停止" }
        public var symbol: String { self == .start ? "play.fill" : "stop.fill" }
    }

    public let action: Action
    public let isEnabled: Bool

    public init(streaming: Bool, registrationBusy: Bool, registrationPreparing: Bool,
                comparisonBusy: Bool, comparisonPlaying: Bool, updateReserved: Bool) {
        action = streaming ? .stop : .start
        isEnabled = !registrationBusy && !registrationPreparing && !comparisonBusy && !comparisonPlaying && !updateReserved
    }
}

public struct StreamingActionButton: View {
    public let presentation: StreamingPresentation
    private let action: () -> Void

    public init(presentation: StreamingPresentation, action: @escaping () -> Void) {
        self.presentation = presentation
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Label(presentation.action.title, systemImage: presentation.action.symbol)
        }
        .notelligentPrimaryAction()
        .accessibilityIdentifier("nl.streaming")
        .disabled(!presentation.isEnabled)
    }
}

public struct MicStatusLabel: View {
    let status: MicStatus

    public init(status: MicStatus) { self.status = status }

    public var body: some View {
        Label(status.rawValue, systemImage: status.symbol)
            .font(.title3.weight(.semibold))
            .foregroundStyle(status.tint)
    }
}

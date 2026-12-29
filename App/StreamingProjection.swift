import NivreluneUI

@MainActor
extension Controller {
    var micPresentation: MicPresentation {
        MicPresentation(error: ioError, streaming: streaming, separating: separating,
                        recovering: recoveringSeparation, backend: separationBackend?.rawValue)
    }

    var streamingPresentation: StreamingPresentation {
        StreamingPresentation(streaming: streaming, registrationBusy: registration.busy,
                              registrationPreparing: registrationPreparing, comparisonBusy: comparisonBusy,
                              comparisonPlaying: comparisonPlayback != nil, updateReserved: updateReserved)
    }
}

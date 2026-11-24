import Foundation

struct CaptureJob: Codable, Equatable, Identifiable {
    enum State: String, Codable {
        case queued, waitingMemory, running, saving, needsRetry, failed, saved
    }
    let id: UUID
    var source: CapturedSource
    var state: State
    var attempt: Int
    var failureMessage: String?
    var assetLocalIdentifier: String?

    init(source: CapturedSource) {
        id = source.id
        self.source = source
        state = .queued
        attempt = 0
    }
}

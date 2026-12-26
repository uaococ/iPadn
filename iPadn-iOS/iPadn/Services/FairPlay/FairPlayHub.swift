import Foundation
import Combine

/// One decryption at a time for the whole app: the download page, the lab and
/// the UI test hook all drive the same service, so two runs can never overlap.
@MainActor
final class FairPlayHub: ObservableObject {
    static let shared = FairPlayHub()

    let service = FairPlayService()

    private init() {
        // Forward the service's changes so views observing the hub update.
        service.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    private var cancellables = Set<AnyCancellable>()

    func start(source: URL, displayName: String) {
        service.start(source: source, displayName: displayName)
    }
}

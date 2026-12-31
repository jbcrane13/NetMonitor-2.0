//
//  ISPCardViewModel.swift
//  NetMonitor
//

import Foundation
import Observation

@MainActor
@Observable
final class ISPCardViewModel {
    private(set) var publicIP: String?
    var errorMessage: String?

    private let service: any PublicIPLookupServiceProtocol

    init(service: any PublicIPLookupServiceProtocol = PublicIPLookupService()) {
        self.service = service
    }

    func load() async {
        publicIP = nil
        errorMessage = nil
        do {
            publicIP = try await service.lookup()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Keep the last reading only while the refresh addresses the same session.
package struct ConsoleCreditReading: Sendable {
    package private(set) var credits: APICredits?
    package private(set) var failure: APICreditReadFailure?
    private var sessionIdentity: Int?

    package init() {}

    package mutating func record(_ observation: ConsoleCreditObservation) {
        if observation.sessionIdentity == nil || observation.sessionIdentity != sessionIdentity {
            credits = nil
        }
        sessionIdentity = observation.sessionIdentity
        switch observation.result {
        case let .success(newCredits):
            credits = newCredits
            failure = nil
        case let .failure(error):
            failure = error
        }
    }
}

/// The session identity is process-local and stays outside the credit model.
package struct ConsoleCreditObservation: Sendable {
    package let result: Result<APICredits, APICreditReadFailure>
    let sessionIdentity: Int?
}

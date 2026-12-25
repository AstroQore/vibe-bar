@MainActor
package final class QuotaConsentChoice {
    private var revision = 0

    package init() {}

    package func begin() -> Int {
        revision += 1
        return revision
    }

    package func agree(_ choice: Int, after pending: Task<Void, Never>?, apply: () -> Void) async {
        await pending?.value
        guard !Task.isCancelled, revision == choice else { return }
        apply()
    }
}

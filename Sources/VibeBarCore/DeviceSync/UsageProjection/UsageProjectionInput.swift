extension UsageSummaryInput {
    /// The Mac supplies the existing harness-to-tool catalogue mapping.
    public static func hourEvents(_ value: SyncJSON, owner: String, recordKey: String) -> [Event] {
        hourEvents(value, owner: owner, recordKey: recordKey) { Harness(rawValue: $0)?.ledgerTool }
    }
}

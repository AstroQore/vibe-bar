/// Local opt-ins for the individual console billing sources.
public enum ConsoleCreditProvider: String, CaseIterable, Sendable {
    case anthropic, openAI, googleCloud
}

/// Quota sources retained in the schema for older files and devices.
public enum RetiredQuotaProviders {
    public static let tools: Set<ToolType> = [.chatgptChat]

    public static func contains(_ tool: ToolType) -> Bool {
        tools.contains(tool)
    }
}

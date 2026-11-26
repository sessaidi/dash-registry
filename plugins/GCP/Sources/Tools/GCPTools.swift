import DashKit
import Foundation
import Ingestor

/// Dashii's Google Cloud tools are the readers of what Dash fetched (`readers`); these calls are
/// the fetchers' own: any GET on googleapis.com.
extension GCPIntegration {
    var tools: [DashiiTool] { readers }

    func apiGet(_ address: String) async throws -> JSONValue {
        let client = try ingestClient
        guard let url = URL(string: address), client.connection.allows(url) else {
            throw ToolError("Only https://*.googleapis.com URLs are allowed.")
        }
        // Secret values stay out of the conversation: names and metadata only (gcp_secrets).
        if url.host()?.hasPrefix("secretmanager.") == true, url.path().hasSuffix(":access") {
            throw ToolError("Secret values can't be read; gcp_secrets lists names and metadata.")
        }
        let text = try await client.text(url.absoluteString)
        if text.count > Self.responseLimit { return .string(String(text.prefix(Self.responseLimit)) + "\n[truncated]") }
        return (try? JSONValue.parse(Data(text.utf8))) ?? .string(text)
    }
}

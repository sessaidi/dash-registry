import DashKit
import Foundation

/// Dashii's AWS tools: who Dash is (as last checked), and the readers of what Dash fetched.
/// None of them calls AWS.
extension AWSIntegration {
    var tools: [DashiiTool] {
        [
            DashiiTool(name: "aws_whoami", description: "The AWS identity (ARN), profile and region Dash uses, as checked when Dash started or at Settings › AWS › Check (checked_at).") { [weak self] _ in
                guard let self else { return nil }
                return whoami
            },
        ] + readers
    }

    /// The identity from the last check; no request.
    var whoami: JSONValue {
        var answer: JSONValue = ["arn": identity.map(JSONValue.string) ?? .null, "profile": .string(profileName), "region": .string(region),
                                 "checked_at": checkedAt.map { .string($0.formatted(.iso8601)) } ?? .null]
        if identity == nil {
            answer = answer.merging(["error": .string(lastError ?? "Not checked yet."), "hint": "The user can check again in Settings › AWS."])
        }
        return answer
    }

    /// First words of an action's name that only read. AWS query and JSON APIs are POSTs even for
    /// reads, and query APIs take their action in a GET too, so the action decides.
    nonisolated static let readOnlyPrefixes = ["Describe", "List", "Get", "BatchGet", "Search", "Lookup", "Query", "Scan", "Filter", "Select"]

    /// Throws unless the call only reads, and reads nothing secret. Every place AWS could take the
    /// action from is judged (`X-Amz-Target`, `Action=` in the address and in the body): a service
    /// uses its own and ignores the others. Dash never changes AWS.
    nonisolated static func requireReadOnly(method: String, url: URL, body: String?, target: String?) throws {
        func refuse(_ what: String) -> ToolError {
            ToolError("aws.api is read-only: \(what) could change AWS. Only Describe/List/Get-style actions run.")
        }
        let method = method.uppercased()
        guard ["GET", "POST"].contains(method) else { throw refuse("a \(method)") }
        let service = (url.host()?.lowercased() ?? "").split(separator: ".")
        // The user's own applications answer there, and any address may do anything.
        if service.contains("execute-api") { throw ToolError("aws.api reads AWS's own APIs, not applications behind API Gateway.") }
        let query = try RequestTarget.items(url.query(percentEncoded: true) ?? "")
        let fields = query + (try RequestTarget.items(body ?? ""))
        let actions = fields.filter { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "action" }.map { $0.value ?? "" }
            + (target.map { [$0.split(separator: ".").last.map(String.init) ?? $0] } ?? [])
        if method == "POST" {
            // Query and JSON APIs post to "/" and name their action. A path, or S3's "?delete",
            // makes it another kind of request, whatever action comes with it.
            guard ["", "/"].contains(url.path()), !service.contains(where: { $0.hasPrefix("s3") }),
                  query.allSatisfy({ ["action", "version"].contains($0.name.lowercased()) }) else { throw refuse("this POST") }
            guard !actions.isEmpty else { throw refuse("this call") }
        }
        for action in actions.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) {
            let reads = readOnlyPrefixes.contains { action.hasPrefix($0) && action.dropFirst($0.count).first?.isLowercase != true }
            guard reads else { throw refuse(action.isEmpty ? "this call" : action) }
            if givesSecret(action) { throw ToolError("\(action) returns secret values, which Dash never reads or stores.") }
        }
        // REST services name what they do in the path: these GETs answer with a token or a value.
        let path = try RequestTarget(url.path(percentEncoded: true).isEmpty ? "/" : url.path(percentEncoded: true)).segments.map { $0.lowercased() }
        if path.contains(where: { ["credentials", "token", "tokens", "federation", "authorization-token", "apikeys"].contains($0) }) {
            throw ToolError("This address can return credentials, which Dash never reads or stores.")
        }
    }

    /// Reads whose answer is itself a secret: GetSecretValue, GetParameter(s), GetSessionToken,
    /// GetAuthorizationToken, GetPasswordData, GetClusterCredentials…
    nonisolated static func givesSecret(_ action: String) -> Bool {
        guard action != "GetAccountPasswordPolicy" else { return false }
        return action.hasPrefix("GetParameter") || ["SecretValue", "Password", "Credential", "Token", "PrivateKey"].contains { action.contains($0) }
    }
}

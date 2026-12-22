import Foundation

/// The token endpoint call. Only `ClaudeTokenManager` uses it, and only for QuotaVadis's own login: redeeming a refresh
/// token rotates it, so doing that with Claude Code's would sign Claude Code out.
enum ClaudeTokenRefresher {
    static let endpoint = URL(string: "https://platform.claude.com/v1/oauth/token")!
    /// Claude Code's public OAuth client id (same one CodexBar uses).
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

    struct TokenResponse: Decodable, Sendable {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: Double
        enum CodingKeys: String, CodingKey { case accessToken = "access_token"; case refreshToken = "refresh_token"; case expiresIn = "expires_in" }
    }

    /// Redeems a refresh token. `unauthorized` = the server no longer accepts it.
    static func mint(_ refreshToken: String) async throws -> TokenResponse {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken),
            URLQueryItem(name: "client_id", value: clientID),
        ]
        request.httpBody = Data((form.percentEncodedQuery ?? "").utf8)
        let data: Data, response: URLResponse
        do { (data, response) = try await HTTP.session.data(for: request) }
        catch { throw ProviderError.network(error.localizedDescription) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw status == 400 || status == 401 ? ProviderError.unauthorized : ProviderError.http(status) }
        return try HTTP.decode(TokenResponse.self, from: data)
    }
}

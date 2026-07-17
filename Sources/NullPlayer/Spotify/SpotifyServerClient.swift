import Foundation
import AppKit
import CryptoKit
import FlyingFox

/// Client for the Spotify Web API (metadata/browsing only — no audio streaming).
///
/// Authentication uses the OAuth 2.0 Authorization Code flow with PKCE, so no
/// client secret is required. The user must create their own app at
/// https://developer.spotify.com/dashboard and register the redirect URI
/// `http://127.0.0.1:8917/callback` to obtain a Client ID.
class SpotifyServerClient {

    // MARK: - Constants

    static let redirectPort: UInt16 = 8917
    static let redirectURI = "http://127.0.0.1:8917/callback"
    static let scopes = [
        "playlist-read-private",
        "playlist-read-collaborative",
        "user-library-read",
        "user-read-private",
        "user-read-email",
        "user-follow-read",
        "user-top-read",
        "streaming",
        "user-read-playback-state",
        "user-modify-playback-state"
    ].joined(separator: " ")

    private static let apiBaseURL = URL(string: "https://api.spotify.com/v1")!
    private static let authorizeURL = URL(string: "https://accounts.spotify.com/authorize")!
    private static let tokenURL = URL(string: "https://accounts.spotify.com/api/token")!

    // MARK: - Properties

    private(set) var credentials: SpotifyAccountCredentials
    private let session: URLSession
    private let maxRetries = 3

    /// Called when tokens are refreshed so the manager can persist them
    var onCredentialsUpdated: ((SpotifyAccountCredentials) -> Void)?

    // MARK: - Initialization

    init(credentials: SpotifyAccountCredentials) {
        self.credentials = credentials

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        self.session = URLSession(configuration: config)
    }

    // MARK: - OAuth PKCE Login Flow

    /// Perform the full interactive PKCE login: opens the user's browser,
    /// captures the callback on a loopback HTTP server, exchanges the code
    /// for tokens, and returns credentials for the authenticated user.
    static func authenticate(clientId: String) async throws -> SpotifyAccountCredentials {
        // 1. PKCE code verifier + challenge
        let verifier = generateCodeVerifier()
        let challenge = codeChallenge(for: verifier)
        let state = UUID().uuidString

        // 2. Start loopback server to catch the redirect
        let address = try sockaddr_in.inet(ip4: "127.0.0.1", port: redirectPort)
        let server = HTTPServer(address: address)

        // Continuation resolved by the callback route
        let codeStream = AsyncThrowingStream<String, Error> { continuation in
            Task {
                await server.appendRoute("GET /callback") { request in
                    let query = request.query
                    if let error = query["error"] {
                        continuation.finish(throwing: SpotifyError.authorizationFailed(error))
                        return HTTPResponse(
                            statusCode: .ok,
                            headers: [.contentType: "text/html"],
                            body: Data("<html><body><h2>Spotify login failed: \(error)</h2>You can close this window.</body></html>".utf8)
                        )
                    }
                    guard let code = query["code"], query["state"] == state else {
                        continuation.finish(throwing: SpotifyError.authorizationFailed("missing code or state mismatch"))
                        return HTTPResponse(statusCode: .badRequest)
                    }
                    continuation.yield(code)
                    continuation.finish()
                    return HTTPResponse(
                        statusCode: .ok,
                        headers: [.contentType: "text/html"],
                        body: Data("<html><body><h2>Spotify login successful.</h2>You can close this window and return to the app.</body></html>".utf8)
                    )
                }
            }
        }

        let serverTask = Task { try await server.run() }
        defer { serverTask.cancel() }

        // Give the server a moment to bind before opening the browser
        try await Task.sleep(nanoseconds: 200_000_000)

        // 3. Open the authorization page in the default browser
        var components = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "scope", value: scopes)
        ]
        await MainActor.run {
            NSWorkspace.shared.open(components.url!)
        }

        // 4. Wait for the authorization code (with a 5-minute timeout)
        let code = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                for try await code in codeStream {
                    return code
                }
                throw SpotifyError.authorizationFailed("callback stream ended without a code")
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 300_000_000_000)
                throw SpotifyError.authorizationFailed("timed out waiting for browser login")
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }

        // 5. Exchange the code for tokens
        let token = try await exchangeToken(body: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "client_id": clientId,
            "code_verifier": verifier
        ])

        guard let refreshToken = token.refresh_token else {
            throw SpotifyError.authorizationFailed("no refresh token in response")
        }

        // 6. Fetch the user profile to identify the account
        var credentials = SpotifyAccountCredentials(
            id: "",
            displayName: "",
            clientId: clientId,
            accessToken: token.access_token,
            refreshToken: refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(token.expires_in)),
            grantedScope: token.scope
        )
        let tempClient = SpotifyServerClient(credentials: credentials)
        let user = try await tempClient.getCurrentUser()
        credentials = SpotifyAccountCredentials(
            id: user.id,
            displayName: user.displayName,
            clientId: clientId,
            accessToken: credentials.accessToken,
            refreshToken: credentials.refreshToken,
            expiresAt: credentials.expiresAt,
            grantedScope: credentials.grantedScope
        )
        return credentials
    }

    // MARK: - PKCE Helpers

    private static func generateCodeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 64)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncodedString()
    }

    private static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64URLEncodedString()
    }

    // MARK: - Token Management

    private static func exchangeToken(body: [String: String]) async throws -> SpotifyTokenResponseDTO {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0.value)" }
            .joined(separator: "&")
            .data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SpotifyError.invalidResponse
        }
        guard http.statusCode == 200 else {
            let message = String(data: data, encoding: .utf8)
            throw SpotifyError.httpError(http.statusCode, message)
        }
        return try JSONDecoder().decode(SpotifyTokenResponseDTO.self, from: data)
    }

    /// Refresh the access token if expired
    private func refreshTokenIfNeeded() async throws {
        guard credentials.isExpired else { return }

        let token: SpotifyTokenResponseDTO
        do {
            token = try await Self.exchangeToken(body: [
                "grant_type": "refresh_token",
                "refresh_token": credentials.refreshToken,
                "client_id": credentials.clientId
            ])
        } catch {
            NSLog("SpotifyServerClient: Token refresh failed: %@", error.localizedDescription)
            throw SpotifyError.tokenRefreshFailed
        }

        credentials.accessToken = token.access_token
        if let newRefresh = token.refresh_token {
            credentials.refreshToken = newRefresh
        }
        credentials.expiresAt = Date().addingTimeInterval(TimeInterval(token.expires_in))
        if let scope = token.scope {
            credentials.grantedScope = scope
        }
        onCredentialsUpdated?(credentials)
    }

    // MARK: - Request Infrastructure

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = [], as type: T.Type) async throws -> T {
        try await refreshTokenIfNeeded()

        var components = URLComponents(
            url: Self.apiBaseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        )!
        if !query.isEmpty {
            components.queryItems = query
        }

        var lastError: Error = SpotifyError.invalidResponse
        for attempt in 0..<maxRetries {
            var request = URLRequest(url: components.url!)
            request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw SpotifyError.invalidResponse
                }
                switch http.statusCode {
                case 200:
                    return try JSONDecoder().decode(T.self, from: data)
                case 429:
                    // Rate limited — honor Retry-After
                    let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 2.0
                    try await Task.sleep(nanoseconds: UInt64(retryAfter * 1_000_000_000))
                    lastError = SpotifyError.httpError(429, "rate limited")
                case 401:
                    // Force a refresh and retry
                    credentials.expiresAt = .distantPast
                    try await refreshTokenIfNeeded()
                    lastError = SpotifyError.httpError(401, "unauthorized")
                default:
                    throw SpotifyError.httpError(http.statusCode, String(data: data, encoding: .utf8))
                }
            } catch let error as SpotifyError {
                throw error
            } catch {
                lastError = error
                if attempt < maxRetries - 1 {
                    try await Task.sleep(nanoseconds: UInt64(500_000_000 * (attempt + 1)))
                }
            }
        }
        throw lastError
    }

    /// Follow Web API pagination, collecting all items
    private func getAllPages<Item: Decodable>(
        _ path: String,
        query: [URLQueryItem],
        as type: Item.Type,
        pageSize: Int = 50,
        maxItems: Int = 10_000
    ) async throws -> [Item] {
        var items: [Item] = []
        var offset = 0
        while items.count < maxItems {
            var pageQuery = query
            pageQuery.append(URLQueryItem(name: "limit", value: String(pageSize)))
            pageQuery.append(URLQueryItem(name: "offset", value: String(offset)))
            let page = try await get(path, query: pageQuery, as: SpotifyPagingDTO<Item>.self)
            items.append(contentsOf: page.items)
            if page.next == nil || page.items.isEmpty {
                break
            }
            offset += page.items.count
        }
        return items
    }

    // MARK: - User

    func getCurrentUser() async throws -> SpotifyAccount {
        let dto = try await get("me", as: SpotifyUserDTO.self)
        return SpotifyAccount(
            id: dto.id,
            displayName: dto.display_name ?? dto.id,
            email: dto.email,
            product: dto.product
        )
    }

    // MARK: - Playlists

    /// Fetch all of the user's playlists
    func getPlaylists() async throws -> [SpotifyPlaylist] {
        let dtos = try await getAllPages("me/playlists", query: [], as: SpotifyPlaylistDTO.self)
        return dtos.map(\.playlist)
    }

    /// Fetch all tracks in a playlist
    func getPlaylistTracks(playlistId: String) async throws -> [SpotifyTrack] {
        let dtos = try await getAllPages(
            "playlists/\(playlistId)/tracks",
            query: [],
            as: SpotifyPlaylistItemDTO.self,
            pageSize: 100
        )
        return dtos.compactMap { $0.track?.track }
    }

    // MARK: - Saved Library

    /// Fetch the user's saved ("liked") tracks
    func getSavedTracks(maxItems: Int = 2000) async throws -> [SpotifyTrack] {
        let dtos = try await getAllPages(
            "me/tracks",
            query: [],
            as: SpotifySavedTrackDTO.self,
            maxItems: maxItems
        )
        return dtos.compactMap { $0.track?.track }
    }

    /// Fetch the artists the user follows
    func getFollowedArtists() async throws -> [SpotifyArtist] {
        // Followed artists use cursor pagination under an "artists" wrapper
        struct FollowedArtistsResponse: Decodable {
            struct ArtistsPage: Decodable {
                let items: [SpotifyArtistDTO]
                struct Cursors: Decodable { let after: String? }
                let cursors: Cursors?
            }
            let artists: ArtistsPage
        }

        var artists: [SpotifyArtist] = []
        var after: String? = nil
        repeat {
            var query = [
                URLQueryItem(name: "type", value: "artist"),
                URLQueryItem(name: "limit", value: "50")
            ]
            if let after {
                query.append(URLQueryItem(name: "after", value: after))
            }
            let page = try await get("me/following", query: query, as: FollowedArtistsResponse.self)
            artists.append(contentsOf: page.artists.items.map(\.artist))
            after = page.artists.cursors?.after
        } while after != nil
        return artists
    }

    // MARK: - Search

    /// Search tracks, albums, artists and playlists
    func search(query: String, limit: Int = 30) async throws -> SpotifySearchResponseDTO {
        try await get("search", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "type", value: "track,album,artist,playlist"),
            URLQueryItem(name: "limit", value: String(limit))
        ], as: SpotifySearchResponseDTO.self)
    }

    // MARK: - Albums / Artists

    func getAlbumTracks(albumId: String) async throws -> [SpotifyTrack] {
        let dtos = try await getAllPages(
            "albums/\(albumId)/tracks",
            query: [],
            as: SpotifyTrackDTO.self
        )
        return dtos.compactMap(\.track)
    }

    func getArtistAlbums(artistId: String) async throws -> [SpotifyAlbum] {
        let dtos = try await getAllPages(
            "artists/\(artistId)/albums",
            query: [URLQueryItem(name: "include_groups", value: "album,single")],
            as: SpotifyAlbumDTO.self
        )
        return dtos.map(\.album)
    }

    // MARK: - Playback (Spotify Connect)

    /// Space-separated scopes granted at login (nil for logins that predate playback support)
    var grantedScope: String? { credentials.grantedScope }

    /// Return a currently-valid access token, refreshing if necessary.
    /// Used to hand a token to the librespot helper process.
    func validAccessToken() async throws -> String {
        try await refreshTokenIfNeeded()
        return credentials.accessToken
    }

    /// List the user's available Spotify Connect devices
    func getDevices() async throws -> [SpotifyDeviceDTO] {
        try await get("me/player/devices", as: SpotifyDevicesResponseDTO.self).devices
    }

    /// Start playback of the given track URIs on a specific Connect device
    func startPlayback(deviceId: String, uris: [String]) async throws {
        try await sendPlayerCommand(
            "me/player/play",
            query: [URLQueryItem(name: "device_id", value: deviceId)],
            body: ["uris": uris]
        )
    }

    /// PUT a player command. Accepts 200/202/204; maps common failures to
    /// descriptive errors (403 = no Premium, 404 = device gone).
    private func sendPlayerCommand(_ path: String, query: [URLQueryItem], body: [String: [String]]) async throws {
        try await refreshTokenIfNeeded()

        var components = URLComponents(
            url: Self.apiBaseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        )!
        if !query.isEmpty {
            components.queryItems = query
        }

        var lastError: Error = SpotifyError.invalidResponse
        for attempt in 0..<maxRetries {
            var request = URLRequest(url: components.url!)
            request.httpMethod = "PUT"
            request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw SpotifyError.invalidResponse
                }
                switch http.statusCode {
                case 200, 202, 204:
                    return
                case 429:
                    let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 2.0
                    try await Task.sleep(nanoseconds: UInt64(retryAfter * 1_000_000_000))
                    lastError = SpotifyError.httpError(429, "rate limited")
                case 401:
                    credentials.expiresAt = .distantPast
                    try await refreshTokenIfNeeded()
                    lastError = SpotifyError.httpError(401, "unauthorized")
                case 403:
                    throw SpotifyError.premiumRequired
                case 404:
                    throw SpotifyError.connectDeviceNotFound
                default:
                    throw SpotifyError.httpError(http.statusCode, String(data: data, encoding: .utf8))
                }
            } catch let error as SpotifyError {
                throw error
            } catch {
                lastError = error
                if attempt < maxRetries - 1 {
                    try await Task.sleep(nanoseconds: UInt64(500_000_000 * (attempt + 1)))
                }
            }
        }
        throw lastError
    }
}

// MARK: - Base64URL

private extension Data {
    /// RFC 4648 base64url encoding without padding (required by PKCE)
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

import Foundation
import AppKit

/// Singleton managing the linked Spotify account and cached library content.
///
/// Browsing/metadata uses the official Spotify Web API (OAuth PKCE).
/// Audio playback is NOT implemented yet — it will require a bundled
/// librespot-based helper process in a future iteration.
class SpotifyManager {

    // MARK: - Singleton

    static let shared = SpotifyManager()

    // MARK: - Notifications

    static let accountDidChangeNotification = Notification.Name("SpotifyAccountDidChange")
    static let connectionStateDidChangeNotification = Notification.Name("SpotifyConnectionStateDidChange")
    static let libraryContentDidPreloadNotification = Notification.Name("SpotifyLibraryContentDidPreload")

    // MARK: - Account State

    /// The currently linked Spotify account, if any
    private(set) var account: SpotifyAccount? {
        didSet {
            NotificationCenter.default.post(name: Self.accountDidChangeNotification, object: self)
        }
    }

    /// Client for the linked account
    private(set) var serverClient: SpotifyServerClient?

    // MARK: - Connection State

    enum ConnectionState {
        case disconnected
        case connecting
        case connected
        case error(Error)
    }

    private(set) var connectionState: ConnectionState = .disconnected {
        didSet {
            NotificationCenter.default.post(name: Self.connectionStateDidChangeNotification, object: self)
        }
    }

    /// Task for the initial background connect — awaitable by CLI mode
    private(set) var serverConnectTask: Task<Void, Never>?

    // MARK: - Cached Library Content

    private(set) var cachedPlaylists: [SpotifyPlaylist] = []
    private(set) var cachedSavedTracks: [SpotifyTrack] = []
    private(set) var cachedFollowedArtists: [SpotifyArtist] = []

    /// Whether library content has been preloaded
    private(set) var isContentPreloaded: Bool = false

    /// Loading state for preload
    private(set) var isPreloading: Bool = false

    /// Whether credentials are stored in the keychain (account may still be
    /// connecting in the background at launch).
    var hasStoredCredentials: Bool {
        account != nil || KeychainHelper.shared.getSpotifyAccount() != nil
    }

    // MARK: - Initialization

    private init() {
        loadSavedAccount()
    }

    // MARK: - Account Persistence

    private func loadSavedAccount() {
        guard let credentials = KeychainHelper.shared.getSpotifyAccount() else {
            NSLog("SpotifyManager: No saved Spotify account")
            return
        }

        NSLog("SpotifyManager: Loaded saved account %@", credentials.displayName)
        serverConnectTask = Task {
            await connectInBackground(with: credentials)
        }
    }

    private func connectInBackground(with credentials: SpotifyAccountCredentials) async {
        connectionState = .connecting
        let client = makeClient(credentials: credentials)

        do {
            let account = try await client.getCurrentUser()
            self.serverClient = client
            self.account = account
            connectionState = .connected
            NSLog("SpotifyManager: Connected as %@", account.displayName)
            await preloadLibraryContent()
        } catch {
            NSLog("SpotifyManager: Background connect failed: %@", error.localizedDescription)
            connectionState = .error(error)
        }
    }

    private func makeClient(credentials: SpotifyAccountCredentials) -> SpotifyServerClient {
        let client = SpotifyServerClient(credentials: credentials)
        client.onCredentialsUpdated = { updated in
            _ = KeychainHelper.shared.setSpotifyAccount(updated)
        }
        return client
    }

    // MARK: - Login / Logout

    /// Perform the interactive OAuth PKCE login. Opens the user's default
    /// browser; requires a Client ID from a Spotify Developer Dashboard app
    /// with redirect URI `http://127.0.0.1:8917/callback` registered.
    @discardableResult
    func login(clientId: String) async throws -> SpotifyAccount {
        connectionState = .connecting
        do {
            let credentials = try await SpotifyServerClient.authenticate(clientId: clientId)
            _ = KeychainHelper.shared.setSpotifyAccount(credentials)

            let client = makeClient(credentials: credentials)
            let account = try await client.getCurrentUser()

            self.serverClient = client
            self.account = account
            connectionState = .connected
            NSLog("SpotifyManager: Logged in as %@", account.displayName)

            Task { await preloadLibraryContent() }
            return account
        } catch {
            connectionState = .error(error)
            throw error
        }
    }

    /// Log out and remove stored credentials
    func logout() {
        KeychainHelper.shared.clearSpotifyCredentials()
        serverClient = nil
        account = nil
        clearCachedContent()
        connectionState = .disconnected
        NSLog("SpotifyManager: Logged out")
    }

    // MARK: - Library Content

    /// Preload playlists, saved tracks and followed artists
    func preloadLibraryContent() async {
        guard let client = serverClient, !isPreloading else { return }
        isPreloading = true
        defer { isPreloading = false }

        do {
            async let playlists = client.getPlaylists()
            async let savedTracks = client.getSavedTracks()
            async let followedArtists = client.getFollowedArtists()

            cachedPlaylists = try await playlists
            cachedSavedTracks = try await savedTracks
            cachedFollowedArtists = try await followedArtists
            isContentPreloaded = true

            NSLog("SpotifyManager: Preloaded %d playlists, %d saved tracks, %d artists",
                  cachedPlaylists.count, cachedSavedTracks.count, cachedFollowedArtists.count)
            NotificationCenter.default.post(name: Self.libraryContentDidPreloadNotification, object: self)
        } catch {
            NSLog("SpotifyManager: Preload failed: %@", error.localizedDescription)
        }
    }

    func clearCachedContent() {
        cachedPlaylists = []
        cachedSavedTracks = []
        cachedFollowedArtists = []
        isContentPreloaded = false
    }

    // MARK: - Fetching

    /// Fetch the user's playlists (fresh from the API)
    func fetchPlaylists() async throws -> [SpotifyPlaylist] {
        guard let client = serverClient else { throw SpotifyError.notAuthenticated }
        let playlists = try await client.getPlaylists()
        cachedPlaylists = playlists
        return playlists
    }

    /// Fetch all tracks in a playlist
    func fetchPlaylistTracks(playlistId: String) async throws -> [SpotifyTrack] {
        guard let client = serverClient else { throw SpotifyError.notAuthenticated }
        return try await client.getPlaylistTracks(playlistId: playlistId)
    }

    /// Fetch the user's saved ("Liked Songs") tracks (fresh from the API)
    func fetchSavedTracks() async throws -> [SpotifyTrack] {
        guard let client = serverClient else { throw SpotifyError.notAuthenticated }
        let tracks = try await client.getSavedTracks()
        cachedSavedTracks = tracks
        return tracks
    }

    /// Fetch the user's followed artists (fresh from the API)
    func fetchFollowedArtists() async throws -> [SpotifyArtist] {
        guard let client = serverClient else { throw SpotifyError.notAuthenticated }
        let artists = try await client.getFollowedArtists()
        cachedFollowedArtists = artists
        return artists
    }

    /// Search the Spotify catalog
    func search(query: String) async throws -> SpotifySearchResponseDTO {
        guard let client = serverClient else { throw SpotifyError.notAuthenticated }
        return try await client.search(query: query)
    }

    // MARK: - Playback (Not Implemented)

    /// Placeholder — Spotify audio playback requires a librespot-based helper
    /// process which is not implemented yet.
    func streamURL(for track: SpotifyTrack) async throws -> URL {
        guard let client = serverClient else { throw SpotifyError.notAuthenticated }
        return try await client.getStreamURL(trackId: track.id)
    }
}

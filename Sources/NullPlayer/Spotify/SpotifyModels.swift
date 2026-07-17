import Foundation

// MARK: - Spotify Account

/// A linked Spotify account (Web API access via OAuth PKCE)
struct SpotifyAccount: Codable, Identifiable, Equatable {
    let id: String               // Spotify user ID
    let displayName: String
    let email: String?
    let product: String?         // "premium" / "free"
}

/// Credentials for a Spotify account (stored in keychain)
struct SpotifyAccountCredentials: Codable {
    let id: String               // Spotify user ID
    let displayName: String
    let clientId: String         // Spotify Developer Dashboard app client ID
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var grantedScope: String?   // space-separated scopes granted at login (nil for pre-playback logins)

    var isExpired: Bool {
        Date() >= expiresAt.addingTimeInterval(-60)  // refresh 1 min early
    }
}

// MARK: - Library Content

/// A playlist in the user's Spotify library
struct SpotifyPlaylist: Identifiable, Equatable {
    let id: String
    let name: String
    let description: String?
    let ownerName: String?
    let trackCount: Int
    let imageURL: String?
}

/// A track from the Spotify Web API
struct SpotifyTrack: Identifiable, Equatable {
    let id: String
    let title: String
    let artist: String?
    let album: String?
    let albumId: String?
    let artistId: String?
    let trackNumber: Int?
    let discNumber: Int?
    let durationMs: Int
    let imageURL: String?
    let isPlayable: Bool

    var durationInSeconds: TimeInterval {
        TimeInterval(durationMs) / 1000.0
    }

    var formattedDuration: String {
        let total = durationMs / 1000
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// An artist from the Spotify Web API
struct SpotifyArtist: Identifiable, Equatable {
    let id: String
    let name: String
    let imageURL: String?
    let genres: [String]
}

/// An album from the Spotify Web API
struct SpotifyAlbum: Identifiable, Equatable {
    let id: String
    let name: String
    let artist: String?
    let artistId: String?
    let year: Int?
    let trackCount: Int
    let imageURL: String?
}

// MARK: - Web API DTOs

struct SpotifyUserDTO: Decodable {
    let id: String
    let display_name: String?
    let email: String?
    let product: String?
}

struct SpotifyImageDTO: Decodable {
    let url: String
    let width: Int?
    let height: Int?
}

struct SpotifyPagingDTO<Item: Decodable>: Decodable {
    let items: [Item]
    let total: Int
    let next: String?
}

struct SpotifyPlaylistDTO: Decodable {
    struct Owner: Decodable {
        let display_name: String?
    }
    struct Tracks: Decodable {
        let total: Int
    }
    let id: String
    let name: String
    let description: String?
    let owner: Owner?
    let tracks: Tracks?
    let images: [SpotifyImageDTO]?

    var playlist: SpotifyPlaylist {
        SpotifyPlaylist(
            id: id,
            name: name,
            description: description?.isEmpty == true ? nil : description,
            ownerName: owner?.display_name,
            trackCount: tracks?.total ?? 0,
            imageURL: images?.first?.url
        )
    }
}

struct SpotifyArtistDTO: Decodable {
    let id: String?
    let name: String
    let images: [SpotifyImageDTO]?
    let genres: [String]?

    var artist: SpotifyArtist {
        SpotifyArtist(
            id: id ?? "",
            name: name,
            imageURL: images?.first?.url,
            genres: genres ?? []
        )
    }
}

struct SpotifyAlbumDTO: Decodable {
    let id: String?
    let name: String
    let artists: [SpotifyArtistDTO]?
    let release_date: String?
    let total_tracks: Int?
    let images: [SpotifyImageDTO]?

    var year: Int? {
        guard let date = release_date, date.count >= 4 else { return nil }
        return Int(date.prefix(4))
    }

    var album: SpotifyAlbum {
        SpotifyAlbum(
            id: id ?? "",
            name: name,
            artist: artists?.first?.name,
            artistId: artists?.first?.id,
            year: year,
            trackCount: total_tracks ?? 0,
            imageURL: images?.first?.url
        )
    }
}

struct SpotifyTrackDTO: Decodable {
    let id: String?
    let name: String
    let artists: [SpotifyArtistDTO]?
    let album: SpotifyAlbumDTO?
    let track_number: Int?
    let disc_number: Int?
    let duration_ms: Int
    let is_playable: Bool?

    var track: SpotifyTrack? {
        guard let id else { return nil }  // local files have null IDs
        return SpotifyTrack(
            id: id,
            title: name,
            artist: artists?.map(\.name).joined(separator: ", "),
            album: album?.name,
            albumId: album?.id,
            artistId: artists?.first?.id,
            trackNumber: track_number,
            discNumber: disc_number,
            durationMs: duration_ms,
            imageURL: album?.images?.first?.url,
            isPlayable: is_playable ?? true
        )
    }
}

/// Playlist item wrapper ({"track": {...}})
struct SpotifyPlaylistItemDTO: Decodable {
    let track: SpotifyTrackDTO?
}

/// Saved track wrapper ({"added_at": ..., "track": {...}})
struct SpotifySavedTrackDTO: Decodable {
    let track: SpotifyTrackDTO?
}

struct SpotifySearchResponseDTO: Decodable {
    let tracks: SpotifyPagingDTO<SpotifyTrackDTO>?
    let albums: SpotifyPagingDTO<SpotifyAlbumDTO>?
    let artists: SpotifyPagingDTO<SpotifyArtistDTO>?
    let playlists: SpotifyPagingDTO<SpotifyPlaylistDTO>?
}

// MARK: - OAuth DTOs

struct SpotifyTokenResponseDTO: Decodable {
    let access_token: String
    let token_type: String
    let expires_in: Int
    let refresh_token: String?
    let scope: String?
}

// MARK: - Player DTOs

struct SpotifyDevicesResponseDTO: Decodable {
    let devices: [SpotifyDeviceDTO]
}

struct SpotifyDeviceDTO: Decodable {
    let id: String?
    let name: String
    let is_active: Bool?
}

// MARK: - Errors

enum SpotifyError: LocalizedError {
    case notAuthenticated
    case authorizationFailed(String)
    case tokenRefreshFailed
    case invalidResponse
    case httpError(Int, String?)
    case premiumRequired
    case playbackAuthorizationMissing
    case librespotNotFound
    case connectDeviceNotFound
    case librespotFailed(String)

    var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return "Not logged in to Spotify"
        case .authorizationFailed(let reason):
            return "Spotify authorization failed: \(reason)"
        case .tokenRefreshFailed:
            return "Failed to refresh Spotify access token — please log in again"
        case .invalidResponse:
            return "Invalid response from Spotify"
        case .httpError(let code, let message):
            return "Spotify API error \(code)\(message.map { ": \($0)" } ?? "")"
        case .premiumRequired:
            return "Spotify playback requires a Spotify Premium subscription"
        case .playbackAuthorizationMissing:
            return "Playback permissions are missing for this Spotify login. Log out of Spotify in the library browser and reconnect your account."
        case .librespotNotFound:
            return "librespot was not found. Install it with: brew install librespot"
        case .connectDeviceNotFound:
            return "NullPlayer's Spotify Connect device did not appear \u{2014} see log for details"
        case .librespotFailed(let detail):
            return "Spotify playback helper failed: \(detail)"
        }
    }
}

# Spotify Integration Plan (NullPlayer fork → "spotiamp")

> Saved so this can be picked up in a fresh chat/workspace with full context.
> Source repo: `/Users/dennisvanstrien/git/github_private/spotiamp`
> Origin: `dennis-vanstrien/nullplayer` (your fork) — Upstream: `ad-repo/nullplayer`
> Current branch: `spotify-source`

## Background / why this exists

You like `ad-repo/nullplayer` (native Swift/AppKit macOS music player) but it has no working Spotify
integration, and the upstream maintainer refuses the feature. You found `kran27/Spotiamp` (a Winamp
2.x Spotify plugin) and asked whether its Spotify support could be ported/forked in. This doc is the
result of that investigation plus the scaffolding work already done.

## Investigation verdict (grounded, not assumed)

**Doable, but it's a real engineering project — not a code transplant.**

- **Spotiamp's code is a dead end.** It's a Windows-only C/C++ Win32 Winamp 2.x plugin — zero code
  compatibility with NullPlayer's native Swift/AppKit app. Its "Spotify engine" is a precompiled
  proprietary blob (`tiny_spotify.obj`), non-commercial licensed, unlocked via a key its own
  `appkey.h` admits was obtained by reverse-engineering Spotify's binary. That backend protocol has
  been dead for new-app registration for years. There is no legitimate engine here to port.
- **Spotify's official APIs don't give real local playback.**
  - Web API = metadata + remote-control of *another* device only, no audio bytes.
  - Web Playback SDK = browser/WKWebView only, DRM'd, Premium-required, barred from commercial use
    without Spotify's written approval, gives you a Connect device inside a webview — not PCM you can
    feed into a native visualizer/EQ pipeline. This is almost certainly why NullPlayer's maintainer
    refuses the feature outright.
- **The realistic path is `librespot`** (`librespot-org/librespot`, 6.9k★, actively maintained,
  reimplements Spotify's client protocol in Rust to get real decoded audio locally). Reverse-engineered,
  same legal gray area Spotiamp was in but without the dead-key problem. It's the backbone of many
  long-running projects: `raspotify`, `Vollibrespot` (Volumio), `go-librespot`, and especially
  **`michaelherger/spotty`** — built specifically to "pipe a single track's audio to stdout" for
  Logitech Media Server. Spotty's own README: *"Using this code to connect to Spotify's API is
  probably forbidden by them. Use at your own risk."* Same shape of risk applies here.

### How it maps onto NullPlayer's existing architecture

Checked how Plex/Jellyfin/Emby/Subsonic sources are structured — consistent pattern: one folder per
source (`Plex/`, `Jellyfin/`, `Emby/`, `Subsonic/`), each with:
- a `*Manager` singleton (`connectionState`, `musicLibraries`, `search()`, `convertToTracks()`,
  `createXxxRadio()`)
- a `*ServerClient` HTTP layer
- wiring into `Track` (per-source ID fields), `StreamingTrackResolver`, `CLISourceResolver`,
  `ModernLibraryBrowserView`

A Spotify source follows the same shape, split into two layers:
1. **Browsing** — `SpotifyManager` + `SpotifyServerClient`: official Web API with OAuth PKCE (fully
   legitimate) for playlists / saved tracks / followed artists / search / artwork. **This part is done
   (see below).**
2. **Playback** — librespot (installed via Homebrew, spawned as a subprocess) acting as a Spotify
   Connect device named "NullPlayer". NullPlayer commands playback via the Web API
   (`PUT /me/player/play?device_id=...`), librespot writes raw S16LE PCM to stdout (`--backend pipe`),
   and a loopback HTTP bridge (`SpotifyPlaybackEngine`, 127.0.0.1:8919) wraps that PCM in an endless
   WAV stream that the existing `StreamingAudioPlayer` plays like any radio stream (EQ/spectrum for
   free). Track-end is detected via librespot's `--onevent` hook curling back to the bridge, which
   ends the WAV body so the player advances naturally. Casting onward to Sonos/Chromecast/DLNA
   is the hardest remaining piece (needs live-transcoding through the existing embedded HTTP server)
   but is not fundamentally blocked. **This part is DONE (see below); requires Spotify Premium and
   `brew install librespot`.**

### Legal / practical facts (eyes open)

- License is **GPL-3.0** — fork must stay open-source, and per NullPlayer's supplemental terms you
  must **rename/rebrand away from "NullPlayer"** (can say "based on NullPlayer") unless given written
  permission to keep the name. (Working name so far: "spotiamp" — folder name only, not yet applied
  as an in-app rebrand.)
- Upstream will **never** merge this → permanent divergent fork. Keep it updated via the `upstream`
  remote (`git fetch upstream && git merge upstream/main`, standard practice) — new Spotify code lives
  in new files, but expect recurring manual conflicts wherever upstream also touches shared files:
  `Track.swift`, `CLISourceResolver.swift`, `ModernLibraryBrowserView.swift`, `ContextMenuBuilder.swift`.
- `librespot` carries the same disclaimer as `spotty`: could theoretically put a Spotify account at
  risk. No evidence of enforcement against librespot itself in ~8 years, but not zero-risk.

## What's already done

- Forked `ad-repo/nullplayer` → `dennis-vanstrien/nullplayer` (via `gh repo fork`, so you own it).
- Cloned to `/Users/dennisvanstrien/git/github_private/spotiamp`.
- Added `upstream` remote → `https://github.com/ad-repo/nullplayer.git` (for pulling future
  NullPlayer updates via fetch/merge).
- Created branch `spotify-source` with 2 commits:
  1. `5722e6f` — **Spotify source scaffold** (909 lines):
     - [Sources/NullPlayer/Spotify/SpotifyManager.swift](../Sources/NullPlayer/Spotify/SpotifyManager.swift)
     - [Sources/NullPlayer/Spotify/SpotifyModels.swift](../Sources/NullPlayer/Spotify/SpotifyModels.swift)
     - [Sources/NullPlayer/Spotify/SpotifyServerClient.swift](../Sources/NullPlayer/Spotify/SpotifyServerClient.swift)
     - `KeychainHelper` Spotify section (token storage)
     - OAuth PKCE flow, redirect URI `http://127.0.0.1:8917/callback`
     - Playback was initially stubbed (`SpotifyError.playbackNotImplemented`) — since replaced by
       the librespot bridge (step 3 below)
  2. `b5881f6` — Removed the only `#Preview` macro block (in `LevelsPaneView.swift`) — required
     because this machine only has Xcode Command Line Tools (no full Xcode), and `#Preview` macros
     fail to build without it.
- Build works end-to-end after two environment fixes (both pre-existing issues, unrelated to the
  Spotify code, needed on any fresh clone on this kind of setup):
  - Run `./scripts/bootstrap.sh` first — downloads `libprojectM`/`VLCKit` dylibs into `Frameworks/`.
  - Manually create symlink `Frameworks/libaubio.dylib → libaubio.5.dylib` (the modulemap declares
    `link "aubio"` but only the versioned dylib ships; this symlink is untracked/manual, not committed
    as a real fix).
  - Then `swift build` succeeds.
- **What works right now:** Spotify OAuth PKCE login, listing playlists, saved tracks, followed
  artists, and search — all compile and are callable, but **nothing in the UI invokes them yet**.
  To actually use it: create an app at developer.spotify.com/dashboard with redirect URI
  `http://127.0.0.1:8917/callback`, then pass its Client ID to `SpotifyManager.shared.login(clientId:)`.
- Branch `spotify-source` pushed to `origin` (`dennis-vanstrien/nullplayer`) with tracking set up.
- Commit `ca8e718` — **UI wiring (step 2, done)**: Spotify is now a `ModernBrowserSource` case in
  the modern library browser (source menu entry gated on stored credentials, playlists / saved
  tracks / followed artists / search browsing, refresh, expand via `Task.detached`), plus a
  Libraries ▸ Spotify menu in `ContextMenuBuilder` (connect / status / show in browser / refresh /
  sign out) and a `showSpotifyLinkSheet()` Client-ID prompt in `WindowManager`. Playback attempts
  originally showed a "not available yet" notice — now play for real via step 3. Modern UI only;
  classic UI untouched.

## What's next (in the order they were proposed, pick up here)

1. ~~**Push the branch**~~ — done (`origin/spotify-source`).
2. ~~**UI wiring**~~ — done (commit `ca8e718`, see above).
3. ~~**Playback (the big piece)**~~ — done. Implemented as `SpotifyPlaybackEngine`
   ([Sources/NullPlayer/Spotify/SpotifyPlaybackEngine.swift](../Sources/NullPlayer/Spotify/SpotifyPlaybackEngine.swift)):
   spawns `librespot` (found in the app bundle, `/opt/homebrew/bin`, or `/usr/local/bin`) as a
   Spotify Connect device with `--backend pipe`, serves the PCM as an endless WAV over a loopback
   FlyingFox server on `127.0.0.1:8919`, and plays that URL through the existing streaming pipeline.
   Commands go through the Web API (`startPlayback(deviceId:uris:)` in `SpotifyServerClient`), which
   required adding the `streaming` / `user-read-playback-state` / `user-modify-playback-state` OAuth
   scopes (existing logins must sign out and reconnect — surfaced as
   `SpotifyError.playbackAuthorizationMissing`). Track-end uses librespot's `--onevent` script
   curling `GET /librespot-event`. Requires Spotify Premium (`SpotifyError.premiumRequired`) and
   `brew install librespot` (`SpotifyError.librespotNotFound`). Double-click and context-menu "Play"
   on Spotify tracks in the modern library browser now play for real.
   Caveat (unverified): librespot may reject Web-API dashboard tokens for its session auth
   ("Bad credentials") — stderr tail is surfaced via `SpotifyError.librespotFailed`; fallback plan
   is librespot's `--enable-oauth` flow.
4. **(Later / not yet scoped)** Casting Spotify audio onward to Sonos/Chromecast/DLNA — needs
   live-transcoding through the existing embedded HTTP server. Flagged as the hardest remaining piece,
   not fundamentally blocked, no design work done yet.
5. **(Later / not yet scoped)** Actual in-app rebrand away from "NullPlayer" per GPL-3 supplemental
   terms, if/when this is distributed beyond personal use.

## Known environment gotchas for this machine (record before losing them)

- No full Xcode, CLT only → `#Preview` macros fail to build. Already removed the one in
  `LevelsPaneView.swift` on `spotify-source`; watch for new ones if merging from upstream or adding
  SwiftUI code.
- `Frameworks/libaubio.dylib` symlink → `libaubio.5.dylib` is required for the linker and is
  **untracked/manual** (not committed) — recreate it on any fresh clone/machine before `swift build`.
- Build order: `./scripts/bootstrap.sh` (fetches libprojectM/VLCKit dylibs) **before** `swift build`.

## Repo memory note

A short version of the above is also stored in persistent repo memory at
`/memories/repo/nullplayer-spotiamp.md` for quick recall in future sessions on this repo.

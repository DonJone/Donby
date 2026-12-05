# Donby Privacy Policy

Last updated: December 5, 2026

Donby is a local-first macOS media player. We do not run a user database, collect analytics, or sell personal data.

## 1. Data Stored Locally on Your Mac

All app data stays on your device under `~/Library/Application Support/Donby` and macOS app preferences:

- Media server configurations and encrypted credentials (`credentials.vault`, AES-256-GCM).
- Trakt OAuth tokens and optional custom app credentials (`trakt.vault`, AES-256-GCM).
- Local watch history, Trakt sync snapshots, subtitle preferences, artwork cache, and offline downloads.

## 2. Third-Party Services You Connect

Donby only communicates with external services that you explicitly configure or sign in to:

- **Your Media Servers (Emby / Jellyfin / IPTV)**: Direct connections between your Mac and the server addresses you add.
- **Trakt.tv (Optional)**:
  - During one-click sign-in, token refresh, or token revocation, Donby uses a stateless OAuth redirect proxy that does not store tokens, user profiles, or watch history in any database.
  - All playback scrobbling, watched-status updates, and history sync requests go directly from your Mac to `api.trakt.tv`.
  - Donby uses Trakt, but is not endorsed or certified by Trakt.
- **Metadata & Ratings Providers (Optional)**: Requests for movie/series metadata or ratings are sent directly from your Mac to the corresponding public APIs.

## 3. Data Deletion

- You can disconnect Trakt at any time in **Settings -> Trakt** to revoke your token and delete local Trakt sync caches.
- Deleting `~/Library/Application Support/Donby` removes all locally stored vaults and caches.

## 4. Contact

For privacy questions or requests, open an issue at https://github.com/DonJone/Donby/issues.

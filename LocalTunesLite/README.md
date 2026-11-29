# BB Music Lite (iOS 12)

A separate, lightweight app target for old iPads (iPad Air 1 on iOS 12.5). It does **not** touch the main app.

**Build:** GitHub → Actions → "Build IPA (iOS 12 Lite)" → Run workflow. The IPA is attached to the run as an artifact.
The first run builds Python for iOS 12 from BeeWare's sources (30-60 min, then cached). If that step fails the app is still
built, just without Python (local songs and playlists work, online songs don't).

## What it has
- Sign in / create account (BlackBerry ID), change name / password, sign out, delete account
- Playlist sync with the same server (same outbox logic as the main app; pulls when the app opens, the Playlists tab opens, or you pull to refresh)
- Listen Now (charts), Search, Albums, Artists, Library, Playlists (create, rename, delete, reorder, favorites, download all)
- Local files from the Files folder, downloaded songs (play offline)
- Basic crossfade (0-12 s, Settings), shuffle, repeat, queue, lock screen / Control Center controls

## What it leaves out on purpose
Automix, Rubber Band, lyrics (also on the lock screen), liquid glass, Live Activities, volume normalization,
YouTube sign-in (age-restricted songs won't play), realtime push sync, recents sync, AI playlists.

## Why it is separate
iOS 12 has no SwiftUI, Combine or async/await, so none of the main app's UI or model code can be lowered to iOS 12.
This target is plain UIKit + GCD. The sync engine is the main app's logic with `await` replaced by blocking calls on a worker thread.

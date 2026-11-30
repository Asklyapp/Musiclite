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
- Transitions (Settings > Playback): Off, Crossfade (0-12 s) or **Automix** (the older, stem-less C++ planner + Rubber Band from the main app: beat-matched transitions pre-rendered while a song plays; falls back to a plain crossfade if not ready in time; log in Files > BB Music Lite > automix-log.txt)
- Shuffle, repeat, queue, lock screen / Control Center controls
- Newer look: large titles, covers in carousels, floating mini player, blurred full-screen player

## What it leaves out on purpose
Lyrics (also on the lock screen), liquid glass, Live Activities, volume normalization,
YouTube sign-in (age-restricted songs won't play), realtime push sync, recents sync, AI playlists.

## Why it is separate
iOS 12 has no SwiftUI, Combine or async/await, so none of the main app's UI or model code can be lowered to iOS 12.
This target is plain UIKit + GCD. The sync engine is the main app's logic with `await` replaced by blocking calls on a worker thread.

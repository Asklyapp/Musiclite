# BB Music Lite (iOS 12)

Standalone repository for the lightweight BlackBerry Music build for old iPads (iOS 12+).

1. Create a GitHub repo and push this folder's contents to `main`.
2. Actions → "Build IPA (iOS 12 Lite)" → Run workflow → download `BlackBerryMusicLite-ipa`.
3. Sign/install with Scarlet or SideStore.

The first run builds Python for iOS 12 (30-60 min, then cached). Without it the app still builds, but online songs won't play.
`backend_full.sql` is the Supabase setup shared with the main app (run once; config is in `LocalTunesLite/Sources/Backend.swift`).

See `LocalTunesLite/README.md` for features (crossfade + Automix, sync, newer look).

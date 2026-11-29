"""
Runs inside the app (embedded CPython). Swift calls resolve(json) / warmup(json) and gets a JSON string back.

resolve: finds the YouTube video for a song (artist + title + duration from Deezer) and returns a direct
audio stream URL. It never downloads anything itself; the app downloads the URL with URLSession.
"""
import json
import re
import time
import traceback
from urllib.parse import urlparse, parse_qs

# Tried in this order. Clients that need no JavaScript runtime come first (iOS cannot run yt-dlp's JS solver).
CLIENT_SETS = (["android_vr", "ios", "web_safari"], None)  # None = yt-dlp defaults

BAD_WORDS = ("live", "cover", "karaoke", "remix", "reaction", "slowed", "reverb", "sped up",
             "nightcore", "8d", "tutorial", "mashup", "full album", "instrumental", "acoustic")

_yt = None


def _ytdlp():
    global _yt
    if _yt is None:
        import yt_dlp
        _yt = yt_dlp
        try:
            import ios_jsc_provider      # JavaScript solver for YouTube's challenges (JavaScriptCore); registers itself with yt-dlp
        except Exception:
            pass
    return _yt


def _jsc_status():
    try:
        import ios_jsc_provider
        return ios_jsc_provider.STATUS
    except Exception as exc:
        return "ios_jsc_provider not importable: %s: %s" % (type(exc).__name__, exc)


def _jsc_stats():
    try:
        import ios_jsc_provider
        runs = ios_jsc_provider.RUNS
        return "JavaScript solver: %d runs, %.1fs total" % (len(runs), sum(runs))
    except Exception:
        return "JavaScript solver: ?"


def warmup(arg_json=""):
    """Imports yt-dlp ahead of time (takes a few seconds on a phone), including the YouTube extractor,
    so the first song does not pay for it. Then it looks at one well-known video (no download) so yt-dlp's player-script
    and JavaScript-solver caches are filled before the user taps a song; a song's own lookup then skips that work."""
    yt = _ytdlp()
    try:
        from yt_dlp.extractor import youtube as _y  # noqa: F401
        from yt_dlp.downloader import http as _h    # noqa: F401
        with yt.YoutubeDL({"quiet": True, "no_warnings": True}):
            pass
    except Exception:
        pass
    try:
        a = json.loads(arg_json) if arg_json else {}
    except Exception:
        a = {}
    global _cache_dir
    if a.get("cache_dir"):
        _cache_dir = a["cache_dir"]
    if a.get("prime"):
        try:
            t0 = time.time()
            opts = {"quiet": True, "no_warnings": True, "skip_download": True, "noplaylist": True, "socket_timeout": 15,
                    "ignore_no_formats_error": True, "format": "bestaudio[ext=m4a]/bestaudio", "extractor_retries": 0}
            if _cache_dir:
                opts["cachedir"] = _cache_dir
            cookies = a.get("cookies") or ""
            import os
            if cookies and os.path.exists(cookies):
                opts["cookiefile"] = cookies
            with yt.YoutubeDL(opts) as ydl:
                ydl.extract_info("https://www.youtube.com/watch?v=" + _PRIME_VIDEO, download=False)
            return json.dumps({"ok": True, "primed": "%.1fs" % (time.time() - t0)})
        except Exception as exc:
            return json.dumps({"ok": True, "primed": "failed: %s" % str(exc)[:120]})
    return json.dumps({"ok": True})


_cache_dir = ""
_PRIME_VIDEO = "jNQXAC9IVRw"      # a short, old, never-restricted video; only looked at (nothing is downloaded)


def _norm(s):
    return re.sub(r"[^a-z0-9 ]+", " ", (s or "").lower())


# YouTube's wording when a video is age-restricted ("Sign in to confirm your age. This video may be inappropriate for
# some users."). Only a signed-in account that is 18+ can play those, and only with clients that accept cookies.
_AGE_RE = re.compile(r"confirm your age|age[- ]restrict|inappropriate for some users|verify your age|age verification", re.I)


def _is_age_error(msg):
    return bool(_AGE_RE.search(msg or ""))


def _pick_video(artist, title, duration):
    return _rank_videos(artist, title, duration)[0]


def _rank_videos(artist, title, duration, strict=False):
    """YouTube video ids for the song, best match first. strict=True drops results whose length is clearly
    different from the song's (used for the stand-in when the best match is age-restricted)."""
    yt = _ytdlp()
    opts = {"quiet": True, "no_warnings": True, "skip_download": True, "extract_flat": "in_playlist",
            "noplaylist": True, "socket_timeout": 15}
    with yt.YoutubeDL(opts) as ydl:
        info = ydl.extract_info("ytsearch10:%s %s" % (artist, title), download=False)
    entries = [e for e in (info or {}).get("entries", []) if e and e.get("id")]
    if not entries:
        raise RuntimeError("no YouTube results for %s - %s" % (artist, title))

    wanted = _norm(artist + " " + title)
    scored = []
    for e in entries:
        t = _norm(e.get("title"))
        ch = _norm(e.get("channel") or e.get("uploader"))
        score = 0.0
        d = e.get("duration")
        if duration and d:
            score += abs(float(d) - float(duration))
        else:
            score += 30
        for w in BAD_WORDS:
            if w in t and w not in wanted:
                score += 25
        if (e.get("channel") or e.get("uploader") or "").endswith("- Topic"):
            score -= 6          # auto-generated "Artist - Topic" channels carry the clean album audio
        elif _norm(artist).strip() and _norm(artist).strip() in ch:
            score -= 3
        if strict and duration and d and abs(float(d) - float(duration)) > 15:
            continue            # a different length is probably a different song / a live cut
        scored.append((score, e["id"]))
    scored.sort(key=lambda s: s[0])
    ids = [i for _, i in scored]
    if not ids:
        raise RuntimeError("no matching YouTube results for %s - %s" % (artist, title))
    return ids


# ---------------------------------------------------------------------------------------------------------------------------
# YouTube Music search. A song in YouTube Music is an ordinary YouTube video (usually the "Artist - Topic" audio upload), so the
# audio link is the same kind of link; what YouTube Music's own search adds is that it lists only real SONGS, with artist, album,
# length and the EXPLICIT badge, which the normal YouTube search does not give (yt-dlp's flat search has none of it).
# ---------------------------------------------------------------------------------------------------------------------------
ID_TAG = "m1:"      # saved with the video id: "this id was chosen by the YouTube Music picker". Ids without it are searched again.
_YTM_SONG_PARAMS = "EgWKAQIIAWoMEA4QChADEAQQCRAF"          # the "Songs" filter of music.youtube.com/search
_CLEAN_WORDS = ("clean", "radio edit", "radio version", "edited", "censored", "clean version")


def _split_id(vid):
    """'m1:abc' -> ('abc', True); 'abc' -> ('abc', False); '' -> ('', False)."""
    vid = vid or ""
    if vid.startswith(ID_TAG):
        return vid[len(ID_TAG):], True
    return vid, False


def _ytm_request(query, filtered):
    import urllib.request
    body = {"context": {"client": {"clientName": "WEB_REMIX", "hl": "en", "gl": "US",
                                   "clientVersion": "1." + time.strftime("%Y%m%d", time.gmtime()) + ".01.00"}},
            "query": query}
    if filtered:
        body["params"] = _YTM_SONG_PARAMS
    req = urllib.request.Request(
        "https://music.youtube.com/youtubei/v1/search?prettyPrint=false", data=json.dumps(body).encode("utf-8"),
        headers={"Content-Type": "application/json", "Origin": "https://music.youtube.com",
                 "Referer": "https://music.youtube.com/", "Accept-Language": "en-US,en;q=0.9",
                 "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) "
                               "Chrome/126.0.0.0 Safari/537.36"})
    with urllib.request.urlopen(req, timeout=12) as r:
        return json.loads(r.read().decode("utf-8"))


def _walk(o, key):
    if isinstance(o, dict):
        for k, v in o.items():
            if k == key:
                yield v
            else:
                yield from _walk(v, key)
    elif isinstance(o, list):
        for v in o:
            yield from _walk(v, key)


def _ytm_items(data):
    """Every song-like row of a YouTube Music search answer: id, title, artist, album, seconds, explicit, type."""
    out = []
    for r in _walk(data, "musicResponsiveListItemRenderer"):
        try:
            cols = r.get("flexColumns") or []

            def runs(i):
                col = (cols[i].get("musicResponsiveListItemFlexColumnRenderer") or {}) if len(cols) > i else {}
                return (col.get("text") or {}).get("runs") or []

            t = runs(0)
            title = t[0].get("text", "") if t else ""
            vid = (r.get("playlistItemData") or {}).get("videoId") or next(iter(_walk(r, "videoId")), None)
            if not vid or not title:
                continue
            parts, cur = [], ""
            for run in runs(1):
                if (run.get("text") or "").strip() == "•":
                    parts.append(cur.strip()); cur = ""
                else:
                    cur += run.get("text", "")
            parts.append(cur.strip())
            kind = None
            if parts and parts[0].lower() in ("song", "video", "single", "ep", "album", "playlist", "artist", "episode", "podcast"):
                kind = parts.pop(0).lower()
            seconds = None
            if parts and re.match(r"^\d+:\d{2}(:\d{2})?$", parts[-1]):
                nums = [int(x) for x in parts.pop().split(":")]
                seconds = sum(n * 60 ** i for i, n in enumerate(reversed(nums)))
            artist = parts[0] if parts else ""
            album = parts[1] if len(parts) > 1 else ""
            explicit = any(((b.get("musicInlineBadgeRenderer") or {}).get("icon") or {}).get("iconType") == "MUSIC_EXPLICIT_BADGE"
                           for b in (r.get("badges") or []))
            out.append({"id": vid, "title": title, "artist": artist, "album": album, "seconds": seconds,
                        "explicit": explicit, "kind": kind})
        except Exception:
            continue
    return out


def _core(s):
    """Title without (brackets) / feat. parts, for comparing."""
    s = re.sub(r"[\(\[].*?[\)\]]", " ", (s or "").lower())
    s = re.split(r"\b(?:feat|ft)\b", s)[0]
    return _norm(s).strip()


def _score_music(item, artist, title, album, duration, wants_clean):
    """Lower is better; None = not this song at all."""
    import difflib
    want_t, got_t = _core(title), _core(item["title"])
    ratio = difflib.SequenceMatcher(None, want_t, got_t).ratio() if want_t and got_t else 0
    if ratio < 0.62 and not (want_t and (want_t in got_t or got_t in want_t)):
        return None
    score = (1 - ratio) * 40
    a_want, a_got = _norm(artist).strip(), _norm(item["artist"]).strip()
    if not (a_want and (a_want in a_got or a_got.split(" ")[0] in a_want.split(" ") or any(w in a_got for w in a_want.split() if len(w) > 2))):
        score += 15                                       # a different artist (or YouTube spells the name differently)
    d = item["seconds"]
    score += min(abs(float(d) - float(duration)), 60) if (duration and d) else 10
    if album and item["album"] and _core(album) == _core(item["album"]):
        score -= 4
    # explicit first, unless the song's own metadata says it is the clean / radio version
    if wants_clean:
        score += 12 if item["explicit"] else 0
    else:
        score += -12 if item["explicit"] else 0
    t_norm = _norm(item["title"])
    for w in _CLEAN_WORDS:
        if w in t_norm and not wants_clean:
            score += 30                                    # a "(Clean)" / "(Radio Edit)" upload that was not asked for
    for w in BAD_WORDS:
        if w in t_norm and w not in _norm(title + " " + artist):
            score += 25
    return score


def _pick_music_video(artist, title, album, duration):
    """The best YouTube Music SONG for this track, or None when YouTube Music gives nothing usable (the caller then uses the
    normal YouTube search)."""
    wants_clean = any(w in _norm(title + " " + (album or "")) for w in _CLEAN_WORDS)
    query = "%s %s" % (artist, title)
    items = []
    try:
        items = [i for i in _ytm_items(_ytm_request(query, True)) if i["kind"] in (None, "song")]
    except Exception:
        items = []
    if not items:       # the Songs filter may have changed: ask without it and keep only rows that say "Song"
        try:
            items = [i for i in _ytm_items(_ytm_request(query, False)) if i["kind"] == "song"]
        except Exception:
            items = []
    best, best_score = None, 1e9
    for it in items:
        sc = _score_music(it, artist, title, album, duration, wants_clean)
        if sc is not None and sc < best_score:
            best, best_score = it, sc
    return best


def _extract(video_id):
    yt = _ytdlp()
    url = "https://www.youtube.com/watch?v=" + video_id
    last = None
    for clients in CLIENT_SETS:
        opts = {"quiet": True, "no_warnings": True, "skip_download": True, "noplaylist": True,
                "socket_timeout": 20, "ignore_no_formats_error": True, "format": "ba/b"}
        if clients:
            opts["extractor_args"] = {"youtube": {"player_client": clients}}
        try:
            with yt.YoutubeDL(opts) as ydl:
                info = ydl.extract_info(url, download=False)
            fmt = _best_format(info.get("formats") or [])
            if fmt:
                return info, fmt
            last = RuntimeError("no playable audio format (clients=%s)" % (clients,))
        except Exception as exc:  # try the next client set
            last = exc
    raise last or RuntimeError("extraction failed")


def _best_format(formats):
    """AVAudioFile on iOS reads m4a/mp4 (AAC), not webm/opus. Direct https only (no HLS/DASH fragments)."""
    def https(f):
        return f.get("url") and f.get("protocol") in ("https", "http")

    m4a = [f for f in formats if https(f) and f.get("ext") == "m4a" and f.get("vcodec") in (None, "none")]
    if m4a:
        return max(m4a, key=lambda f: f.get("abr") or f.get("tbr") or 0)
    mp4 = [f for f in formats if https(f) and f.get("ext") == "mp4" and f.get("acodec") not in (None, "none")]
    if mp4:
        return max(mp4, key=lambda f: f.get("abr") or f.get("tbr") or 0)
    return None


def resolve(args_json):
    try:
        a = json.loads(args_json)
        artist, title = a.get("artist", ""), a.get("title", "")
        duration = a.get("duration") or 0
        video_id = _split_id(a.get("video_id"))[0] or None

        if not video_id:
            video_id = _pick_video(artist, title, duration)
        try:
            info, fmt = _extract(video_id)
        except Exception:
            if not a.get("video_id"):
                raise
            # the remembered video may be gone: search again once
            video_id = _pick_video(artist, title, duration)
            info, fmt = _extract(video_id)

        url = fmt["url"]
        q = parse_qs(urlparse(url).query)
        expires = int(q["expire"][0]) if q.get("expire") else int(time.time()) + 4 * 3600
        headers = dict(info.get("http_headers") or {})
        headers.update(fmt.get("http_headers") or {})
        return json.dumps({"ok": True, "url": url, "ext": fmt.get("ext", "m4a"), "expires": expires,
                           "headers": headers, "video_id": video_id})
    except Exception as exc:
        tb = traceback.format_exc().strip().splitlines()[-3:]
        return json.dumps({"ok": False, "error": "%s: %s" % (type(exc).__name__, exc), "trace": tb})


def version(_arg=""):
    try:
        from yt_dlp.version import __version__
        _ytdlp()
        return json.dumps({"ok": True, "yt_dlp": "%s (%s)" % (__version__, _jsc_status())})
    except Exception as exc:
        return json.dumps({"ok": False, "error": "%s: %s" % (type(exc).__name__, exc)})


class _Cancelled(Exception):
    pass


class _Collect:
    """yt-dlp logger. Keeps its warnings (the one that explains a login problem, e.g. "account cookies are no longer valid" or
    "n challenge solving failed", is only printed as a warning), a timeline of what yt-dlp did and when (so the Automix log shows
    where the seconds of a song start go), and gives a background download a place to stop: yt-dlp talks to this logger before
    every network request, so a song the user chose does not have to wait for a background lookup to finish."""
    def __init__(self, cancel=None):
        self.warnings = []
        self.marks = []
        self.t0 = time.time()
        self.cancel = cancel

    def _mark(self, m):
        m = str(m).strip()
        if m.startswith(("[youtube", "[download] Destination", "[info]", "[jsc", "[debug")) and len(self.marks) < 30:
            self.marks.append("%.1fs %s" % (time.time() - self.t0, re.sub(r"^\[youtube[^\]]*\] [\w-]{6,}: ", "", m)[:70]))
        if self.cancel:
            self.cancel()

    def debug(self, m): self._mark(m)
    def info(self, m): self._mark(m)
    def warning(self, m):
        self.warnings.append(str(m).replace("WARNING: ", "").strip())
        self._mark(m)
    def error(self, m): pass

    def timeline(self):
        return " > ".join(self.marks)


def _fetch_once(args_json):
    """Finds the video (if needed) and downloads its audio to args['dest'] with yt-dlp's own downloader.
    yt-dlp sends exactly the headers / chunked requests YouTube expects, which a hand-made download did not (HTTP 403)."""
    import os
    try:
        a = json.loads(args_json)
        dest = a["dest"]
        artist, title = a.get("artist", ""), a.get("title", "")
        duration = a.get("duration") or 0
        low = bool(a.get("low"))
        flag = a.get("abort_flag") or ""
        abort_file = a.get("abort_file") or ""

        def check_cancel():
            # the user skipped this song: stop right away, whether it was a chosen song or a background one
            if abort_file and os.path.exists(abort_file):
                raise _Cancelled("cancelled: skipped by the user")
            # a background download (next song) gives way as soon as the user picks a song
            if low and flag and os.path.exists(flag):
                raise _Cancelled("cancelled: another song needs the downloader")

        def hook(_d):
            check_cancel()

        check_cancel()
        t_start = time.time()
        timings = []
        album = a.get("album", "")
        video_id, from_music = _split_id(a.get("video_id"))
        if video_id and from_music:
            note = "remembered"
        else:
            # ids saved by the old YouTube search are not trusted (they may be the clean version): ask YouTube Music again
            pick = _pick_music_video(artist, title, album, duration)
            if pick:
                video_id, from_music = pick["id"], True
                note = "YouTube Music: \"%s\" - %s%s, %s" % (pick["title"], pick["artist"], " [EXPLICIT]" if pick["explicit"] else "",
                                                          ("%ds" % pick["seconds"]) if pick["seconds"] else "?")
            elif video_id:
                note = "YouTube Music found nothing, using the remembered video"
            else:
                video_id = _pick_video(artist, title, duration)
                note = "YouTube Music found nothing, normal YouTube search"
        timings.append("search (%s) %.1fs" % (note, time.time() - t_start))
        check_cancel()
        yt = _ytdlp()

        # ONE method: yt-dlp's default clients, with the signed-in cookies when there are any (Settings -> YouTube sign-in).
        # The app asks for the sign-in only when YouTube itself says one is needed ("confirm you're not a bot", "confirm your age").
        cookies = a.get("cookies") or ""
        use_cookies = bool(cookies and os.path.exists(cookies))
        for p in (dest, dest + ".part"):
            if os.path.exists(p):
                os.remove(p)
        log = _Collect(check_cancel)
        opts = {"quiet": True, "logger": log, "noplaylist": True, "noprogress": True,
                "format": "bestaudio[ext=m4a]/bestaudio[acodec^=mp4a]/best[ext=mp4]",
                "outtmpl": {"default": dest}, "overwrites": True, "socket_timeout": 20, "retries": 3,
                "fragment_retries": 3, "http_chunk_size": 1048576,
                "extractor_retries": 1, "progress_hooks": [hook]}
        if use_cookies:
            opts["cookiefile"] = cookies
        if a.get("clients"):
            opts["extractor_args"] = {"youtube": {"player_client": a["clients"]}}
        cache_dir = a.get("cache_dir") or _cache_dir
        if cache_dir:
            opts["cachedir"] = cache_dir      # keeps yt-dlp's player-script / solver results between songs
        tag = "default clients, signed in" if use_cookies else "default clients, NOT signed in"
        t_run = time.time()
        try:
            with yt.YoutubeDL(opts) as ydl:
                info = ydl.extract_info("https://www.youtube.com/watch?v=" + video_id, download=True)
            took = time.time() - t_run
            if os.path.exists(dest) and os.path.getsize(dest) > 20000:
                try:        # which client / format YouTube served (for the log)
                    f = (info.get("requested_downloads") or [info])[0]
                    served = "format %s %s via %s" % (f.get("format_id"), f.get("protocol"), f.get("__yt_dlp_client") or "?")
                except Exception:
                    served = "format ?"
                timings.append("%s %.1fs ok (%s)" % (tag, took, served))
                timings.append("steps: " + log.timeline() + " | " + _jsc_stats())
                return json.dumps({"ok": True, "video_id": (ID_TAG + video_id) if from_music else video_id, "path": dest,
                                   "timings": " | ".join(timings)})
            timings.append("%s %.1fs empty" % (tag, took))
            why = "empty file"
        except Exception as exc:
            if isinstance(exc, _Cancelled) or "cancelled: another song" in str(exc) or "cancelled: skipped" in str(exc):
                for p in (dest, dest + ".part"):
                    if os.path.exists(p):
                        os.remove(p)
                return json.dumps({"ok": False, "error": str(exc) if "cancelled:" in str(exc) else "cancelled: another song needs the downloader"})
            timings.append("%s %.1fs failed" % (tag, time.time() - t_run))
            timings.append("steps: " + log.timeline() + " | " + _jsc_stats())
            why = str(exc).replace("ERROR: ", "")[:400]
        notes = [w for w in log.warnings if w][:3]
        if notes:
            why += " [warnings: " + " ; ".join(n[:200] for n in notes) + "]"
        return json.dumps({"ok": False, "error": "%s (%s) [js solver: %s]" % (why, tag, _jsc_status()),
                           "timings": " | ".join(timings), "age_restricted": _is_age_error(why)})
    except Exception as exc:
        return json.dumps({"ok": False, "error": "%s: %s" % (type(exc).__name__, exc)})


def fetch(args_json):
    """iOS 12 build: JavaScriptCore on iOS 12 is too old to run YouTube's challenge solver, so the clients that need no
    JavaScript go first; if they fail, yt-dlp's default clients are tried as before."""
    try:
        a = json.loads(args_json)
        first = dict(a, clients=["android_vr", "ios"])
        out = json.loads(_fetch_once(json.dumps(first)))
        if out.get("ok") or "cancelled" in str(out.get("error", "")):
            return json.dumps(out)
        second = json.loads(_fetch_once(json.dumps(a)))
        if not second.get("ok"):
            second["error"] = "%s  [first try: %s]" % (second.get("error", "?"), str(out.get("error", "?"))[:200])
        return json.dumps(second)
    except Exception as exc:
        return json.dumps({"ok": False, "error": "%s: %s" % (type(exc).__name__, exc)})

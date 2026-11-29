"""
Teaches yt-dlp to solve YouTube's JavaScript challenges with the iPhone's JavaScriptCore.

Without this, every YouTube client that sends the login cookies fails with "Signature solving failed / n challenge solving failed ...
Ensure you have a supported JavaScript runtime", and only images are offered (no audio). yt-dlp normally starts deno / node for this,
which an iOS app cannot do. yt-dlp's own solver scripts (package yt-dlp-ejs) are reused unchanged: yt-dlp builds the script, this class
only runs it (ios_js.eval is JavaScriptCore, see LocalTunes/Online/PyBridge.m) and gives the printed JSON back.

Imported by resolver.py. If anything here cannot be set up, STATUS says why (it is added to the app's error text) and yt-dlp carries on without it.
"""
STATUS = "not loaded"
RUNS = []          # seconds each JavaScript solver run took (read by resolver.py for the Automix log)

try:
    import ios_js                                                   # only exists inside the app
    from yt_dlp.extractor.youtube.jsc.provider import register_provider
    from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP

    @register_provider
    class IOSJavaScriptCoreJCP(EJSBaseJCP):                         # the name of a provider class must end with "JCP"
        PROVIDER_NAME = "ios-javascriptcore"
        PROVIDER_VERSION = "1"
        BUG_REPORT_LOCATION = "this app's developer"
        JS_RUNTIME_NAME = "javascriptcore"

        def is_available(self):
            return True

        def _run_js_runtime(self, stdin, /):
            import time
            t0 = time.time()
            try:
                return ios_js.eval(stdin)
            finally:
                RUNS.append(time.time() - t0)
                del RUNS[:-50]

    STATUS = "javascriptcore provider registered"
except Exception as _exc:                                           # noqa: BLE001
    STATUS = "javascriptcore provider NOT available: %s: %s" % (type(_exc).__name__, _exc)

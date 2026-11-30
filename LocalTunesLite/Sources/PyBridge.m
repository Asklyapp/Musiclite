#import "PyBridge.h"
#if __has_include(<Python/Python.h>)
#define HAS_PYTHON 1
#import <Python/Python.h>
#endif
#import <JavaScriptCore/JavaScriptCore.h>

#ifdef HAS_PYTHON
static BOOL gTried = NO;
static NSString *gStartError = nil;      // nil = started fine
static PyObject *gModule = NULL;

static NSString *ErrorJSON(NSString *msg) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:@{@"ok": @NO, @"error": msg ?: @"unknown"} options:0 error:nil];
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

// MARK: ios_js: runs JavaScript with the iPhone's own JavaScriptCore, for Python.
// YouTube hides the audio URLs behind a JavaScript puzzle (the "signature" and "n" challenges). yt-dlp solves it by running a script in a
// JavaScript runtime (deno / node / ...), which an iPhone app cannot start as a program. PythonApp/ios_jsc_provider.py gives yt-dlp this
// function instead: ios_js.eval(script) runs the script in a fresh JSContext and returns everything the script passed to console.log.
static PyObject *ios_js_eval(PyObject *self, PyObject *args) {
    const char *src = NULL;
    if (!PyArg_ParseTuple(args, "s", &src)) return NULL;
    NSString *script = [NSString stringWithUTF8String:src];
    __block NSMutableString *out = [NSMutableString string];
    __block NSString *failure = nil;
    Py_BEGIN_ALLOW_THREADS
    @autoreleasepool {
        JSContext *ctx = [[JSContext alloc] init];
        ctx.exceptionHandler = ^(JSContext *c, JSValue *e) { if (!failure) failure = [e toString] ?: @"JavaScript error"; };
        JSValue *console = [JSValue valueWithNewObjectInContext:ctx];
        console[@"log"] = ^(JSValue *v) { [out appendString:[v toString] ?: @""]; [out appendString:@"\n"]; };
        console[@"info"] = console[@"log"];
        console[@"warn"] = ^(JSValue *v) {};
        console[@"error"] = ^(JSValue *v) {};
        console[@"debug"] = ^(JSValue *v) {};
        ctx[@"console"] = console;
        [ctx evaluateScript:script];
    }
    Py_END_ALLOW_THREADS
    if (failure) { PyErr_SetString(PyExc_RuntimeError, [failure UTF8String]); return NULL; }
    return PyUnicode_FromString([out UTF8String] ?: "");
}

static PyMethodDef IOSJSMethods[] = {
    {"eval", ios_js_eval, METH_VARARGS, "Runs JavaScript in JavaScriptCore; returns what it printed with console.log."},
    {NULL, NULL, 0, NULL}
};
static struct PyModuleDef IOSJSModule = {PyModuleDef_HEAD_INIT, "ios_js", NULL, -1, IOSJSMethods, NULL, NULL, NULL, NULL};
static PyObject *PyInit_ios_js(void) { return PyModule_Create(&IOSJSModule); }

/// Text of the pending Python exception (and clears it).
static NSString *TakePyError(void) {
    PyObject *exc = PyErr_GetRaisedException();
    if (!exc) return @"unknown Python error";
    PyObject *s = PyObject_Str(exc);
    NSString *msg = s ? [NSString stringWithUTF8String:PyUnicode_AsUTF8(s) ?: "?"] : @"?";
    NSString *type = [NSString stringWithUTF8String:Py_TYPE(exc)->tp_name];
    Py_XDECREF(s);
    Py_XDECREF(exc);
    PyErr_Clear();
    return [NSString stringWithFormat:@"%@: %@", type, msg];
}

static NSString *PyQuote(NSString *s) {
    s = [s stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    s = [s stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    return [NSString stringWithFormat:@"'%@'", s];
}

/// Starts CPython once. Follows BeeWare's iOS testbed. Returns an error text, or nil.
static NSString *Start(void) {
    if (gTried) return gStartError;
    gTried = YES;

    NSString *res = [[NSBundle mainBundle] resourcePath];
    NSString *home = [res stringByAppendingPathComponent:@"python"];
    NSString *app = [res stringByAppendingPathComponent:@"app"];
    NSString *pkgs = [res stringByAppendingPathComponent:@"app_packages"];

    setenv("NO_COLOR", "1", 1);
    setenv("PYTHON_COLORS", "0", 1);
    // iOS has no system CA file for OpenSSL: use certifi's bundle.
    setenv("SSL_CERT_FILE", [[pkgs stringByAppendingPathComponent:@"certifi/cacert.pem"] UTF8String], 1);

    PyPreConfig pre;
    PyConfig cfg;
    PyPreConfig_InitIsolatedConfig(&pre);
    PyConfig_InitIsolatedConfig(&cfg);
    pre.utf8_mode = 1;
#if PY_VERSION_HEX >= 0x030D0000
    cfg.use_system_logger = 1;      // only exists in Python 3.13+
#endif
    cfg.buffered_stdio = 0;
    cfg.write_bytecode = 0;            // the app bundle is read-only
    cfg.install_signal_handlers = 0;   // not on the main thread

    PyImport_AppendInittab("ios_js", PyInit_ios_js);       // must happen before Python starts

    PyStatus st = Py_PreInitialize(&pre);
    if (PyStatus_Exception(st)) { gStartError = [NSString stringWithFormat:@"Python pre-init failed: %s", st.err_msg]; PyConfig_Clear(&cfg); return gStartError; }

    wchar_t *w = Py_DecodeLocale([home UTF8String], NULL);
    st = PyConfig_SetString(&cfg, &cfg.home, w);
    PyMem_RawFree(w);
    if (PyStatus_Exception(st)) { gStartError = [NSString stringWithFormat:@"Python home failed: %s", st.err_msg]; PyConfig_Clear(&cfg); return gStartError; }

    st = PyConfig_Read(&cfg);
    if (PyStatus_Exception(st)) { gStartError = [NSString stringWithFormat:@"Python config failed: %s", st.err_msg]; PyConfig_Clear(&cfg); return gStartError; }

    st = Py_InitializeFromConfig(&cfg);
    PyConfig_Clear(&cfg);
    if (PyStatus_Exception(st)) { gStartError = [NSString stringWithFormat:@"Python init failed: %s", st.err_msg]; return gStartError; }

    NSString *code = [NSString stringWithFormat:@"import sys, site\nsys.path.insert(0, %@)\nsite.addsitedir(%@)\n", PyQuote(app), PyQuote(pkgs)];
    if (PyRun_SimpleString([code UTF8String]) != 0) { gStartError = @"Could not set up Python paths"; return gStartError; }

    gModule = PyImport_ImportModule("resolver");
    if (!gModule) { gStartError = [@"Could not import resolver.py: " stringByAppendingString:TakePyError()]; return gStartError; }

    PyEval_SaveThread();   // release the GIL taken by init; every call below uses PyGILState_Ensure
    return nil;
}

NSString *PyBridgeCall(NSString *function, NSString *argument) {
    @synchronized (@"PyBridge") {
        NSString *startErr = Start();
        if (startErr) return ErrorJSON(startErr);

        NSString *result = nil;
        PyGILState_STATE g = PyGILState_Ensure();
        PyObject *fn = PyObject_GetAttrString(gModule, [function UTF8String]);
        if (!fn) {
            result = ErrorJSON(TakePyError());
        } else {
            PyObject *arg = PyUnicode_FromString([argument UTF8String]);
            PyObject *r = PyObject_CallFunctionObjArgs(fn, arg, NULL);
            if (r && PyUnicode_Check(r)) {
                const char *u = PyUnicode_AsUTF8(r);
                result = u ? [NSString stringWithUTF8String:u] : ErrorJSON(@"bad string from Python");
            } else {
                result = ErrorJSON(r ? @"resolver returned a non-string" : TakePyError());
            }
            Py_XDECREF(r);
            Py_XDECREF(arg);
            Py_DECREF(fn);
        }
        PyGILState_Release(g);
        return result ?: ErrorJSON(@"no result");
    }
}

#else
NSString *PyBridgeCall(NSString *function, NSString *argument) {
    return @"{\"ok\": false, \"error\": \"This build has no Python inside, so online songs cannot be found. Local songs still work.\"}";
}
#endif

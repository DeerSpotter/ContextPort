#include <Python/Python.h>
#import "Embedded.h"

// Called exclusively on the companion queue. Keep Python alive for the server thread.
NSDictionary<NSString *, NSString *> *CPInvoke(NSString *source, NSString *mode, NSString *value, NSString *grants) {
    NSString *script = [NSBundle.mainBundle pathForResource:@"runtime_tools" ofType:@"py"];
    if (!script) return @{@"error": @"Missing runtime_tools.py"};
    if (!Py_IsInitialized()) {
        PyConfig config;
        PyConfig_InitIsolatedConfig(&config);
        config.install_signal_handlers = 0;
        config.write_bytecode = 0;
        NSString *home = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"python"];
        PyStatus status = PyConfig_SetBytesString(&config, &config.home, home.fileSystemRepresentation);
        if (!PyStatus_Exception(status)) status = Py_InitializeFromConfig(&config);
        NSString *error = PyStatus_Exception(status) ?
            [NSString stringWithUTF8String:status.err_msg ?: "Python initialization failed"] : nil;
        PyConfig_Clear(&config);
        if (error) return @{@"error": error};
        PyEval_SaveThread();
    }
    PyGILState_STATE state = PyGILState_Ensure();
    PyObject *scope = Py_BuildValue("{s:s,s:s,s:s,s:s,s:s}", "script", script.UTF8String,
        "source", source.UTF8String, "mode", mode.UTF8String, "value", value.UTF8String,
        "grants", grants.UTF8String);
    PyObject *result = scope ? PyRun_String(
        "__import__('runpy').run_path(script)['invoke'](source, mode, value, grants)",
        Py_eval_input, scope, scope) : NULL;
    NSDictionary *answer = nil;
    if (result && PyDict_Check(result)) {
        for (NSString *key in @[@"error", @"ok"]) {
            PyObject *item = PyDict_GetItemString(result, key.UTF8String);
            const char *text = item ? PyUnicode_AsUTF8(item) : NULL;
            if (text) { answer = @{key: [NSString stringWithUTF8String:text]}; break; }
        }
    }
    if (!answer) {
        PyObject *exc = PyErr_GetRaisedException();
        PyObject *message = exc ? PyObject_Str(exc) : NULL;
        const char *detail = message ? PyUnicode_AsUTF8(message) : NULL;
        answer = @{@"error": [NSString stringWithUTF8String:detail ?: "Python invocation failed"]};
        Py_XDECREF(message);
        Py_XDECREF(exc);
        PyErr_Clear();
    }
    Py_XDECREF(result);
    Py_XDECREF(scope);
    PyGILState_Release(state);
    return answer;
}

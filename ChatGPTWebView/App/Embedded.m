#include <Python/Python.h>
#import "Embedded.h"

// Called exclusively on the companion queue. Keep Python alive for the server thread.
NSString *CPStart(NSString *script, NSString *token, NSString *grants) {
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
        if (error) return error;
        PyEval_SaveThread();
    }
    PyGILState_STATE state = PyGILState_Ensure();
    PyObject *scope = Py_BuildValue("{s:s,s:s,s:s}", "script", script.UTF8String,
                                    "token", token.UTF8String, "grants", grants.UTF8String);
    PyObject *result = scope ? PyRun_String(
        "import runpy\nrunpy.run_path(script)['start_embedded'](token, grants)",
        Py_file_input, scope, scope) : NULL;
    NSString *error = nil;
    if (!result) {
        PyObject *exc = PyErr_GetRaisedException();
        PyObject *message = exc ? PyObject_Str(exc) : NULL;
        const char *detail = message ? PyUnicode_AsUTF8(message) : NULL;
        error = [NSString stringWithUTF8String:detail ?: "Python companion startup failed"];
        Py_XDECREF(message);
        Py_XDECREF(exc);
    }
    Py_XDECREF(result);
    Py_XDECREF(scope);
    PyGILState_Release(state);
    return error;
}

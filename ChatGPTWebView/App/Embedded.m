#include <Python/Python.h>
#import "Embedded.h"

static PyObject *scopedOpen(PyObject *self, PyObject *args) {
    int root;
    const char *path;
    if (!PyArg_ParseTuple(args, "is", &root, &path)) return NULL;
    @autoreleasepool {
        NSString *name = [NSString stringWithUTF8String:path];
        if (!name) return PyErr_Format(PyExc_ValueError, "Invalid shared path");
        int fd = CPScopedOpen(root, name);
        if (fd < 0) return PyErr_SetFromErrno(PyExc_OSError);
        return PyLong_FromLong(fd);
    }
}
static PyMethodDef openMethod = {"scoped_open", scopedOpen, METH_VARARGS, NULL};

// Local-only progress from installed trusted tools. No network or chat action.
static PyObject *toolProgress(PyObject *self, PyObject *args) {
    const char *requestID, *message;
    if (!PyArg_ParseTuple(args, "ss", &requestID, &message)) return NULL;
    @autoreleasepool {
        NSString *identifier = [NSString stringWithUTF8String:requestID];
        NSString *label = [NSString stringWithUTF8String:message];
        if (!identifier || !label || identifier.length > 96 || [label lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 240)
            return PyErr_Format(PyExc_ValueError, "Invalid progress event");
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"ContextPortToolProgress"
                object:nil userInfo:@{@"requestID": identifier, @"message": label}];
        });
    }
    Py_RETURN_NONE;
}
static PyMethodDef progressMethod = {"tool_progress", toolProgress, METH_VARARGS, NULL};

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
    // Keep one Python callable (and its module globals) alive for the service lifetime.
    // Re-running runtime_tools.py for each call lost the previous server handle.
    static PyObject *invoke = NULL;
    if (!invoke) {
        PyObject *scope = Py_BuildValue("{s:s}", "script", script.UTF8String);
        PyObject *reader = PyCFunction_New(&openMethod, NULL);
        PyObject *progress = PyCFunction_New(&progressMethod, NULL);
        int ready = scope && reader && progress && PyDict_SetItemString(scope, "reader", reader) == 0 &&
            PyDict_SetItemString(scope, "progress", progress) == 0;
        Py_XDECREF(reader);
        Py_XDECREF(progress);
        PyObject *loaded = ready ? PyRun_String(
            "__import__('runpy').run_path(script, init_globals={'native_reader': reader, 'native_progress': progress})['invoke']",
            Py_eval_input, scope, scope) : NULL;
        if (loaded && PyCallable_Check(loaded)) {
            invoke = loaded;
        } else {
            Py_XDECREF(loaded);
            if (!PyErr_Occurred()) PyErr_SetString(PyExc_RuntimeError, "Missing runtime invoke callable");
        }
        Py_XDECREF(scope);
    }
    PyObject *result = invoke ? PyObject_CallFunction(invoke, "ssss",
        source.UTF8String, mode.UTF8String, value.UTF8String, grants.UTF8String) : NULL;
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
    PyGILState_Release(state);
    return answer;
}

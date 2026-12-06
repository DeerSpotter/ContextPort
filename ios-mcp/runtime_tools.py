"""Trusted, explicitly installed single-file extensions for ContextPort."""
import ast
import traceback


_service = None


def stop_service():
    global _service
    if _service is None:
        return
    server, thread = _service
    if thread.is_alive():
        server.shutdown()
        thread.join(timeout=6)
        if thread.is_alive():
            raise RuntimeError("Previous companion thread did not stop")
    server.server_close()
    _service = None


def invoke(source, mode, value, grants):
    global _service
    try:
        if mode in ("preview", "approve", "reject", "claim_device"):
            if _service is None:
                raise RuntimeError("Device service is offline")
            return {"ok": _service[0].review(mode, value, grants, source or None)}
        if mode in ("mount", "mount_device"):
            if _service is None:
                raise RuntimeError("Device service is offline")
            _service[0].mount(int(value), grants, native_reader if mode == "mount_device" else None)
            return {"ok": "Mounted"}
        if mode == "stop_service":
            stop_service()
            return {"ok": "Stopped"}
        tree = ast.parse(source, filename="<ContextPort tool>")
        entry = "start_embedded" if mode.endswith("service") else "main"
        if not any(isinstance(node, ast.FunctionDef) and node.name == entry
                   for node in tree.body):
            raise ValueError(f"Missing def {entry}")
        code = compile(tree, "<ContextPort tool>", "exec", dont_inherit=True)
        if mode.startswith("check_"):
            return {"ok": "Validated"}
        scope = {"__name__": "contextport_extension"}
        exec(code, scope)
        if mode == "service":
            stop_service()
            handle = scope[entry](value, grants)
            if not isinstance(handle, tuple) or len(handle) != 2:
                raise RuntimeError("Service extension must return (server, thread); quit the app before restarting a legacy extension")
            _service = handle
            return {"ok": "Started"}
        # An explicit second parameter named progress opts into the watcher
        # API. Legacy main(text) and other existing signatures are unchanged.
        import inspect
        import time
        parameters = list(inspect.signature(scope[entry]).parameters.values())
        watched = len(parameters) >= 2 and parameters[1].name == "progress" and parameters[1].kind in (
            inspect.Parameter.POSITIONAL_ONLY, inspect.Parameter.POSITIONAL_OR_KEYWORD)
        last_event = 0.0
        def progress(message):
            nonlocal last_event
            if not isinstance(message, str) or not message or len(message.encode()) > 240 or "\0" in message:
                raise ValueError("Progress must be nonempty text up to 240 bytes")
            now = time.monotonic()
            if mode == "run_watched" and now - last_event >= 0.25:
                callback = globals().get("native_progress")
                if callback is not None:
                    callback(grants, message)
                last_event = now
        result = scope[entry](value, progress) if watched else scope[entry](value)
        if not isinstance(result, str):
            raise TypeError("main(text) must return text")
        if len(result.encode()) > 65536 or "\0" in result:
            raise ValueError("Return up to 64 KB of text without NUL characters")
        return {"ok": result}
    except BaseException as exc:
        return {"error": "".join(traceback.format_exception_only(type(exc), exc))}

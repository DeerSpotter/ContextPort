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


def run_entry(entry, value, watched_mode, request_id):
    # An explicit second parameter named progress opts into the watcher
    # API. Legacy main(text) and other existing signatures are unchanged.
    import inspect
    import time
    parameters = list(inspect.signature(entry).parameters.values())
    watched = len(parameters) >= 2 and parameters[1].name == "progress" and parameters[1].kind in (
        inspect.Parameter.POSITIONAL_ONLY, inspect.Parameter.POSITIONAL_OR_KEYWORD)
    last_event = 0.0
    def progress(message):
        nonlocal last_event
        if not isinstance(message, str) or not message or len(message.encode()) > 240 or "\0" in message:
            raise ValueError("Progress must be nonempty text up to 240 bytes")
        now = time.monotonic()
        if watched_mode and now - last_event >= 0.25:
            callback = globals().get("native_progress")
            if callback is not None:
                callback(request_id, message)
            last_event = now
    result = entry(value, progress) if watched else entry(value)
    if not isinstance(result, str):
        raise TypeError("main(text) must return text")
    if len(result.encode()) > 65536 or "\0" in result:
        raise ValueError("Return up to 64 KB of text without NUL characters")
    return result


def run_package(source, value, args):
    """Load an explicitly trusted package into a private import namespace."""
    import importlib.util
    import json
    import pathlib
    import re
    import sys
    import tempfile
    import uuid

    config = json.loads(args)
    modules = config["modules"]
    request_id = config["request_id"]
    if not isinstance(modules, dict) or len(modules) > 16:
        raise ValueError("Invalid module bundle")
    name = "_contextport_extension_" + uuid.uuid4().hex
    with tempfile.TemporaryDirectory(prefix="contextport-extension-") as root:
        folder = pathlib.Path(root)
        for module, code in modules.items():
            if not re.fullmatch(r"[A-Za-z][A-Za-z0-9_]{0,63}", module) or module in ("main", "__init__"):
                raise ValueError("Invalid dependency module name")
            if not isinstance(code, str) or len(code.encode()) > 131072:
                raise ValueError("Invalid module source")
            compile(code, module + ".py", "exec", dont_inherit=True)
            (folder / (module + ".py")).write_text(code, encoding="utf-8")
        entry_path = folder / "__init__.py"
        entry_path.write_text(source, encoding="utf-8")
        spec = importlib.util.spec_from_file_location(name, entry_path, submodule_search_locations=[root])
        if spec is None or spec.loader is None:
            raise RuntimeError("Unable to create package import specification")
        module = importlib.util.module_from_spec(spec)
        sys.modules[name] = module
        try:
            spec.loader.exec_module(module)
            return run_entry(module.main, value, True, request_id)
        finally:
            # Remove only this job's namespace, never other loaded modules.
            for key in list(sys.modules):
                if key == name or key.startswith(name + "."):
                    del sys.modules[key]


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
        if mode == "check_module":
            compile(source, "<ContextPort dependency>", "exec", dont_inherit=True)
            return {"ok": "Validated"}
        if mode == "run_package":
            return {"ok": run_package(source, value, grants)}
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
        return {"ok": run_entry(scope[entry], value, mode == "run_watched", grants)}
    except BaseException as exc:
        return {"error": "".join(traceback.format_exception_only(type(exc), exc))}

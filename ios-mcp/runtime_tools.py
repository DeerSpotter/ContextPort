"""Trusted, explicitly installed single-file extensions for ContextPort."""
import ast
import traceback


def invoke(source, mode, value, grants):
    try:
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
            scope[entry](value, grants)
            return {"ok": "Started"}
        result = scope[entry](value)
        if not isinstance(result, str):
            raise TypeError("main(text) must return text")
        if len(result.encode()) > 65536 or "\0" in result:
            raise ValueError("Return up to 64 KB of text without NUL characters")
        return {"ok": result}
    except BaseException as exc:
        return {"error": "".join(traceback.format_exception_only(type(exc), exc))}

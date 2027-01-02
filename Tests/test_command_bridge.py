#!/usr/bin/env python3
"""Execute production JS and compile the production Swift parser against fixtures."""
from pathlib import Path
import json
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
capture = (ROOT / "ChatGPTWebView/Web/ChatGPTConversationMapCapture.swift").read_text()
health = (ROOT / "ChatGPTWebView/Web/ChatHealth.swift").read_text()
js = capture.split('private static let captureScript = #"""', 1)[1].split('"""#', 1)[0]
turn = capture.split("struct ChatGPTLatestTurn:", 1)[1].split("struct ChatGPTLatestCapture:", 1)[0]
parser = health.split("    private static func mapCommand(", 1)[1].split("    // One executor", 1)[0]
prompt = health.split('private static let instructions = """', 1)[1].split('"""', 1)[0]
starter = "[[CP_REQUEST]]" + prompt.split("[[CP_REQUEST]]", 1)[1].split("[[/CP_REQUEST]]", 1)[0] + "[[/CP_REQUEST]]"
assert json.loads(starter.splitlines()[1])["operation"] == "diagnostics"
with tempfile.TemporaryDirectory() as folder:
    temp = Path(folder)
    (temp / "capture.js").write_text(js)
    subprocess.run(["node", str(ROOT / "Tests/command_capture.test.cjs"), str(temp / "capture.js")], check=True)
    (temp / "ParserTests.swift").write_text(
        "import Foundation\nstruct ChatGPTLatestTurn:" + turn +
        "\nenum ParserFixture {\n    private static func mapCommand(" + parser +
        "\n    static func parse(_ turn: ChatGPTLatestTurn) -> String? { mapCommand(turn) }\n}\n" +
        (ROOT / "Tests/command_parser.fixture.swift").read_text() +
        "\nprecondition(ParserFixture.parse(turn(" + json.dumps(starter) + ")) != nil, \"Starter prompt rejected\")\n"
    )
    subprocess.run(["swiftc", str(temp / "ParserTests.swift"), "-o", str(temp / "parser-tests")], check=True)
    subprocess.run([str(temp / "parser-tests")], check=True)

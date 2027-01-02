
let command = "[[CP_REQUEST]]\n{\"id\":\"local-1\",\"workspace\":\"contextport\",\"operation\":\"diagnostics\",\"params\":{}}\n[[/CP_REQUEST]]"
func turn(_ content: String, role: String = "assistant", complete: Bool = true, id: String = "a1") -> ChatGPTLatestTurn {
    ChatGPTLatestTurn(id: id, role: role, content: content, complete: complete)
}
let cases: [(String, ChatGPTLatestTurn, Bool)] = [
    ("folder approval", turn(#"[[CP_REQUEST]]{"id":"folder1","workspace":"contextport","operation":"request_folder","params":{"path":"/var/jb/usr/lib","text":"read"}}[[/CP_REQUEST]]"#), true),
    ("temporary listing", turn(#"[[CP_REQUEST]]{"id":"list1","workspace":"contextport","operation":"list_files","params":{"path":".","request_id":"folder1"}}[[/CP_REQUEST]]"#), true),
    ("valid command", turn(command), true),
    ("reviewed text write", turn(#"[[CP_REQUEST]]{"id":"w1","workspace":"contextport","operation":"request_write","params":{"path":"a.txt","text":"new"}}[[/CP_REQUEST]]"#), true),
    ("reviewed deletion", turn(#"[[CP_REQUEST]]{"id":"d1","workspace":"contextport","operation":"request_delete","params":{"path":"a.txt"}}[[/CP_REQUEST]]"#), true),
    ("tool discovery", turn(command.replacingOccurrences(of: "diagnostics", with: "list_tools")), true),
    ("reviewed tool request", turn(#"[[CP_REQUEST]]{"id":"t1","workspace":"contextport","operation":"request_tool","params":{"tool":"echo.py","text":"sample"}}[[/CP_REQUEST]]"#), true),
    ("released tool result", turn(#"[[CP_REQUEST]]{"id":"t2","workspace":"contextport","operation":"tool_result","params":{"request_id":"t1"}}[[/CP_REQUEST]]"#), true),
    ("cannot approve in chat", turn(command.replacingOccurrences(of: "diagnostics", with: "approve")), false),
    ("DIL wrapper", turn("<escape>" + command + "</escape>"), true),
    ("fenced command", turn(command + "\n" + String(repeating: Character(UnicodeScalar(96)!), count: 3)), true),
    ("user role", turn(command, role: "user"), false),
    ("unfinished", turn(command, complete: false), false),
    ("missing ID", turn(command, id: ""), false),
    ("last command incomplete", turn(command + "\n[[CP_REQUEST]]"), false),
    ("trailing prose", turn(command + "\nMore text"), false),
    ("invalid JSON", turn("[[CP_REQUEST]]{[[/CP_REQUEST]]"), false),
    ("other workspace", turn(command.replacingOccurrences(of: "contextport", with: "other")), false),
    ("unknown operation", turn(command.replacingOccurrences(of: "diagnostics", with: "shell")), false),
    ("invalid ID", turn(command.replacingOccurrences(of: "local-1", with: "bad id")), false),
    ("unknown parameter", turn(command.replacingOccurrences(of: "{}", with: "{\"secret\":true}")), false),
    ("legacy diagnostic", turn("CONTEXTPORT_HEALTH_REQUEST"), true),
    ("last complete command", turn(command + "\n" + command.replacingOccurrences(of: "local-1", with: "local-2")), true)
]
for (name, value, expected) in cases {
    let actual = ParserFixture.parse(value)
    if (actual != nil) != expected {
        print("error: Swift parser regression: " + name)
        exit(1)
    }
    if name == "last complete command" && actual?.contains("local-2") != true {
        print("error: Swift parser selected historical command")
        exit(1)
    }
    print("PASS parser: " + name)
}
print("Swift parser fixtures: \(cases.count) passed")

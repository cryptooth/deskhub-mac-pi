// deskhub-hook: Claude Code hook command for the desk hub (replaces hook_bridge.py).
//
//     DeskHub.app/Contents/MacOS/deskhub-hook <Event>   (hook JSON on stdin)
//
// Records whether a Claude Code session is working or waiting for you in
// ~/.deskhub/claude_sessions/<session_id>.json for DeskHub.app to show on the board.
// Only the state, the project folder name and the notification text are stored, never
// prompts or tool input. It prints nothing and always exits 0, so it can't get in
// Claude Code's way.
import Darwin
import Foundation

let waiting = ["permission_prompt": "permission", "idle_prompt": "input",
               "elicitation_dialog": "input", "agent_needs_input": "input"]
let asks = ["AskUserQuestion": "Claude has a question for you",
            "ExitPlanMode": "Claude has a plan ready for your review"]

/// Parent process ids, nearest first (the app that runs the session is among them).
func ancestors(limit: Int = 12) -> [Int32] {
    var out: [Int32] = []
    var pid = getppid()
    while out.count < limit, pid > 1, !out.contains(pid) {
        out.append(pid)
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { break }
        pid = info.kp_eproc.e_ppid
    }
    return out
}

func record(_ event: String, _ data: [String: Any]) {
    let sid = (data["session_id"] as? String) ?? ""
    guard !sid.isEmpty, !sid.contains(where: { "/\\:".contains($0) }) else { return }
    let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".deskhub/claude_sessions")
    let path = dir.appendingPathComponent(sid + ".json")
    if event == "SessionEnd" { try? FileManager.default.removeItem(at: path); return }
    var state = "working", message = ""
    let tool = (data["tool_name"] as? String) ?? ""
    switch event {
    case "Notification":
        guard let s = waiting[(data["notification_type"] as? String) ?? ""] else { return }
        state = s
        message = String(((data["message"] as? String) ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(200))
    case "PermissionRequest":
        state = "permission"; message = tool.isEmpty ? "" : "Claude wants to use \(tool)"
    case "PreToolUse":
        guard let m = asks[tool] else { return }
        state = "input"; message = m
    case "Stop":
        state = "idle"
    case "UserPromptSubmit", "PostToolUse":
        break
    default:
        return
    }
    let cwd = (data["cwd"] as? String) ?? ""
    let project = cwd.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
    let rec: [String: Any] = ["state": state, "cwd": cwd, "project": project, "message": message,
                              "updated": Int(Date().timeIntervalSince1970), "pids": ancestors()]
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if let json = try? JSONSerialization.data(withJSONObject: rec) {
        try? json.write(to: path, options: .atomic)
    }
}

let event = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
let input = FileHandle.standardInput.readDataToEndOfFile()
if let obj = try? JSONSerialization.jsonObject(with: input) as? [String: Any] {
    record(event, obj)
}
exit(0)

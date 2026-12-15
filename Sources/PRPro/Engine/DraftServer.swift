import Foundation

/// The MCP server behind PRPro's tools for Claude, run by claude as `PRPro --mcp-draft`: submit_review writes each
/// draft Claude submits to the file PRPro named for the review, and get_discussion reads the discussion PRPro saved.
enum DraftServer {
    static let flag = "--mcp-draft"

    static let discussionTool: [String: Any] = [
        "name": "get_discussion",
        "description": "The pull request's description, reviews, comments and review threads on GitHub, as PRPro last loaded them.",
        "inputSchema": ["type": "object", "additionalProperties": false, "properties": [String: Any]()],
    ]

    static let tool: [String: Any] = [
        "name": "submit_review",
        "description": "Give PRPro your review draft, for the user to edit and post. Each call replaces the previous draft.",
        "inputSchema": [
            "type": "object",
            "additionalProperties": false,
            "required": ["summary", "event", "comments"],
            "properties": [
                "summary": ["type": "string", "description": "The review's overall summary, in Markdown."],
                "event": ["type": "string", "enum": ["COMMENT", "APPROVE", "REQUEST_CHANGES"],
                          "description": "The review type you recommend."],
                "comments": [
                    "type": "array",
                    "description": "One per finding.",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "required": ["path", "line", "severity", "body"],
                        "properties": [
                            "path": ["type": "string", "description": "File path relative to the repository root."],
                            "line": ["type": "integer", "minimum": 1,
                                     "description": "Line number in the pull request's version of the file; the last line of a range."],
                            "start_line": ["type": "integer", "minimum": 1, "description": "First line of a multi-line range."],
                            "severity": ["type": "string", "enum": ["important", "pre_existing", "nit"],
                                         "description": "PRPro labels the comment with it."],
                            "body": ["type": "string",
                                     "description": "The finding, in Markdown, without its severity or a suggested fix."],
                            "suggestion": ["type": "string",
                                           "description": "A suggested fix, in Markdown, if you have one. PRPro posts it below the body, after \"Claude suggests:\"."],
                        ],
                    ],
                ],
            ],
        ],
    ]

    static func run() -> Int32 {
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8),
                  let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            guard let id = message["id"] else { continue }
            let params = message["params"] as? [String: Any] ?? [:]
            switch message["method"] as? String {
            case "initialize":
                reply(id, result: [
                    "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "prpro", "version": "1"],
                ])
            case "tools/list":
                reply(id, result: ["tools": [tool, discussionTool]])
            case "tools/call":
                let name = params["name"] as? String
                let (text, failed) = name == "get_discussion"
                    ? discussion() : submit(name: name, arguments: params["arguments"] as? [String: Any] ?? [:])
                reply(id, result: ["content": [["type": "text", "text": text]], "isError": failed])
            case "ping":
                reply(id, result: [:])
            default:
                send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
            }
        }
        return 0
    }

    private static func discussion() -> (String, Bool) {
        guard let path = ProcessInfo.processInfo.environment[ReviewPlugin.discussionPathVariable], !path.isEmpty,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return ("PRPro couldn't load the pull request's discussion from GitHub.", true)
        }
        return (text, false)
    }

    private static func submit(name: String?, arguments: [String: Any]) -> (String, Bool) {
        guard name == "submit_review" else { return ("Unknown tool.", true) }
        guard let path = ProcessInfo.processInfo.environment[ReviewPlugin.draftPathVariable], !path.isEmpty else {
            return ("PRPro didn't start this session, so it has nowhere to put the draft.", true)
        }
        let draft: ClaudeDraft
        do {
            let data = try JSONSerialization.data(withJSONObject: arguments)
            draft = try JSONDecoder().decode(ClaudeDraft.self, from: data)
        } catch {
            return ("The draft doesn't match the tool's schema: \(error.localizedDescription)", true)
        }
        if let bad = draft.comments.first(where: { $0.line < 1 || $0.path.isEmpty }) {
            return ("Each comment needs a file path and a line number of 1 or more; \(bad.path):\(bad.line) has neither.", true)
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(draft).write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            return ("Couldn't save the draft for PRPro: \(error.localizedDescription)", true)
        }
        let count = draft.comments.count
        return ("PRPro has the draft, with \(count) comment\(count == 1 ? "" : "s"). The user edits and posts it from PRPro.", false)
    }

    private static func reply(_ id: Any, result: [String: Any]) {
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }
}

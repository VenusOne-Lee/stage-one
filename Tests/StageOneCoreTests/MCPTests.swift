import XCTest
@testable import StageOneCore

/// SO-121: the MCP server's JSON-RPC handling, with a fake app.
final class MCPTests: XCTestCase {
    var sent: [Command] = []

    func call(_ json: String, reply: CommandReply = CommandReply(ok: true, message: "ok"),
              images: [String: Data] = [:]) -> [String: Any]? {
        let out = MCPServer.handle(Data(json.utf8), send: { c in self.sent.append(c); return reply }, loadImage: { images[$0] })
        return out.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func testInitializeAndList() throws {
        let r = try XCTUnwrap(call(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#))
        let result = try XCTUnwrap(r["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-03-26")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])

        let l = try XCTUnwrap(call(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#))
        let tools = try XCTUnwrap((l["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String },
                       ["list_scenes", "restore_scene", "save_scene", "list_groups", "arrange", "rewind_points",
                        "get_stage_context", "find", "stageshot"])
        XCTAssertTrue(sent.isEmpty)
    }

    func testNotificationGetsNoReply() {
        XCTAssertNil(call(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
    }

    func testErrors() throws {
        let bad = try XCTUnwrap(call("not json"))
        XCTAssertEqual((bad["error"] as? [String: Any])?["code"] as? Int, -32700)
        let missing = try XCTUnwrap(call(#"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#))
        XCTAssertEqual((missing["error"] as? [String: Any])?["code"] as? Int, -32601)
        let tool = try XCTUnwrap(call(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"nope"}}"#))
        XCTAssertEqual((tool["error"] as? [String: Any])?["code"] as? Int, -32602)
    }

    func testDeskChangingToolsAsk() throws {
        _ = call(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"restore_scene","arguments":{"name":"deep"}}}"#)
        _ = call(#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"arrange","arguments":{"layout":"halves"}}}"#)
        _ = call(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"save_scene","arguments":{"name":"Calls"}}}"#)
        XCTAssertEqual(sent, [.ask(tool: "restore_scene", command: .restore(scene: "deep")),
                              .ask(tool: "arrange", command: .layout(.halves)),
                              .save(name: "Calls")])
        XCTAssertEqual(MCPServer.askingTools, ["restore_scene", "arrange"])
    }

    func testMissingArgumentIsToolError() throws {
        let r = try XCTUnwrap(call(#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"arrange","arguments":{"layout":"zigzag"}}}"#))
        let result = try XCTUnwrap(r["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertTrue(sent.isEmpty)
    }

    func testListScenesText() throws {
        let reply = CommandReply(ok: true, message: "1 scene",
                                 scenes: [SceneSummary(name: "Deep work", slug: "deep-work", groups: 2, windows: 5,
                                                       savedAt: Date(timeIntervalSince1970: 0), current: true)])
        let r = try XCTUnwrap(call(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"list_scenes"}}"#, reply: reply))
        let result = try XCTUnwrap(r["result"] as? [String: Any])
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertEqual(text, "- Deep work: 5 windows in 2 groups (current)")
        XCTAssertNotNil(result["structuredContent"])
        XCTAssertEqual(sent, [.list])
    }

    func testDeclinedIsToolError() throws {
        let r = try XCTUnwrap(call(#"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"restore_scene","arguments":{"name":"x"}}}"#,
                                   reply: .fail("Declined in Stage One.")))
        XCTAssertEqual((r["result"] as? [String: Any])?["isError"] as? Bool, true)
    }

    func testAskCommandRoundTrips() throws {
        let c = Command.ask(tool: "arrange", command: .layout(.grid))
        XCTAssertEqual(try IPC.decode(Command.self, IPC.encode(c)), c)
    }

    // SO-142

    func testContextToolsAreReadOnlyAndOptional() throws {
        let l = try XCTUnwrap(call(#"{"jsonrpc":"2.0","id":20,"method":"tools/list"}"#))
        let tools = try XCTUnwrap((l["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        func tool(_ n: String) -> [String: Any]? { tools.first { $0["name"] as? String == n } }
        for n in ["get_stage_context", "find", "stageshot"] {
            XCTAssertEqual((tool(n)?["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true, n)
        }
        XCTAssertEqual((tool("get_stage_context")?["inputSchema"] as? [String: Any])?["required"] as? [String], [])
        XCTAssertEqual((tool("find")?["inputSchema"] as? [String: Any])?["required"] as? [String], ["query"])
        XCTAssertEqual((tool("restore_scene")?["inputSchema"] as? [String: Any])?["required"] as? [String], ["name"])
        XCTAssertFalse(MCPServer.askingTools.contains("find"))
    }

    func testStageContextReturnsTextAndImages() throws {
        let card = StageContext(group: "Client work", capturedAt: Date(timeIntervalSince1970: 0), windows: [
            WindowContext(app: "Keynote", bundleID: "k", title: "Pitch", text: "Slide 4", imagePath: "/s/window-1.jpg"),
            WindowContext(app: "Safari", bundleID: "s", title: "Pricing", text: "Plans", imagePath: "/s/window-2.jpg"),
            WindowContext(app: "Notes", bundleID: "n", title: "Ideas", imagePath: "/s/missing.jpg"),
        ])
        let reply = CommandReply(ok: true, message: "3 windows", context: card)
        let r = try XCTUnwrap(call(#"{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"get_stage_context","arguments":{"group":"client"}}}"#,
                                   reply: reply, images: ["/s/window-1.jpg": Data([1, 2]), "/s/window-2.jpg": Data([3])]))
        let content = try XCTUnwrap((r["result"] as? [String: Any])?["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["text", "image", "image"])
        XCTAssertEqual(content[0]["text"] as? String, card.markdown())
        XCTAssertEqual(content[1]["mimeType"] as? String, "image/jpeg")
        XCTAssertEqual(content[1]["data"] as? String, Data([1, 2]).base64EncodedString())
        XCTAssertEqual(sent, [.context(group: "client", copy: false)])
    }

    func testStageshotCopiesOnlyWhenAsked() {
        _ = call(#"{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"stageshot"}}"#)
        _ = call(#"{"jsonrpc":"2.0","id":23,"method":"tools/call","params":{"name":"stageshot","arguments":{"copy":"true"}}}"#)
        XCTAssertEqual(sent, [.context(group: nil, copy: false), .context(group: nil, copy: true)])
    }

    func testFind() throws {
        let empty = try XCTUnwrap(call(#"{"jsonrpc":"2.0","id":24,"method":"tools/call","params":{"name":"find","arguments":{"query":"  "}}}"#))
        XCTAssertEqual((empty["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertTrue(sent.isEmpty)

        let reply = CommandReply(ok: true, message: "1 match", hits: [FindHit(group: "Admin", app: "Mail", title: "Inbox", snippet: "invoice 2041 is due")])
        let r = try XCTUnwrap(call(#"{"jsonrpc":"2.0","id":25,"method":"tools/call","params":{"name":"find","arguments":{"query":"invoice 2041"}}}"#, reply: reply))
        let result = try XCTUnwrap(r["result"] as? [String: Any])
        XCTAssertEqual((result["content"] as? [[String: Any]])?.first?["text"] as? String, "- Admin › Mail · Inbox: invoice 2041 is due")
        XCTAssertEqual(((result["structuredContent"] as? [String: Any])?["hits"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(sent, [.find("invoice 2041")])
    }

    func testContextCommandRoundTrips() throws {
        for c in [Command.context(group: nil, copy: true), .context(group: "2", copy: false), .find("x")] {
            XCTAssertEqual(try IPC.decode(Command.self, IPC.encode(c)), c)
        }
        let reply = CommandReply(ok: true, message: "m", context: StageContext(group: "G", capturedAt: Date(timeIntervalSince1970: 5), windows: []),
                                 hits: [FindHit(group: "G", app: "A", title: "T", snippet: "s")])
        let back = try IPC.decode(CommandReply.self, IPC.encode(reply))
        XCTAssertEqual(back.context, reply.context)
        XCTAssertEqual(back.hits, reply.hits)
    }
}

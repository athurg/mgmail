import Foundation

enum MCP {
    static func serve(_ tools: MailTools) async {
        var initialized = false
        while let line = readLine() {
            await handle(line)
        }

        func handle(_ line: String) async {
            guard let value = try? JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed) else {
                emit(error(NSNull(), -32700, "Parse error"))
                return
            }
            guard let request = value as? JSONObject, request["jsonrpc"] as? String == "2.0",
                  let method = request["method"] as? String else {
                emit(error(NSNull(), -32600, "Invalid request"))
                return
            }
            guard let id = request["id"] else { return }
            guard id is String || (id is NSNumber && CFGetTypeID(id as CFTypeRef) != CFBooleanGetTypeID()) else {
                emit(error(NSNull(), -32600, "Invalid ID"))
                return
            }
            let params = request["params"] as? JSONObject ?? [:]
            let result: JSONObject
            switch method {
            case "initialize":
                guard let version = params["protocolVersion"] as? String else {
                    emit(error(id, -32602, "Missing protocolVersion"))
                    return
                }
                let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
                result = ["protocolVersion": versions.contains(version) ? version : versions[0],
                          "capabilities": ["tools": JSONObject()],
                          "serverInfo": ["name": "mgmail", "version": "0.1.0"]]
                initialized = true
            case "ping": result = [:]
            case _ where !initialized:
                emit(error(id, -32002, "Initialize first"))
                return
            case "tools/list": result = ["tools": tools.schemas]
            case "tools/call":
                guard let name = params["name"] as? String, name.hasPrefix("mgmail_"),
                      let tool = MailTool.named(String(name.dropFirst(7))),
                      let args = (params["arguments"] ?? JSONObject()) as? JSONObject else {
                    emit(error(id, -32602, "Unknown tool or invalid arguments"))
                    return
                }
                do {
                    result = content(try await tools.call(tool.name, args), failed: false)
                } catch {
                    result = content(failure(error).json, failed: true)
                }
            default:
                emit(error(id, -32601, "Method not found"))
                return
            }
            emit(["jsonrpc": "2.0", "id": id, "result": result])
        }
    }

    private static func content(_ value: JSONObject, failed: Bool) -> JSONObject {
        ["content": [["type": "text", "text": jsonText(value)]], "isError": failed]
    }

    private static func error(_ id: Any, _ code: Int, _ message: String) -> JSONObject {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message] as JSONObject]
    }
}

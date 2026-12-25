import Foundation

@main
struct AIIntegrationCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let home = root.appendingPathComponent("Test User")
        func make(_ flavor: AppFlavor) -> AIIntegration {
            AIIntegration(flavor: flavor, home: home, resources: root.appendingPathComponent(
                flavor.displayName + ".app/Contents/Resources"))
        }
        let dev = make(.dev), release = make(.release)
        for integration in [release, dev] {
            try integration.install(.codex)
            try integration.install(.claude)
            for item in AIIntegration.Item.allCases {
                precondition(integration.status(item) == .installed)
                try integration.install(item)
            }
            precondition(!fm.fileExists(atPath: home.appendingPathComponent(".local/bin").path))
            let cli = integration.destination(.codex).appendingPathComponent("scripts/" + integration.command)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", "\"$1\" help", "_", cli.path]
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            process.waitUntilExit()
            let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            precondition(process.terminationStatus == 0 && result.contains("MgmailApp cli groups"))
            let skill = integration.destination(.codex)
            let text = try String(contentsOf: skill.appendingPathComponent("SKILL.md"), encoding: .utf8)
            precondition(text.contains("name: " + integration.command + "\n"))
            precondition(text.contains("scripts/" + integration.command + " accounts"))
            precondition(text.contains("disable-model-invocation: true") == (integration.flavor == .dev))
            precondition(fm.fileExists(atPath: skill.appendingPathComponent("agents/openai.yaml").path) == (integration.flavor == .dev))
        }
        let moved = AIIntegration(flavor: .dev, home: home, resources: root.appendingPathComponent("Moved.app/Contents/Resources"))
        try fm.moveItem(at: root.appendingPathComponent("Mgmail Dev.app"), to: root.appendingPathComponent("Moved.app"))
        for item in AIIntegration.Item.allCases {
            precondition(moved.status(item) == .moved)
            try moved.install(item)
            precondition(moved.status(item) == .installed)
        }
        for item in AIIntegration.Item.allCases.reversed() {
            try moved.uninstallLink(item)
            precondition(moved.status(item) == .missing && release.status(item) == .installed)
            let foreign = moved.destination(item)
            try Data("foreign".utf8).write(to: foreign)
            precondition(moved.status(item) == .conflict)
            precondition((try? moved.install(item)) == nil && (try? moved.uninstallLink(item)) == nil)
            precondition(fm.contents(atPath: foreign.path) == Data("foreign".utf8))
        }
        precondition(AIAccess.load(root: home, flavor: .dev) == [.read])
        precondition(AIAccess.load(root: home, flavor: .release) == [.read, .refresh])
        try AIAccess.save([.read, .write], root: home)
        precondition(AIAccess.load(root: home, flavor: .dev) == [.read, .write])
        print("AI integration checks passed")
    }
}

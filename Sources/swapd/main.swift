import Foundation
import SwapKit

func loadSettings() -> Settings {
    guard let data = try? Data(contentsOf: AppPaths.settingsFile()),
          let s = try? JSONDecoder().decode(Settings.self, from: data) else { return .default }
    return s
}

func fmtCooldown(_ d: Date?) -> String {
    guard let d else { return "-" }
    let f = DateFormatter(); f.dateFormat = "MMM d HH:mm"
    return f.string(from: d)
}

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "help"

if let result = await GatewayAgentCLI.runIfRequested(args) {
    FileHandle.standardOutput.write(result.encoded)
    FileHandle.standardOutput.write(Data("\n".utf8))
    exit(Int32(result.exitCode))
}

let store = AccountStore(url: AppPaths.storeFile(), strategy: loadSettings().rotationStrategy)
let settingsStore = SettingsStore(url: AppPaths.settingsFile())
let gatewayAccounts = GatewayCodexAccounts(supportDirectory: AppPaths.supportDir(), legacyStore: store)

switch command {
case "agent", "status":
    let cli = AgentCLI(
        store: store,
        settingsStore: settingsStore,
        supportDir: AppPaths.supportDir(),
        runtimeURLProvider: RuntimeHandoff.readProxyURL
    )
    let result = await cli.run(command == "status" ? ["agent", "status"] + args.dropFirst() : args)
    FileHandle.standardOutput.write(result.encoded)
    FileHandle.standardOutput.write(Data("\n".utf8))
    exit(Int32(result.exitCode))

case "list":
    let accounts = await gatewayAccounts.all()
    if accounts.isEmpty { print("no gateway accounts. Add an account in CodexSwap Providers."); break }
    let ranked = accounts.sorted(by: { $0.priority > $1.priority })
    for (rank, a) in ranked.enumerated() {
        let cooldown = a.cooldownUntil(now: Date()).map { " limited→\(fmtCooldown($0))" } ?? ""
        let needs = a.needsLogin ? " NEEDS-LOGIN" : ""
        let usage = a.usage.map { "\($0.label):\($0.usedPercent)%" }.joined(separator: " ")
        print(" [rank #\(rank + 1)/\(ranked.count)] \(a.alias)  <\(a.email)>  \(usage)\(cooldown)\(needs)")
    }

case "usage":
    let client = UsageClient()
    let accounts = await gatewayAccounts.all()
    for a in accounts where !a.accessToken.isEmpty {
        do {
            let windows = try await client.fetch(accessToken: a.accessToken, accountID: a.accountID)
            let formatter = UsageResetPresentation()
            let u = windows.map { "\($0.label):\($0.usedPercent)% \(formatter.cliCaption(for: $0))" }.joined(separator: "  ")
            print("\(a.alias): \(u)")
        } catch {
            print("\(a.alias): usage error \(error)")
        }
    }

case "quota":
    guard args.count == 2, args[1] == "--json" else {
        FileHandle.standardError.write(Data("usage: swapd quota --json\n".utf8))
        exit(64)
    }

    do {
        let service = QuotaReportService(usageService: UsageClient(), resetService: QuotaResetClient())
        let accounts = await gatewayAccounts.all()
        let report = try await service.fetch(accounts: accounts, activeAlias: nil)
        let encoded = try QuotaReportJSON.encode(report)
        FileHandle.standardOutput.write(encoded)
        FileHandle.standardOutput.write(Data("\n".utf8))
    } catch is CancellationError {
        FileHandle.standardError.write(Data("quota request cancelled\n".utf8))
        exit(130)
    } catch {
        FileHandle.standardError.write(Data("quota request failed\n".utf8))
        exit(1)
    }

case "warmup", "warm-up":
    guard args.count == 3, args[1] == "--all", args[2] == "--json" else {
        FileHandle.standardError.write(Data("usage: swapd warmup --all --json\n".utf8))
        exit(64)
    }

    let report = await HeadlessWarmup.runFromRuntimeHandoff(
        settings: loadSettings(),
        gatewayAccounts: gatewayAccounts
    )
    do {
        let encoded = try HeadlessWarmupReportJSON.encode(report)
        FileHandle.standardOutput.write(encoded)
        FileHandle.standardOutput.write(Data("\n".utf8))
    } catch {
        FileHandle.standardError.write(Data("warmup report failed\n".utf8))
        exit(1)
    }

case "priority":
    guard args.count >= 3, let p = Int(args[2]) else { print("usage: swapd priority <alias> <int>"); break }
    do {
        try await gatewayAccounts.setPriority(p, alias: args[1])
        print("set gateway priority=\(p)")
    } catch {
        print("could not set gateway priority")
        exit(1)
    }

case "shim":
    print(RuntimeHandoff.shimScript())

case "help", "--help", "-h":
    printHelp()

default:
    FileHandle.standardError.write("unknown command: \(command)\n".data(using: .utf8)!)
    printHelp()
    exit(1)
}

func printHelp() {
    print("""
    swapd — CodexSwap gateway and account tool
      status [--json]  show the running proxy and account status
      list             list gateway accounts, priority, usage, cooldowns
      usage            poll wham/usage for each gateway account
      quota --json     fresh read-only usage/reset-credit status for every gateway account
      warmup --all --json  force a safe all-account quota warm-up through the running app proxy
      agent ...        machine-readable control namespace (run `swapd agent --help`)
      priority <a> <n> set gateway credential priority
      shim             print the codexswap shim script
      help             show this help
    """)
}

import Foundation
@testable import VibeBarCore

@main enum SelectionBenchmark {
    typealias Input = UsageSummaryInput
    static let scenario = CommandLine.arguments[1]
    static let days = Int(CommandLine.arguments[2])!
    static let count = days * 1000
    static let start = UPF.now - UPF.now % 86400 - Int64(days * 86400)
    static let tools: [ToolType] = [.codex, .claude, .gemini, .antigravity]
    static let owners = [UPF.macA, UPF.macB, UPF.w1]
    static let labels = (0..<days).map { UsageProjectionContext.utcLabel(start + Int64($0 * 86400)) }

    static func peak() -> Int {
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0)
        return Int(usage.ru_maxrss)
    }

    static func fixture(arrays: Bool) -> Input {
        var input = UPF.input(devices: [UPF.full(UPF.macA), UPF.full(UPF.macB), UPF.writer(UPF.w1)])
        for owner in owners {
            var full = Input.Full(costCoverage: true, tokenCoverage: true)
            var events: [Input.Event] = []
            if arrays { events.reserveCapacity(count) }
            for (index, day) in labels.enumerated() {
                for tool in tools {
                    full.costDays.append(UPF.cost(day, tool: tool, tokens: 250, micros: 250))
                    full.tokenDays.append(UPF.ledger(day, tool: tool, tokens: 250))
                }
                if arrays {
                    for i in 0..<1000 {
                        let n = index * 1000 + i
                        events.append(UPF.event(owner, id: "id-\(n)", t: start + Int64(index * 86400 + i * 60),
                            tokens: 1, cost: 1, sourceDay: day, position: Int64(n), tool: tools[i % 4]))
                    }
                }
            }
            if owner == UPF.w1 { input.writerEvents[owner] = events }
            else { full.events = events; input.full[owner] = full }
        }
        return input
    }

    static func main() async throws {
        try await Task.detached { try await measure() }.value
    }

    static func measure() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[3])
        let store = SyncStore(directory: root, extras: SyncStore.macExtras)
        let mark = try await store.usageSummaryReadMark()
        var input = fixture(arrays: scenario == "array")
        if scenario != "array" {
            if CommandLine.arguments.count > 4 {
                try await seed(store)
                return
            }
            if (scenario == "legacy" || scenario == "publishLegacy" || scenario == "fallback") {
                var coverage = UPF.coverage([], count: Int64(count),
                    digest: try String(contentsOf: root.appendingPathComponent("digest"), encoding: .utf8))
                coverage.firstT = start
                coverage.lastT = start + Int64((days - 1) * 86400 + 999 * 60)
                input.legacyFeeds = [UPF.feed([], coverage: coverage)]
                input.subjects = [UPF.revision()]
            }
            await store.close()
        }
        let baseline = peak()
        let hour = ProcessInfo.processInfo.environment["SELECTION_HOUR"] == "1"
        var deadline = Duration.zero
        var runs = 0
        var cpu = 0.0
        var initialCPU = 0.0
        func processSeconds() -> Double {
            var u = rusage()
            precondition(getrusage(RUSAGE_SELF, &u) == 0)
            return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) +
                Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1_000_000
        }
        for iteration in 0...(hour ? 60 : 1) {
            let begin = ContinuousClock.now
            if iteration > 0 {
                if scenario == "array" {
                    input.writerEvents[UPF.w1]?.append(UPF.event(UPF.w1, id: "extra-\(iteration)", t: UPF.now - 86401, tokens: 1, cost: 1))
                } else {
                    try await store.db().run("""
                        INSERT INTO usage_remote_events(device,record_key,wire_id,rank,parser,position,native_id,tool,harness,ts,
                            day,model,fresh_input,output,cache_read,cache_creation,cache_1h,reported_cost,winner)
                        VALUES (?,x'01','new',1,1,0,?,'codex','codex',?,'','model-a',1,0,0,0,0,1,1)
                        """, [.text(UPF.w1), .text("extra-\(iteration)"), .int(UPF.now - 86401)])
                }
            }
            let simulated = Duration.seconds(iteration * 60)
            if hour && simulated < deadline { continue }
            let cpuStart = processSeconds()
            var selection = AdoptedUsage.SelectionInput(input: input, mark: mark,
                local: .init(usageGeneration: String(iteration), legacyGeneration: nil, retentionStart: nil, devices: [:]))
            if scenario != "array" { try await load(store, selection: &selection) }
            if scenario == "fallback" {
                let view = try await UsageSelectionWorker.shared.adopt(selection,
                    members: Set(owners).union([UPF.subject]), digest: "fallback", states: [], days: [],
                    hidden: [], status: .current, loss: nil, preferences: .default, replay: true)
                let elapsed = begin.duration(to: .now)
                let used = processSeconds() - cpuStart
                precondition(view.localProjection && !(view.devices[UPF.subject] ?? []).isEmpty)
                let tokens = view.group.reduce(Int64(0)) { $0 + $1.tokens }
                precondition(tokens == Int64(days * 2000 + iteration))
                print("FALLBACK days=\(days) minute=\(iteration) seconds=\(elapsed) cpu=\(used) delta=\(peak() - baseline) tokens=\(tokens)")
                if iteration == 0 { initialCPU = used }
                else { runs += 1; cpu += used }
                deadline = simulated + elapsed + UsageRefreshPolicy.rest(after: elapsed)
                await store.closeUsageReadConnections()
                if !hour { return }
                continue
            }
            if (scenario == "publish" || scenario == "publishLegacy") || scenario == "takeover" {
                let stream = selection.stream!
                let results: [UsageProjectionResult]
                if (scenario == "publish" || scenario == "publishLegacy") {
                    results = [try UsageProjection.calculate(selection.input, stream: stream)]
                } else {
                    let table = PricingResolver.active
                    let alternate = PricingDataSet(schemaVersion: table.schemaVersion, updatedAt: table.updatedAt,
                        calculationVersion: table.calculationVersion + 1, providers: table.providers)
                    let identity = try UsageAuthorityPricing.identity(revision: PricingResolver.revision(of: alternate),
                                                                       rows: alternate.effectiveModelPrices)
                    results = try UsageAuthorityPriceComparison.projections(selection.input, stream: stream,
                                                                            table: table, previous: (identity, alternate))
                }
                if scenario == "takeover" {
                    let current = results[0].days.filter { $0.scope == "group" && $0.final == nil }
                    let previous = results[1].days.filter { $0.scope == "group" && $0.final == nil }
                    _ = try UsageAuthorityPriceComparison.compare(previous: previous, baseline: previous,
                                                                  proposed: current, reproduced: true)
                }
                let elapsed = begin.duration(to: .now)
                precondition(results.allSatisfy { !$0.days.isEmpty })
                print("\(scenario) days=\(days) time=\(elapsed) delta_bytes=\(peak() - baseline) rows=\(results.map { $0.days.count })")
                if (scenario == "publish" || scenario == "publishLegacy") {
                    let result = results[0]
                    let key = UsageProjectorRunKey(workspace: UPF.workspace, device: UPF.macA, claimDigest: UPF.claimA)
                    let manifest: SyncJSON = .object(["schema": .int(1), "id": .string("manifest"),
                        "kind": .string("usage_summary_manifest"), "authority_claim": .string(key.claimDigest),
                        "projection_version": .int(1), "pricing_revision": .string("fixture"), "pricing_digest": .string(UPF.claimB),
                        "inputs": .array([]), "unrecoverable_through": .null, "generated_at": .int(UPF.now),
                        "day_count": .int(Int64(result.days.count)), "state_count": .int(Int64(result.states.count)),
                        "summary_digest": .string(result.summaryDigest)])
                    let evidence = UsagePublicationEvidence(createdAt: UPF.now, snapshotNow: UPF.now, inputBases: [:],
                        requiredFloorDigest: UPF.claimB, referenceManifestDigest: nil, configurationDigest: UPF.claimB,
                        consentGenerations: [:], handoffDigest: UPF.claimB, pricingGeneration: 1, priceConfirmationReference: UPF.claimA)
                    let plan = try UsagePublicationPlan(key: .init(run: key), evidence: evidence, manifest: manifest,
                        days: result.days.map(\.payload), states: result.states.map(\.payload),
                        mirror: .init(verifiedHead: 0, verifiedHash: nil, records: []))
                    try await store.setMetadata("configuration", .object(["workspace": .string(key.workspace), "device": .string(key.device)]))
                    try await store.installUsagePublicationPlan(plan, fingerprints: .init(targetManifestDigest: plan.manifestDigest,
                        fingerprints: result.fingerprints, scopeSnapshots: result.scopeSnapshots))
                    if scenario == "publishLegacy" {
                        precondition(result.fingerprints.values.contains { !$0.legacy.isEmpty })
                    }
                    print("publish-through-journal time=\(begin.duration(to: .now)) delta_bytes=\(peak() - baseline)")
                }
                return
            }
            var subjects = Set(owners)
            if (scenario == "legacy" || scenario == "publishLegacy" || scenario == "fallback") { subjects.insert(UPF.subject) }
            let results = try selection.projections(group: subjects, cards: scenario == "early" ? [UPF.macA] : [])
            let result = results[subjects]!
            if scenario == "early" {
                var adopted = AdoptedUsage(digest: "test", days: [], states: [], custom: result)
                try adopted.attachSelection(selection, excludingEarly: [UPF.macA], projections: results)
                precondition(adopted.devices[UPF.macA]?.isEmpty == false)
            }
            let elapsed = begin.duration(to: .now)
            if hour {
                deadline = simulated + elapsed + UsageRefreshPolicy.rest(after: elapsed)
                if iteration > 0 {
                    runs += 1
                    cpu += processSeconds() - cpuStart
                }
            }
            let total = result.days.reduce(Int64(0)) { $0 + $1.tokens }
            print(scenario, days, iteration, elapsed, "delta", peak() - baseline, "tokens", total, "rows", result.days.count)
            let retained = Set(result.days.map(\.day)).count
            precondition(retained + result.expiredDays.count == days)
            precondition(total == Int64(retained * ((scenario == "legacy" || scenario == "publishLegacy" || scenario == "fallback") ? 2000 : 1000) + iteration))
            await store.closeUsageReadConnections()
        }
        if hour { print("HOUR", scenario, days, "runs", runs, "cpu", cpu, "includingInitial", cpu + initialCPU) }
    }
}

extension SelectionBenchmark {
    static func seed(_ store: SyncStore) async throws {
        let db = try await store.db()
        try SyncStore.prepareUsageIndex(db)
        try db.exec(SyncStore.legacyUsageIndexSchema)
        let toolCase = tools.enumerated().map { "WHEN \($0.offset) THEN '\($0.element.rawValue)'" }.joined(separator: " ")
        try db.transaction {
            for owner in owners {
                let writer = owner == UPF.w1
                if !writer {
                    try db.run("INSERT INTO usage_cost_coverage VALUES (?,x'00')", [.text(owner)])
                    try db.run("INSERT INTO usage_token_coverage VALUES (?,x'00')", [.text(owner)])
                    for (i, day) in labels.enumerated() {
                        for tool in tools {
                            let values: [SyncDatabase.Value] = [.text(owner), .bytes(Data((day + tool.rawValue).utf8)),
                                .text(tool.rawValue), .text(day), .int(i < days / 2 ? 1 : 0)]
                            try db.run("INSERT INTO usage_cost_days VALUES (?,?,?,?,?,250,250,CAST('[[\"model-a\",250,250]]' AS BLOB),'')", values)
                            try db.run("INSERT INTO usage_token_days VALUES (?,?,?,?,250,?)", values)
                        }
                    }
                }
                try db.run("""
                    WITH RECURSIVE seq(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM seq WHERE i+1<?),
                    data AS (SELECT i, ? + (i/1000)*86400 + (i%1000)*60 AS t, CASE i%4 \(toolCase) END AS tool FROM seq)
                    INSERT INTO usage_remote_events(device,record_key,wire_id,rank,parser,position,native_id,tool,harness,ts,
                        day,model,fresh_input,output,cache_read,cache_creation,cache_1h,reported_cost,winner,source_day,basis_cost)
                    SELECT ?,CAST(i/60 AS BLOB),'hour',?,1,i,'id-'||i,tool,tool,t,date(t,'unixepoch'),'model-a',
                        1,0,0,0,0,1,0,date(t,'unixepoch'),1 FROM data
                    """, [.int(Int64(count)), .int(start), .text(owner), .int(writer ? 1 : 0)])
            }
            if (scenario == "legacy" || scenario == "publishLegacy" || scenario == "fallback") {
                var fields = Data()
                for i in 0..<count {
                    let t = start + Int64(i / 1000 * 86400 + i % 1000 * 60)
                    let lid = String(format: "%042dA", i)
                    let raw = UPF.factJSON(lid: lid, t: t, input: 1)
                    let h = t - t % 3600
                    let fact = Input.legacyFact(raw, tool: "codex", hour: h)!
                    fields.append(SyncCrypto.fields([.text(lid), .text(fact.hash)]))
                    try db.run("INSERT INTO usage_legacy_facts VALUES (?,x'01',?,?,'codex',?,?,?)",
                        [.text(UPF.macA), .text(UPF.subject), .text(UPF.producer), .int(h), .text(lid), .bytes(try raw.encoded())])
                }
                try SyncCrypto.b64(SyncCrypto.sha(fields)).write(to: URL(fileURLWithPath: CommandLine.arguments[3])
                    .appendingPathComponent("digest"), atomically: true, encoding: .utf8)
            }
        }
        await store.close()
    }

    static func load(_ store: SyncStore, selection: inout AdoptedUsage.SelectionInput) async throws {
        _ = try await store.db()
        let connection = try await store.openUsageReadConnection(disabled: { false })
        let reader = UsageAuthorityFactReader(connection: connection, owners: Set(owners))
        for owner in [UPF.macA, UPF.macB] {
            var data = try connection.read { try SyncStore.authorityDayRows($0, owner: owner) }
            if scenario == "early", owner == UPF.macA {
                data.costDays.removeAll { $0.early }
                data.tokenDays.removeAll { $0.early }
                selection.excludingEarly = [owner]
            }
            selection.input.full[owner] = data
        }
        if (scenario == "legacy" || scenario == "publishLegacy" || scenario == "fallback") {
            selection.input = try await reader.materialize(selection.input, heads: [], streaming: true)
            precondition(selection.input.legacyFeeds.first?.facts.isEmpty == true)
        }
        selection.stream = reader.selectionStream()
    }
}

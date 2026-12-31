import DashKit
import Foundation
import Testing

struct ImpactTests {
    @Test func parsesThePlansImpactBlock() {
        let text = "Plan...\n```impact\nold | a/old\n```\nlater\n```impact\npapi | fubotv/papi\nservices-user\n\n```\n"
        #expect(Impact.parseBlock(text) == [ImpactedService(name: "papi", repo: "fubotv/papi"), ImpactedService(name: "services-user", repo: "")])
        #expect(Impact.parseBlock("no block").isEmpty)
    }

    @Test func parsesWhoAnswersACall() {
        #expect(Impact.parseAnswer("papi (fubotv/papi)") == ImpactedService(name: "papi", repo: "fubotv/papi"))
        #expect(Impact.parseAnswer("fubotv/services-user") == ImpactedService(name: "services-user", repo: "fubotv/services-user"))
    }

    private func map(_ calls: [String]) -> JSONValue {
        ["calls": .array(calls.map { ["endpoint": .string("/x"), "answered_by": .array([.string($0)])] })]
    }

    @Test func keepsThePathFromTheGatewayToEachPlannedService() async {
        let graph: [String: JSONValue] = [
            "common-api-gateway": map(["papi (fubotv/papi)", "other (fubotv/other)"]),
            "fubotv/papi": map(["services-user (fubotv/services-user)"]),
            "fubotv/services-user": map(["services-privacy (fubotv/services-privacy)"]),
        ]
        let entries = await Impact.resolve(
            plan: [ImpactedService(name: "services-privacy", repo: "fubotv/services-privacy"), ImpactedService(name: "ghost", repo: "fubotv/ghost")],
            start: ImpactedService(name: "capig", repo: "common-api-gateway")) { graph[$0] }
        #expect(entries.map(\.service.name) == ["papi", "services-user", "services-privacy", "ghost"])
        #expect(entries.map(\.status) == ["path", "path", "confirmed", "unverified"])
        #expect(entries.map(\.hops) == [1, 2, 3, nil])
    }

    @Test func stopsAtTheHopLimit() async {
        let graph: [String: JSONValue] = ["gw": map(["a (o/a)"]), "o/a": map(["b (o/b)"]), "o/b": map(["c (o/c)"])]
        let entries = await Impact.resolve(plan: [ImpactedService(name: "c", repo: "o/c")], start: ImpactedService(name: "gw", repo: "gw"), maxHops: 2) { graph[$0] }
        #expect(entries.map(\.status) == ["unverified"])
    }
}

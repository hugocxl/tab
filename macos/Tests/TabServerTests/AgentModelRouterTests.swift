import Foundation
import TabCore
import TabProtocol
import XCTest
@testable import TabServer

final class AgentModelRouterTests: XCTestCase {
    private let project = RepositoryId()

    private func makeConfig(id: String, kind: AgentChatProvider, name: String? = nil,
                            home: String? = nil, enabled: Bool = true) -> AgentProviderConfig {
        AgentProviderConfig(id: id, kind: kind, name: name, enabled: enabled, home: home)
    }

    private func readyHealth(_ id: String) -> AgentProviderHealth {
        AgentProviderHealth(provider: id, installed: true, version: "2.1.310", auth: .signedIn, checkedAt: Date())
    }

    private func signedOutHealth(_ id: String) -> AgentProviderHealth {
        AgentProviderHealth(provider: id, installed: true, version: "2.1.310", auth: .signedOut, checkedAt: Date())
    }

    private func limits(_ provider: AgentChatProvider, id: String, used: Double,
                        label: String = "Session", windowID: String = "five_hour",
                        resetsIn: TimeInterval = 3600) -> AgentUsageLimits {
        AgentUsageLimits(provider: provider, providerId: id, windows: [
            AgentUsageWindow(id: windowID, kind: .session, label: label, usedPercent: used,
                             resetsAt: Date().addingTimeInterval(resetsIn)),
        ])
    }

    func testDynamicRoutingPicksModelsByProfileAndQuotaHeadroom() async throws {
        let claude = makeConfig(id: "claude", kind: .claude, name: "Claude", home: "~/.claude")
        let claudeWork = makeConfig(id: "claude-work", kind: .claude, name: "Claude Work", home: "~/.claude-work")
        let codex = makeConfig(id: "codex", kind: .codex, name: "Codex", home: "~/.codex")
        let state = AgentProvidersState(
            settings: AgentProviderSettings(providers: [claude, claudeWork, codex]),
            health: [readyHealth("claude"), readyHealth("claude-work"), readyHealth("codex")])
        let usage = [
            limits(.claude, id: "claude", used: 95),       // Over 90% soft threshold
            limits(.claude, id: "claude-work", used: 18),  // Plenty of headroom
            limits(.codex, id: "codex", used: 25),
        ]
        let catalogs: [String: [AgentModelDescriptor]] = [
            "claude": [
                AgentModelDescriptor(id: "opus", title: "Opus", reasoningEfforts: [.low, .medium, .high], isDefault: true),
                AgentModelDescriptor(id: "haiku", title: "Haiku", reasoningEfforts: [.low]),
            ],
            "claude-work": [
                AgentModelDescriptor(id: "opus", title: "Opus", reasoningEfforts: [.low, .medium, .high], isDefault: true),
                AgentModelDescriptor(id: "sonnet", title: "Sonnet", reasoningEfforts: [.low, .medium, .high]),
                AgentModelDescriptor(id: "haiku", title: "Haiku", reasoningEfforts: [.low]),
            ],
            "codex": [
                AgentModelDescriptor(id: "gpt-5.4-mini", title: "GPT-5.4 Mini", reasoningEfforts: [.low, .medium]),
                AgentModelDescriptor(id: "o3-pro", title: "o3 Pro", reasoningEfforts: [.medium, .high]),
            ],
        ]
        let router = AgentModelRouter(
            providersState: { state },
            usageLimits: { usage },
            models: { _, config in catalogs[config.id] ?? [] })
        let config = ProjectConfig(project: project, name: "Dynamic", routing: .dynamicDefault)

        // Fast profile skips hot `claude` (95%) and selects `haiku` + `.low` on `claude-work`.
        let fast = try await router.route(ModelRouteRequest(project: project, config: config, profile: .fast))
        XCTAssertEqual(fast.provider, .claude)
        XCTAssertEqual(fast.providerID, "claude-work")
        XCTAssertEqual(fast.model, "haiku")
        XCTAssertEqual(fast.effort, .low)

        // Deep profile selects frontier model `opus` + `.high` on `claude-work`.
        let deep = try await router.route(ModelRouteRequest(project: project, config: config, profile: .deep))
        XCTAssertEqual(deep.provider, .claude)
        XCTAssertEqual(deep.providerID, "claude-work")
        XCTAssertEqual(deep.model, "opus")
        XCTAssertEqual(deep.effort, .high)

        // Review profile preferring a different kind than `.claude` chooses Codex's frontier model.
        let review = try await router.route(ModelRouteRequest(
            project: project, config: config, profile: .review, preferDifferentKindFrom: .claude))
        XCTAssertEqual(review.provider, .codex)
        XCTAssertEqual(review.model, "o3-pro")
        XCTAssertEqual(review.effort, .high)
    }

    func testModelScopedQuotaAllowsAlternateBucketOnSameProvider() async throws {
        let agy = makeConfig(id: "antigravity", kind: .antigravity, name: "Antigravity")
        let state = AgentProvidersState(
            settings: AgentProviderSettings(providers: [agy]),
            health: [readyHealth("antigravity")])
        let usage = [
            AgentUsageLimits(provider: .antigravity, providerId: "antigravity", windows: [
                AgentUsageWindow(id: "gemini-5h", kind: .session, label: "Session · Gemini", usedPercent: 100,
                                 resetsAt: Date().addingTimeInterval(3600)),
                AgentUsageWindow(id: "3p-5h", kind: .session, label: "Session · Claude/GPT", usedPercent: 15,
                                 resetsAt: Date().addingTimeInterval(3600)),
            ]),
        ]
        let models = [
            AgentModelDescriptor(id: "gemini-3-pro", title: "Gemini 3 Pro", reasoningEfforts: [.high]),
            AgentModelDescriptor(id: "claude-opus-5-5", title: "Claude Opus 5.5", reasoningEfforts: [.high]),
        ]
        let router = AgentModelRouter(
            providersState: { state },
            usageLimits: { usage },
            models: { _, _ in models })
        let config = ProjectConfig(project: project, name: "Scoped", routing: .dynamicDefault)

        let decision = try await router.route(ModelRouteRequest(project: project, config: config, profile: .deep))
        XCTAssertEqual(decision.provider, .antigravity)
        XCTAssertEqual(decision.model, "claude-opus-5-5", "spent gemini bucket skips gemini-3-pro and picks claude-opus-5-5")
    }

    func testFailoverSkipsAccountsSharingSignInAndSignedOutProviders() async {
        // Two configs sharing `~/.claude` must count as the same exhausted account.
        let claudeA = makeConfig(id: "claude", kind: .claude, name: "Claude A", home: "~/.claude")
        let claudeAlias = makeConfig(id: "claude-alias", kind: .claude, name: "Claude Alias", home: "~/.claude")
        let claudeSignedOut = makeConfig(id: "claude-out", kind: .claude, name: "Claude Out", home: "~/.claude-out")
        let codex = makeConfig(id: "codex", kind: .codex, name: "Codex", home: "~/.codex")
        let state = AgentProvidersState(
            settings: AgentProviderSettings(providers: [claudeA, claudeAlias, claudeSignedOut, codex]),
            health: [readyHealth("claude"), readyHealth("claude-alias"), signedOutHealth("claude-out"), readyHealth("codex")])
        let router = AgentModelRouter(
            providersState: { state },
            usageLimits: { [self.limits(.claude, id: "claude", used: 100), self.limits(.codex, id: "codex", used: 10)] },
            models: { _, config in
                config.kind == .codex
                    ? [AgentModelDescriptor(id: "gpt-5.5", title: "GPT-5.5", reasoningEfforts: [.medium, .high])]
                    : []
            })
        let config = ProjectConfig(project: project, name: "Failover", routing: .dynamicDefault)

        let fallback = await router.failover(
            project: project, config: config, current: claudeA, currentModel: "sonnet",
            currentEffort: .medium, profile: .balanced, failedConfigs: [claudeA])
        XCTAssertEqual(fallback?.provider, .codex)
        XCTAssertEqual(fallback?.model, "gpt-5.5")
        XCTAssertTrue(fallback?.reason.contains("failover from Claude A") == true)
    }

    func testAllowedProvidersPoolAndExplicitProfileOverridesAreHonored() async throws {
        let claude = makeConfig(id: "claude", kind: .claude, name: "Claude")
        let codex = makeConfig(id: "codex", kind: .codex, name: "Codex")
        let state = AgentProvidersState(
            settings: AgentProviderSettings(providers: [claude, codex]),
            health: [readyHealth("claude"), readyHealth("codex")])
        let router = AgentModelRouter(
            providersState: { state },
            usageLimits: { [] },
            models: { _, _ in [] })

        var routing = ProjectModelRouting.dynamicDefault
        routing.allowedProviders = ["codex"]
        routing.profiles["deep"] = [ProjectModelTarget(provider: .codex, providerID: "codex", model: "o3-pro", effort: .xhigh)]
        let config = ProjectConfig(project: project, name: "Pool", routing: routing)

        let balanced = try await router.route(ModelRouteRequest(project: project, config: config, profile: .balanced))
        XCTAssertEqual(balanced.provider, .codex, "only codex is in allowedProviders")

        let deep = try await router.route(ModelRouteRequest(project: project, config: config, profile: .deep))
        XCTAssertEqual(deep.provider, .codex)
        XCTAssertEqual(deep.model, "o3-pro")
        XCTAssertEqual(deep.effort, .xhigh)
    }

    func testFixedModeValidatesHealthAndFailsOverWhenConfigured() async throws {
        let claude = makeConfig(id: "claude", kind: .claude, name: "Claude", home: "~/.claude")
        let codex = makeConfig(id: "codex", kind: .codex, name: "Codex", home: "~/.codex")
        let state = AgentProvidersState(
            settings: AgentProviderSettings(providers: [claude, codex]),
            health: [readyHealth("claude"), readyHealth("codex")])
        let router = AgentModelRouter(
            providersState: { state },
            usageLimits: { [self.limits(.claude, id: "claude", used: 100), self.limits(.codex, id: "codex", used: 5)] },
            models: { _, _ in [] })

        // With `.stop` policy, fixed mode refuses the exhausted primary.
        let strictConfig = ProjectConfig(
            project: project, name: "Strict", threadProvider: .claude,
            routing: ProjectModelRouting(mode: .fixed, rateLimitPolicy: .stop))
        do {
            _ = try await router.route(ModelRouteRequest(project: project, config: strictConfig))
            XCTFail("expected refusal for exhausted provider")
        } catch let error as ServiceError {
            XCTAssertEqual(error.code, .badRequest)
        }

        // With `.failoverThenWait` policy, fixed mode automatically routes to Codex.
        let resilientConfig = ProjectConfig(
            project: project, name: "Resilient", threadProvider: .claude,
            routing: ProjectModelRouting(mode: .fixed, rateLimitPolicy: .failoverThenWait))
        let decision = try await router.route(ModelRouteRequest(project: project, config: resilientConfig))
        XCTAssertEqual(decision.provider, .codex)
        XCTAssertTrue(decision.reason.contains("failover"))
    }
}

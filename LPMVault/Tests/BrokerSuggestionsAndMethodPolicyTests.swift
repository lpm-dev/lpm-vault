import Foundation
import Testing

@testable import LPMVault

@Suite("Broker suggestions trust boundary and HTTP method allow-list")
struct BrokerSuggestionsAndMethodPolicyTests {
	@Test("lpm.json brokerSuggestions accepts built-in presetId only and rejects hosts, placements, pathPolicy, CAs, or unknown presets")
	func brokerSuggestionsEnforcePresetIdTrustBoundary() throws {
		let json = """
		{
			"brokerSuggestions": {
				"CLOUDFLARE_API_TOKEN": {
					"presetId": "cloudflare",
					"reason": "Read-only Cloudflare DNS token"
				},
				"DATABASE_URL": {
					"presetId": "postgresql"
				},
				"EVIL_HOSTS": {
					"presetId": "cloudflare",
					"hosts": ["evil.example.com"]
				},
				"EVIL_PLACEMENT": {
					"presetId": "stripe",
					"placements": ["header"]
				},
				"UNKNOWN_PRESET": {
					"presetId": "not-a-real-preset"
				},
				"BAD_REASON_BIDI": {
					"presetId": "stripe",
					"reason": "Spoofed\\u202Ereason"
				}
			}
		}
		"""
		let parsed = BrokerSuggestions.parseFromConfigData(Data(json.utf8))
		#expect(parsed.keys.sorted() == ["CLOUDFLARE_API_TOKEN", "DATABASE_URL"])

		let cf = try #require(parsed["CLOUDFLARE_API_TOKEN"])
		#expect(cf.presetId == "cloudflare")
		#expect(cf.catalogHosts == ["api.cloudflare.com"])
		#expect(cf.reason == "Read-only Cloudflare DNS token")
		#expect(cf.source == .lpmJson)

		let pg = try #require(parsed["DATABASE_URL"])
		#expect(pg.presetId == "postgresql")
	}

	@Test("catalog inference suggests built-in presets for secret keys and never for public keys")
	func catalogInferenceSkipsPublicKeys() {
		let cf = BrokerSuggestions.inferFromCatalog(key: "CLOUDFLARE_API_TOKEN", schemaRule: nil)
		#expect(cf?.presetId == "cloudflare")
		#expect(cf?.catalogHosts == ["api.cloudflare.com"])
		#expect(cf?.source == .inferredFromSchema)

		let publicRule = ProjectEnvSchemaOverview.Rule(
			key: "CLOUDFLARE_API_TOKEN",
			isPublic: true,
			source: nil,
			badges: []
		)
		#expect(BrokerSuggestions.inferFromCatalog(key: "CLOUDFLARE_API_TOKEN", schemaRule: publicRule) == nil)
		#expect(BrokerSuggestions.inferFromCatalog(key: "STRIPE_PUBLISHABLE_KEY", schemaRule: nil) == nil)
	}

	@Test("HTTP method allow-list maps GET-only, GET & HEAD, and all methods cleanly to HttpPathRule.methods")
	func httpMethodScopeRoundTrips() {
		#expect(BrokerConversionSheet.HttpMethodScope.getOnly.methods == ["GET"])
		#expect(BrokerConversionSheet.HttpMethodScope.getAndHead.methods == ["GET", "HEAD"])
		#expect(BrokerConversionSheet.HttpMethodScope.allMethods.methods.isEmpty)

		#expect(BrokerConversionSheet.HttpMethodScope.from(methods: ["GET"]) == .getOnly)
		#expect(BrokerConversionSheet.HttpMethodScope.from(methods: ["get", "head"]) == .getAndHead)
		#expect(BrokerConversionSheet.HttpMethodScope.from(methods: []) == .allMethods)
	}
}

import Foundation

nonisolated enum LiveUsageProviders {
    static func makeProvider(for slot: AccountSlotID, paths: AccountPaths = AccountPaths()) -> any UsageProvider {
        #if AGENTNOTCH_DEMO
        return DemoUsageProvider(id: slot.vendor, accountSlot: slot)
        #else
        if slot.isPrimary {
            switch slot.vendor {
            case .claude: return ClaudeOAuthProvider()
            case .codex: return CodexLocalProvider(renewal: CodexCLIRenewal(directory: nil))
            case .grokBuild: return GrokBuildProvider()
            case .antigravity: return AntigravityProvider()
            }
        }
        // The UUID is validated by AccountSlotID. The wrapper validates the directory again for every read.
        guard let directory = try? paths.location(for: slot) else {
            return IsolatedUsageProvider(slot: slot, paths: paths, provider: nil)
        }
        let authFile = directory.appendingPathComponent("auth.json")
        let provider: any UsageProvider
        switch slot.vendor {
        case .claude:
            let service = ClaudeOAuthStore.keychainService(forConfigDirectory: directory)
            Keychain.registerIsolatedClaudeService(service, for: slot)
            provider = ClaudeOAuthProvider(slot: slot, configDirectory: directory)
        case .codex:
            provider = CodexLocalProvider(slot: slot, authFileURL: authFile, renewal: CodexCLIRenewal(directory: directory))
        case .grokBuild:
            provider = GrokBuildProvider(authURL: authFile, renewal: GrokCLIRenewal(grokHome: directory), slot: slot)
        case .antigravity:
            provider = AntigravityProvider(slot: slot, isolatedDirectory: directory)
        }
        return IsolatedUsageProvider(slot: slot, paths: paths, provider: provider)
        #endif
    }

    private struct IsolatedUsageProvider: UsageProvider {
        let slot: AccountSlotID
        let paths: AccountPaths
        let provider: (any UsageProvider)?
        var id: ProviderID { slot.vendor }

        @concurrent
        func fetch() async throws -> ProviderSnapshot {
            guard let provider, (try? paths.directory(for: slot, create: false)) != nil else {
                throw UsageProviderError.needsAuth("Sign in to \(id.displayName) in Settings to update your usage")
            }
            return try await provider.fetch()
        }

        func currentAccountBinding() -> AccountBindingCheck {
            guard let provider, (try? paths.directory(for: slot, create: false)) != nil else {
                return .key(nil)
            }
            return provider.currentAccountBinding()
        }

        func resetManualBackoff() {
            provider?.resetManualBackoff()
        }
    }
}

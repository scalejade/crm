import type { OperationDef, ProviderAdapter } from '../types.ts'
import { apify } from './apify.ts'
import { apollo } from './apollo.ts'
import { instantly } from './instantly.ts'

const planned = (provider: string, name: string, summary: string): ProviderAdapter => ({
  provider, name, status: 'planned', summary, credentialFields: [], operations: [],
  test: async () => ({ ok: false, capabilities: {}, missingScopes: [], errorKind: 'provider_error', error: 'adapter not installed yet' }),
})

/** Installed adapters. A new provider protocol needs a reviewed adapter added here. */
export const ADAPTERS: Record<string, ProviderAdapter> = {
  apify, apollo, instantly,
  hunter: planned('hunter', 'Hunter.io', 'Discover and verify business emails (P1).'),
  google_maps: planned('google_maps', 'Google Maps', 'Discover local businesses (P1).'),
  reddit: planned('reddit', 'Reddit', 'Public requests for vendors through approved access (P1).'),
}

export function getAdapter(provider: string): ProviderAdapter | undefined {
  return ADAPTERS[provider]
}

export function getOperation(key: string): { adapter: ProviderAdapter; op: OperationDef } | undefined {
  const adapter = ADAPTERS[key.split('.')[0]]
  const op = adapter?.operations.find(o => o.key === key)
  return adapter && op ? { adapter, op } : undefined
}

import { ProviderError, type ExecContext, type NormalizedItem, type ProviderAdapter } from '../types.ts'
import { domainOf, requestJson, str } from '../http.ts'

// Instantly API v2, read-only: list lead lists and read leads from lists the admin
// permits. There is deliberately no campaign, send or enroll operation.
const BASE = 'https://api.instantly.ai/api/v2'
const headers = (c: ExecContext['credentials']) => ({ authorization: `Bearer ${c.api_key}`, 'content-type': 'application/json' })

type Lead = Record<string, unknown> & { payload?: Record<string, unknown> }

function leadItem(l: Lead): NormalizedItem | null {
  const id = str(l.id)
  if (!id) return null
  const email = str(l.email)
  const p = l.payload ?? {}
  return {
    source_item_id: id,
    source: { provider: 'instantly', record_id: id, url: null },
    company: { name: str(l.company_name), domain: domainOf(l.company_domain) ?? domainOf(l.website) ?? (email ? domainOf(email.split('@')[1]) : null) },
    contact: {
      name: [str(l.first_name), str(l.last_name)].filter(Boolean).join(' ') || null,
      title: str(l.job_title) ?? str(p.jobTitle) ?? str(p.title),
      email, email_status: str(l.verification_status) ?? null,
      linkedin_url: str(l.linkedin_url) ?? str(p.linkedIn), phone: str(l.phone),
    },
    evidence: { kind: 'other', excerpt: 'Imported from an Instantly lead list', url: null },
    extra: { list_id: str(l.list_id) },
  }
}

export const instantly: ProviderAdapter = {
  provider: 'instantly',
  name: 'Instantly',
  status: 'available',
  summary: 'Read permitted lead lists (read-only; no campaigns or sending).',
  credentialFields: [{ name: 'api_key', label: 'API key (v2)', secret: true, help: 'Instantly → Settings → Integrations → API keys. Read scopes for lead lists and leads are enough.' }],

  async test(c, fetchFn) {
    let identifier: string | null = null
    try {
      const ws = await requestJson<{ name?: string; id?: string }>(fetchFn, `${BASE}/workspaces/current`, { headers: headers(c), secrets: [c.api_key] })
      identifier = ws.name ?? ws.id ?? null
    } catch (e) {
      const err = e as ProviderError
      // A scoped key may not read the workspace; fall through to the list probes.
      if (err.kind !== 'missing_entitlement') {
        return { ok: false, capabilities: {}, missingScopes: [], errorKind: err.kind, error: err.message }
      }
    }
    const caps: Record<string, { available: boolean; reason?: string }> = {}
    const missing: string[] = []
    const probe = async (op: string, scope: string, fn: () => Promise<unknown>) => {
      try { await fn(); caps[op] = { available: true } } catch (e) {
        const err = e as ProviderError
        if (err.kind === 'invalid_credentials') throw err
        caps[op] = { available: false, reason: err.kind === 'missing_entitlement' ? `API key lacks ${scope}` : err.message }
        if (err.kind === 'missing_entitlement') missing.push(scope)
      }
    }
    try {
      await probe('instantly.list_lead_lists', 'lead_lists:read', () =>
        requestJson(fetchFn, `${BASE}/lead-lists?limit=1`, { headers: headers(c), secrets: [c.api_key] }))
      await probe('instantly.read_list_leads', 'leads:read', () =>
        requestJson(fetchFn, `${BASE}/leads/list`, { method: 'POST', headers: headers(c), body: JSON.stringify({ limit: 1 }), secrets: [c.api_key] }))
    } catch (e) {
      const err = e as ProviderError
      return { ok: false, capabilities: caps, missingScopes: missing, errorKind: err.kind, error: err.message }
    }
    return { ok: true, identifier, plan: null, capabilities: caps, missingScopes: missing }
  },

  operations: [
    {
      key: 'instantly.list_lead_lists',
      label: 'List lead lists',
      description: 'Names and ids of the lead lists in the workspace.',
      category: 'list_access',
      costUnit: 'credits',
      defaultCost: { perRun: 0, perResult: 0 },
      inputSchema: { type: 'object', properties: {} },
      readOnly: true,
      async execute(ctx) {
        const r = await requestJson<{ items?: Record<string, unknown>[] }>(ctx.fetch, `${BASE}/lead-lists?limit=100`,
          { headers: headers(ctx.credentials), secrets: [ctx.credentials.api_key] })
        return { items: (r.items ?? []).slice(0, ctx.tool.max_results) }
      },
      map: raw => {
        const l = raw as Record<string, unknown>
        const id = str(l.id)
        return id ? { source_item_id: id, source: { provider: 'instantly', record_id: id }, extra: { list_id: id, name: str(l.name) } } : null
      },
    },
    {
      key: 'instantly.read_list_leads',
      label: 'Read leads from a list',
      description: 'Leads from one permitted list. These are imported contacts, not newly discovered prospects.',
      category: 'list_access',
      costUnit: 'credits',
      defaultCost: { perRun: 0, perResult: 0 },
      inputSchema: { type: 'object', properties: { list_id: { type: 'string', maxLength: 64, description: 'Lead list id' } }, required: ['list_id'] },
      readOnly: true,
      async execute(ctx) {
        const items: unknown[] = []
        let cursor: string | undefined
        while (items.length < ctx.tool.max_results) {
          const r = await requestJson<{ items?: unknown[]; next_starting_after?: string }>(ctx.fetch, `${BASE}/leads/list`, {
            method: 'POST', headers: headers(ctx.credentials), secrets: [ctx.credentials.api_key],
            body: JSON.stringify({ list_id: ctx.args.list_id, limit: Math.min(100, ctx.tool.max_results - items.length), starting_after: cursor }),
          })
          items.push(...(r.items ?? []))
          if (!r.next_starting_after || !(r.items ?? []).length) break
          cursor = r.next_starting_after
        }
        return { items: items.slice(0, ctx.tool.max_results) }
      },
      map: raw => leadItem(raw as Lead),
    },
  ],
}

void ProviderError

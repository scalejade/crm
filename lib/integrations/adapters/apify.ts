import { ProviderError, type ExecContext, type NormalizedItem, type ProviderAdapter, type ProviderRunStatus } from '../types.ts'
import { domainOf, getPath, requestJson, str } from '../http.ts'

// Apify REST API v2. Admins register approved Actors or saved tasks as tools; agents
// only supply the inputs the tool's schema allows. Runs are asynchronous and capped on
// the provider side with maxItems, timeout and maxTotalChargeUsd.
const BASE = 'https://api.apify.com/v2'

const headers = (c: ExecContext['credentials']) => ({ authorization: `Bearer ${c.token}`, 'content-type': 'application/json' })
/** "username/actor-name" → "username~actor-name" (Apify path form). */
const resourcePath = (id: string) => encodeURIComponent(id.replace('/', '~'))

const STATUS: Record<string, ProviderRunStatus> = {
  READY: 'running', RUNNING: 'running', 'TIMING-OUT': 'running', ABORTING: 'running',
  SUCCEEDED: 'succeeded', FAILED: 'failed', 'TIMED-OUT': 'timed_out', ABORTED: 'aborted',
}

/** Map one dataset item with the tool's output mapping (normalized field → dot path). */
function mapItem(raw: unknown, ctx: ExecContext): NormalizedItem | null {
  const m = ctx.tool.output_mapping ?? {}
  const pick = (field: string) => (m[field] ? getPath(raw, m[field]) : undefined)
  const url = str(pick('source.url'))
  const name = str(pick('company.name'))
  const domain = domainOf(pick('company.domain')) ?? domainOf(pick('company.website'))
  const recordId = str(pick('source.record_id')) ?? url ?? (domain ? `domain:${domain}` : name ? `name:${name.toLowerCase()}` : null)
  if (!recordId) return null
  return {
    source_item_id: recordId,
    source: { provider: 'apify', record_id: recordId, url },
    company: {
      name, domain, country: str(pick('company.country')), industry: str(pick('company.industry')),
      size: str(pick('company.size')), linkedin_url: str(pick('company.linkedin_url')),
    },
    contact: {
      name: str(pick('contact.name')), title: str(pick('contact.title')), email: str(pick('contact.email')),
      email_status: str(pick('contact.email_status')), linkedin_url: str(pick('contact.linkedin_url')), phone: str(pick('contact.phone')),
    },
    evidence: {
      kind: str(pick('evidence.kind')) ?? 'directory',
      excerpt: str(pick('evidence.excerpt')),
      url: str(pick('evidence.url')) ?? url,
      published_at: str(pick('evidence.published_at')),
    },
  }
}

export const apify: ProviderAdapter = {
  provider: 'apify',
  name: 'Apify',
  status: 'available',
  summary: 'Run approved Actors or saved tasks and read their datasets to discover prospects.',
  credentialFields: [{ name: 'token', label: 'API token', secret: true, placeholder: 'apify_api_…', help: 'Apify Console → Settings → API & Integrations' }],

  async test(c, fetchFn) {
    try {
      const me = await requestJson<{ data: { username?: string; plan?: { id?: string } } }>(
        fetchFn, `${BASE}/users/me`, { headers: headers(c), secrets: [c.token] })
      return {
        ok: true, identifier: me.data?.username ?? null, plan: me.data?.plan?.id ?? null,
        capabilities: { 'apify.run': { available: true } }, missingScopes: [],
      }
    } catch (e) {
      const err = e as ProviderError
      return { ok: false, capabilities: { 'apify.run': { available: false, reason: err.message } }, missingScopes: [], errorKind: err.kind, error: err.message }
    }
  },

  async checkResource(c, kind, id, fetchFn) {
    try {
      const r = await requestJson<{ data: { name?: string; title?: string } }>(
        fetchFn, `${BASE}/${kind === 'task' ? 'actor-tasks' : 'acts'}/${resourcePath(id)}`, { headers: headers(c), secrets: [c.token] })
      return { ok: true, title: r.data?.title ?? r.data?.name }
    } catch (e) {
      return { ok: false, error: (e as Error).message }
    }
  },

  operations: [{
    key: 'apify.run',
    label: 'Run an approved Actor or saved task',
    description: 'Starts the configured Actor/task with validated input, waits for it and maps the dataset to prospects.',
    category: 'company_discovery',
    costUnit: 'USD',
    defaultCost: { perRun: 0, perResult: 0 },
    inputSchema: { type: 'object', properties: {} },
    needsResource: true,
    readOnly: true,

    async start(ctx) {
      const { tool, credentials: c } = ctx
      if (!tool.resource_id || !tool.resource_kind) throw new ProviderError('invalid_input', 'tool has no Actor or task configured')
      const qs = new URLSearchParams({ timeout: String(tool.timeout_seconds), maxItems: String(tool.max_results) })
      if (tool.max_cost_per_run != null) qs.set('maxTotalChargeUsd', String(tool.max_cost_per_run))
      const path = tool.resource_kind === 'task' ? 'actor-tasks' : 'acts'
      const r = await requestJson<{ data: { id: string; status: string; defaultDatasetId?: string } }>(
        ctx.fetch, `${BASE}/${path}/${resourcePath(tool.resource_id)}/runs?${qs}`,
        { method: 'POST', headers: headers(c), body: JSON.stringify(ctx.args), secrets: [c.token] })
      return { providerRunId: r.data.id, datasetId: r.data.defaultDatasetId ?? null, status: STATUS[r.data.status] ?? 'running' }
    },

    async poll(ctx, runId) {
      const r = await requestJson<{ data: { status: string; defaultDatasetId?: string; usageTotalUsd?: number; statusMessage?: string } }>(
        ctx.fetch, `${BASE}/actor-runs/${encodeURIComponent(runId)}`, { headers: headers(ctx.credentials), secrets: [ctx.credentials.token] })
      return {
        status: STATUS[r.data.status] ?? 'running',
        datasetId: r.data.defaultDatasetId ?? null,
        cost: typeof r.data.usageTotalUsd === 'number' ? r.data.usageTotalUsd : null,
        message: r.data.statusMessage,
      }
    },

    async fetchPage(ctx, datasetId, offset, limit) {
      const qs = new URLSearchParams({ offset: String(offset), limit: String(limit), clean: 'true', format: 'json' })
      const items = await requestJson<unknown[]>(
        ctx.fetch, `${BASE}/datasets/${encodeURIComponent(datasetId)}/items?${qs}`,
        { headers: headers(ctx.credentials), secrets: [ctx.credentials.token] })
      return Array.isArray(items) ? items : []
    },

    async abort(ctx, runId) {
      await requestJson(ctx.fetch, `${BASE}/actor-runs/${encodeURIComponent(runId)}/abort`,
        { method: 'POST', headers: headers(ctx.credentials), secrets: [ctx.credentials.token] })
    },

    map: mapItem,
  }],
}

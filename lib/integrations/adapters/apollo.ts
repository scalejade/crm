import { ProviderError, type ExecContext, type NormalizedItem, type ProviderAdapter } from '../types.ts'
import { domainOf, requestJson, str } from '../http.ts'

// Apollo.io REST API. Search finds companies and decision-makers; enrichment reveals a
// business email for one person (costs credits). Read-only: nothing here sends messages
// or adds contacts to sequences.
const BASE = 'https://api.apollo.io/api/v1'
const headers = (c: ExecContext['credentials']) => ({
  'x-api-key': c.api_key, 'content-type': 'application/json', accept: 'application/json', 'cache-control': 'no-cache',
})
const perPage = (ctx: ExecContext) => Math.max(1, Math.min(100, ctx.tool.max_results))

type Org = Record<string, unknown>
type Person = Record<string, unknown> & { organization?: Org }

function orgItem(o: Org): NormalizedItem | null {
  const id = str(o.id)
  if (!id) return null
  const domain = domainOf(o.primary_domain) ?? domainOf(o.website_url)
  const size = typeof o.estimated_num_employees === 'number' ? String(o.estimated_num_employees) : null
  return {
    source_item_id: id,
    source: { provider: 'apollo', record_id: id, url: str(o.website_url) },
    company: { name: str(o.name), domain, country: str(o.country), industry: str(o.industry), size, linkedin_url: str(o.linkedin_url) },
    evidence: {
      kind: 'directory',
      excerpt: [str(o.name), str(o.industry), size && `${size} employees`, str(o.country)].filter(Boolean).join(' · ') || null,
      url: str(o.website_url),
    },
  }
}

function personItem(p: Person): NormalizedItem | null {
  const id = str(p.id)
  if (!id) return null
  const org = p.organization ?? {}
  const email = str(p.email)
  return {
    source_item_id: id,
    source: { provider: 'apollo', record_id: id, url: str(p.linkedin_url) },
    company: { name: str(org.name), domain: domainOf(org.primary_domain) ?? domainOf(org.website_url), industry: str(org.industry), country: str(org.country) },
    contact: {
      name: str(p.name) ?? ([str(p.first_name), str(p.last_name)].filter(Boolean).join(' ') || null),
      title: str(p.title),
      // Apollo returns placeholders such as "email_not_unlocked@domain.com" until a contact is enriched.
      email: email && !email.startsWith('email_not_unlocked') ? email : null,
      email_status: str(p.email_status),
      linkedin_url: str(p.linkedin_url),
    },
    evidence: { kind: 'directory', excerpt: [str(p.title), str(org.name)].filter(Boolean).join(' at ') || null, url: str(p.linkedin_url) },
  }
}

const listOf = { type: 'array' as const, items: { type: 'string' as const, maxLength: 120 }, maxItems: 25 }

export const apollo: ProviderAdapter = {
  provider: 'apollo',
  name: 'Apollo',
  status: 'available',
  summary: 'Find companies and decision-makers; enrich a contact with a business email.',
  credentialFields: [{ name: 'api_key', label: 'API key', secret: true, help: 'Apollo → Settings → Integrations → API. A master key is needed for search.' }],

  async test(c, fetchFn) {
    const caps: Record<string, { available: boolean; reason?: string }> = {}
    try {
      const health = await requestJson<{ is_logged_in?: boolean }>(fetchFn, `${BASE}/auth/health`, { headers: headers(c), secrets: [c.api_key] })
      if (health.is_logged_in === false) {
        return { ok: false, capabilities: {}, missingScopes: [], errorKind: 'invalid_credentials', error: 'Apollo did not accept this API key' }
      }
    } catch (e) {
      const err = e as ProviderError
      return { ok: false, capabilities: {}, missingScopes: [], errorKind: err.kind, error: err.message }
    }
    // Probe each search endpoint with one row to tell a missing entitlement from a bad key.
    const probes: [string, string][] = [['apollo.search_companies', '/mixed_companies/search'], ['apollo.search_people', '/mixed_people/api_search']]
    const missing: string[] = []
    for (const [op, path] of probes) {
      try {
        await requestJson(fetchFn, `${BASE}${path}`, { method: 'POST', headers: headers(c), body: JSON.stringify({ page: 1, per_page: 1 }), secrets: [c.api_key] })
        caps[op] = { available: true }
      } catch (e) {
        const err = e as ProviderError
        caps[op] = { available: false, reason: err.kind === 'missing_entitlement' ? 'not included in this Apollo plan or key' : err.message }
        if (err.kind === 'missing_entitlement') missing.push(op)
      }
    }
    caps['apollo.enrich_person'] = { available: true, reason: 'not probed (each call spends credits)' }
    return { ok: true, identifier: null, plan: null, capabilities: caps, missingScopes: missing }
  },

  operations: [
    {
      key: 'apollo.search_companies',
      label: 'Search companies',
      description: 'Find companies by keywords, location and employee range. Returns name, domain, industry, size and country.',
      category: 'company_discovery',
      costUnit: 'credits',
      defaultCost: { perRun: 1, perResult: 0 },
      inputSchema: {
        type: 'object',
        properties: {
          keywords: { ...listOf, description: 'Industry or keyword tags, e.g. ["fintech", "banking"]' },
          locations: { ...listOf, description: 'Headquarters locations, e.g. ["Singapore", "Indonesia"]' },
          employee_ranges: { ...listOf, description: 'Ranges like "20,200" or "201,2000"' },
          page: { type: 'integer', minimum: 1, maximum: 100 },
        },
      },
      readOnly: true,
      async execute(ctx) {
        const a = ctx.args
        const r = await requestJson<{ organizations?: Org[]; accounts?: Org[] }>(ctx.fetch, `${BASE}/mixed_companies/search`, {
          method: 'POST', headers: headers(ctx.credentials), secrets: [ctx.credentials.api_key],
          body: JSON.stringify({
            q_organization_keyword_tags: a.keywords, organization_locations: a.locations,
            organization_num_employees_ranges: a.employee_ranges, page: a.page ?? 1, per_page: perPage(ctx),
          }),
        })
        return { items: [...(r.organizations ?? []), ...(r.accounts ?? [])] }
      },
      map: raw => orgItem(raw as Org),
    },
    {
      key: 'apollo.search_people',
      label: 'Search decision-makers',
      description: 'Find people by job title, seniority and company domain or location. Emails are not revealed (use enrichment).',
      category: 'company_discovery',
      costUnit: 'credits',
      defaultCost: { perRun: 0, perResult: 0 },
      inputSchema: {
        type: 'object',
        properties: {
          titles: { ...listOf, description: 'e.g. ["CTO", "Head of Engineering"]' },
          seniorities: { ...listOf, description: 'e.g. ["c_suite", "vp", "head"]' },
          domains: { ...listOf, description: 'Company domains, e.g. ["acmebank.sg"]' },
          locations: { ...listOf, description: 'Person locations' },
          page: { type: 'integer', minimum: 1, maximum: 100 },
        },
      },
      readOnly: true,
      async execute(ctx) {
        const a = ctx.args
        const r = await requestJson<{ people?: Person[] }>(ctx.fetch, `${BASE}/mixed_people/api_search`, {
          method: 'POST', headers: headers(ctx.credentials), secrets: [ctx.credentials.api_key],
          body: JSON.stringify({
            person_titles: a.titles, person_seniorities: a.seniorities, q_organization_domains_list: a.domains,
            person_locations: a.locations, page: a.page ?? 1, per_page: perPage(ctx),
          }),
        })
        return { items: r.people ?? [] }
      },
      map: raw => personItem(raw as Person),
    },
    {
      key: 'apollo.enrich_person',
      label: 'Enrich a contact',
      description: 'Reveal the business email for one person. Spends Apollo credits; never reveals personal emails.',
      category: 'contact_enrichment',
      costUnit: 'credits',
      defaultCost: { perRun: 0, perResult: 1 },
      inputSchema: {
        type: 'object',
        properties: {
          first_name: { type: 'string', maxLength: 80 }, last_name: { type: 'string', maxLength: 80 },
          name: { type: 'string', maxLength: 160 }, domain: { type: 'string', maxLength: 120 },
          organization_name: { type: 'string', maxLength: 160 }, email: { type: 'string', maxLength: 200 },
          linkedin_url: { type: 'string', maxLength: 300, format: 'uri' },
        },
      },
      readOnly: true,
      async execute(ctx) {
        const r = await requestJson<{ person?: Person }>(ctx.fetch, `${BASE}/people/match`, {
          method: 'POST', headers: headers(ctx.credentials), secrets: [ctx.credentials.api_key],
          body: JSON.stringify({ ...ctx.args, reveal_personal_emails: false, reveal_phone_number: false }),
        })
        return { items: r.person ? [r.person] : [] }
      },
      map: raw => personItem(raw as Person),
    },
  ],
}

export const __test = { orgItem, personItem }
void ProviderError

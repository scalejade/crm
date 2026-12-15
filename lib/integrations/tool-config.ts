import { ApiError } from '@/lib/api-v1'
import type { OperationDef } from './types.ts'

const CATEGORIES = ['company_discovery', 'contact_enrichment', 'technical_research', 'lead_qualification', 'list_access']
const NUM = ['max_results', 'timeout_seconds', 'max_concurrency', 'cost_per_run', 'cost_per_result', 'max_cost_per_run', 'daily_budget', 'monthly_budget'] as const

/** Validate admin-editable tool fields. Unknown keys are ignored. */
export function toolPatch(body: Record<string, unknown>, op: OperationDef, creating: boolean): Record<string, unknown> {
  const out: Record<string, unknown> = {}
  for (const k of ['name', 'description'] as const) if (k in body) out[k] = String(body[k]).slice(0, k === 'name' ? 80 : 600)
  if ('category' in body) {
    if (!CATEGORIES.includes(String(body.category))) throw new ApiError(422, `category must be one of ${CATEGORIES.join(', ')}`)
    out.category = body.category
  }
  if ('cost_unit' in body) {
    if (!['USD', 'credits'].includes(String(body.cost_unit))) throw new ApiError(422, 'cost_unit must be USD or credits')
    out.cost_unit = body.cost_unit
  }
  for (const k of NUM) {
    if (!(k in body)) continue
    const v = body[k]
    if (v === null || v === '') { out[k] = null; continue }
    const n = Number(v)
    if (!Number.isFinite(n) || n < 0) throw new ApiError(422, `${k} must be a non-negative number`)
    out[k] = n
  }
  if (op.needsResource) {
    if ('resource_kind' in body) {
      if (!['actor', 'task'].includes(String(body.resource_kind))) throw new ApiError(422, 'resource_kind must be actor or task')
      out.resource_kind = body.resource_kind
    }
    if ('resource_id' in body) out.resource_id = String(body.resource_id).trim()
    if (creating && out.max_cost_per_run == null) {
      throw new ApiError(422, 'Apify tools need a maximum cost per run (USD) so every run can be bounded')
    }
  }
  for (const k of ['input_schema', 'defaults', 'output_mapping'] as const) {
    if (!(k in body)) continue
    const v = body[k]
    if (v == null || typeof v !== 'object' || Array.isArray(v)) throw new ApiError(422, `${k} must be a JSON object`)
    out[k] = v
  }
  if ('input_schema' in out) {
    const s = out.input_schema as { type?: string; properties?: unknown }
    if (Object.keys(s).length && (s.type !== 'object' || typeof s.properties !== 'object')) {
      throw new ApiError(422, 'input_schema must be {"type":"object","properties":{…}}')
    }
  }
  if ('allowed_domains' in body) {
    if (!Array.isArray(body.allowed_domains)) throw new ApiError(422, 'allowed_domains must be a list')
    out.allowed_domains = body.allowed_domains.map(d => String(d).trim().toLowerCase()).filter(Boolean)
  }
  if ('simulation_fixture' in body) {
    if (!Array.isArray(body.simulation_fixture)) throw new ApiError(422, 'simulation_fixture must be a JSON list of provider items')
    out.simulation_fixture = body.simulation_fixture
  }
  if ('enabled' in body) out.enabled = body.enabled === true
  return out
}

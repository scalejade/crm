// Executes agent tool runs. The CRM owns this: it decrypts credentials, enforces grants
// and budgets (via crm.reserve_tool_run), calls the provider adapter, stores normalized
// results and reconciles spend. Agents only ever see run ids, states and results.
import { createHash } from 'node:crypto'
import { ApiError, db, dbError } from '@/lib/api-v1'
import { decryptCredentials } from './crypto.ts'
import { getOperation } from './adapters/index.ts'
import { InputError, validateArgs } from './schema.ts'
import { ProviderError, type ExecContext, type JsonSchema, type NormalizedItem, type OperationDef } from './types.ts'

/* eslint-disable @typescript-eslint/no-explicit-any */
type Row = Record<string, any>

const ACTIVE = ['reserved', 'launching', 'running'] as const
const PAGE = 200
/** Agents (besides the run's own agent) that may read any run: the accountable manager. */
const TEAM_READERS = ['nadia']

export const sha = (v: unknown) => createHash('sha256').update(stableJson(v)).digest('hex')
function stableJson(v: unknown): string {
  if (Array.isArray(v)) return `[${v.map(stableJson).join(',')}]`
  if (v && typeof v === 'object') {
    return `{${Object.keys(v as object).sort().map(k => `${JSON.stringify(k)}:${stableJson((v as Row)[k])}`).join(',')}}`
  }
  return JSON.stringify(v)
}

// ─── loading ────────────────────────────────────────────────────────────────

export async function loadTool(id: string): Promise<{ tool: Row; account: Row }> {
  const { data, error } = await db().from('agent_tools').select('*, integration_accounts(*)').eq('id', id).maybeSingle()
  if (error) throw dbError(error)
  if (!data) throw new ApiError(404, 'Tool not found')
  const { integration_accounts: account, ...tool } = data
  return { tool, account }
}

export function effectiveSchema(tool: Row, op: OperationDef): JsonSchema {
  const custom = tool.input_schema as JsonSchema
  return custom && custom.properties && Object.keys(custom.properties).length ? custom : op.inputSchema
}

async function credentialsFor(account: Row) {
  const { data, error } = await db().from('integration_secrets').select('ciphertext, key_version').eq('account_id', account.id).maybeSingle()
  if (error) throw dbError(error)
  if (!data) throw new ProviderError('invalid_credentials', 'no credentials stored for this account')
  return decryptCredentials(account.id, data.ciphertext, data.key_version)
}

function execContext(tool: Row, args: Row, credentials: Record<string, string>): ExecContext {
  return {
    credentials, args, fetch,
    tool: {
      resource_kind: tool.resource_kind, resource_id: tool.resource_id, max_results: tool.max_results,
      timeout_seconds: tool.timeout_seconds, max_cost_per_run: tool.max_cost_per_run == null ? null : Number(tool.max_cost_per_run),
      output_mapping: tool.output_mapping ?? {},
    },
  }
}

// ─── permissions ────────────────────────────────────────────────────────────

export async function grantFor(toolId: string, agent: string): Promise<Row | null> {
  const { data } = await db().from('tool_grants').select('*').eq('tool_id', toolId).eq('agent_key', agent).maybeSingle()
  return data ?? null
}

export async function assertRunAccess(run: Row, actor: string, isHumanAdmin: boolean) {
  if (isHumanAdmin) return
  if (run.agent_key === actor) {
    if (!(await grantFor(run.tool_id, actor))) throw new ApiError(403, 'Your access to this tool was revoked', { code: 'not_granted' })
    return
  }
  if (TEAM_READERS.includes(actor)) return
  throw new ApiError(403, 'This run belongs to another agent', { code: 'not_owner' })
}

/** Keep only the result fields the agent's grant allows (NULL = all). */
export function filterFields(item: Row, allowed: string[] | null): Row {
  if (!allowed) return item
  const out: Row = { source_item_id: item.source_item_id, source: item.source }
  for (const group of ['company', 'contact', 'evidence', 'extra']) {
    if (!item[group]) continue
    const kept: Row = {}
    for (const [k, v] of Object.entries(item[group])) {
      if (allowed.includes(`${group}.${k}`) || allowed.includes(`${group}.*`)) kept[k] = v
    }
    if (Object.keys(kept).length) out[group] = kept
  }
  return out
}

// ─── start ──────────────────────────────────────────────────────────────────

export interface StartInput {
  tool_id: string
  arguments?: Row
  task_ref?: string | null
  profile_id?: string | null
  prospecting_run_id?: string | null
  idempotency_key: string
}

export async function startRun(agent: string, input: StartInput): Promise<Row> {
  const { tool, account } = await loadTool(input.tool_id)
  const found = getOperation(tool.operation)
  if (!found) throw new ApiError(422, `Operation ${tool.operation} has no installed adapter`)
  const { op } = found

  let args: Row
  try {
    args = { ...validateArgs(input.arguments ?? {}, effectiveSchema(tool, op), tool.allowed_domains ?? []), ...(tool.defaults ?? {}) }
  } catch (e) {
    if (e instanceof InputError) throw new ApiError(422, e.message, { code: 'invalid_arguments' })
    throw e
  }

  // Never spend enrichment credits on a contact who opted out.
  if (op.category === 'contact_enrichment' && typeof args.email === 'string') {
    const { data: c } = await db().from('contacts').select('do_not_contact').eq('normalized_email', args.email.trim().toLowerCase()).maybeSingle()
    if (c?.do_not_contact) throw new ApiError(422, 'Contact has opted out; enrichment is blocked', { code: 'suppressed' })
  }

  // Maximum authorized charge, reserved before dispatch. null = cannot be bounded → blocked.
  const perRun = Number(tool.cost_per_run ?? 0)
  const perResult = Number(tool.cost_per_result ?? 0)
  let reserve: number | null
  if (tool.max_cost_per_run != null) reserve = Number(tool.max_cost_per_run)
  else if (op.needsResource) reserve = null // Apify compute cost needs an explicit cap
  else reserve = perRun + perResult * Number(tool.max_results)

  const hash = sha({ tool: tool.id, op: tool.operation, args, task: input.task_ref ?? null })
  const { data: run, error } = await db().rpc('reserve_tool_run', {
    p_tool: tool.id, p_agent: agent, p_idem: input.idempotency_key, p_hash: hash, p_args: args, p_reserve: reserve,
    p_task: input.task_ref ?? null, p_profile: input.profile_id ?? null, p_prospecting_run: input.prospecting_run_id ?? null,
  })
  if (error) throw toolError(error)
  void account
  // Launch now; a repeated request just returns (and advances) the original run.
  return advanceRun(run.id)
}

/** Map reservation errors to distinct, documented API errors. */
export function toolError(error: { code?: string; message: string }): ApiError {
  const map: Record<string, [number, string]> = {
    CB403: [403, 'not_granted'], CB423: [423, 'unavailable'], CB429: [429, 'limit_reached'],
    CB402: [402, 'budget_exhausted'], CB409: [409, 'idempotency_conflict'],
  }
  const m = map[error.code ?? '']
  if (m) return new ApiError(m[0], error.message, { code: m[1] })
  return dbError(error)
}

// ─── advance ────────────────────────────────────────────────────────────────

async function patchRun(id: string, patch: Row, whereStatus?: string): Promise<Row | null> {
  let q = db().from('tool_runs').update({ ...patch, updated_at: new Date().toISOString() }).eq('id', id)
  if (whereStatus) q = q.eq('status', whereStatus)
  const { data, error } = await q.select().maybeSingle()
  if (error) throw dbError(error)
  return data
}

async function getRun(id: string): Promise<Row> {
  const { data, error } = await db().from('tool_runs').select('*').eq('id', id).maybeSingle()
  if (error) throw dbError(error)
  if (!data) throw new ApiError(404, 'Run not found')
  return data
}

/**
 * Move a run forward one step. Safe to call repeatedly and concurrently: state changes
 * are compare-and-set on status, and results are deduplicated by (run, source item).
 */
export async function advanceRun(id: string): Promise<Row> {
  let run = await getRun(id)
  if (!ACTIVE.includes(run.status)) return run
  const { tool, account } = await loadTool(run.tool_id)
  const found = getOperation(tool.operation)
  if (!found) return (await patchRun(id, { status: 'failed', error_kind: 'provider_error', error: 'adapter not installed', actual_amount: 0, finished_at: new Date().toISOString() })) ?? run
  const { op } = found

  if (run.status === 'reserved') {
    // Recheck access on every dispatch: revocation blocks queued work immediately.
    const why = !tool.enabled ? 'tool disabled' : account.status !== 'active' ? `provider account ${account.status}`
      : !(await grantFor(tool.id, run.agent_key)) ? 'grant revoked' : null
    if (why) {
      return (await patchRun(id, { status: 'blocked', status_reason: why, actual_amount: 0, finished_at: new Date().toISOString() }, 'reserved')) ?? getRun(id)
    }
    const claimed = await patchRun(id, { status: 'launching', started_at: new Date().toISOString() }, 'reserved')
    if (!claimed) return getRun(id) // another request is launching it
    run = claimed

    if (run.simulated) {
      const ctx = execContext(tool, run.arguments, {})
      const raw = Array.isArray(tool.simulation_fixture) ? tool.simulation_fixture : []
      const items = raw.slice(0, tool.max_results).map(r => op.map(r, ctx)).filter(Boolean) as NormalizedItem[]
      const count = await storeItems(run, items, true)
      return (await patchRun(id, {
        status: 'succeeded', status_reason: 'simulated run — no provider was called', result_count: count,
        actual_amount: 0, finished_at: new Date().toISOString(),
      })) ?? getRun(id)
    }

    let ctx: ExecContext
    try {
      ctx = execContext(tool, run.arguments, await credentialsFor(account))
    } catch (e) {
      return fail(run, e, false)
    }

    if (op.execute) {
      try {
        const { items, cost } = await op.execute(ctx)
        const mapped = items.slice(0, tool.max_results).map(r => op.map(r, ctx)).filter(Boolean) as NormalizedItem[]
        const count = await storeItems(run, mapped, false)
        const actual = cost ?? Number(tool.cost_per_run ?? 0) + Number(tool.cost_per_result ?? 0) * mapped.length
        return (await patchRun(id, {
          status: 'succeeded', result_count: count, actual_amount: actual, finished_at: new Date().toISOString(),
          status_reason: count === 0 ? 'completed with zero matches' : null,
          ...(actual > Number(run.reserved_amount) ? { status_reason: 'actual cost exceeded the reservation' } : {}),
        })) ?? getRun(id)
      } catch (e) {
        // A timeout on a paid call may still have been charged: keep the reservation and escalate.
        const paid = Number(run.reserved_amount) > 0
        return fail(run, e, paid)
      }
    }

    try {
      const started = await op.start!(ctx)
      run = (await patchRun(id, {
        status: 'running', provider_run_id: started.providerRunId, provider_dataset_id: started.datasetId ?? null,
        provider_status: started.status,
      })) ?? run
    } catch (e) {
      // Never resubmit an uncertain launch: reconcile with the provider first.
      return fail(run, e, true)
    }
  }

  if (run.status === 'running' && op.poll) {
    let ctx: ExecContext
    try {
      ctx = execContext(tool, run.arguments, await credentialsFor(account))
    } catch (e) {
      return fail(run, e, true)
    }
    let p
    try {
      p = await op.poll(ctx, run.provider_run_id)
    } catch (e) {
      const err = e as ProviderError
      return (await patchRun(id, { error_kind: err.kind, error: `status check failed: ${err.message}` })) ?? run
    }
    if (p.status === 'running') return (await patchRun(id, { provider_status: 'running' })) ?? run

    // Terminal on the provider side: page through the dataset from the checkpoint.
    const datasetId = p.datasetId ?? run.provider_dataset_id
    let offset = Number(run.checkpoint?.offset ?? 0)
    let complete = true
    if (datasetId && op.fetchPage) {
      while (offset < tool.max_results) {
        let page: unknown[]
        try {
          page = await op.fetchPage(ctx, datasetId, offset, Math.min(PAGE, tool.max_results - offset))
        } catch {
          complete = false
          break
        }
        if (!page.length) break
        const mapped = page.map(r => op.map(r, ctx)).filter(Boolean) as NormalizedItem[]
        await storeItems(run, mapped, false)
        offset += page.length
        await patchRun(id, { checkpoint: { ...run.checkpoint, offset } })
        if (page.length < PAGE) break
      }
    }
    const { count } = await db().from('tool_run_results').select('id', { count: 'exact', head: true }).eq('run_id', id)
    const actual = p.cost ?? Number(run.reserved_amount)
    const status = p.status === 'succeeded' && complete ? 'succeeded' : (count ?? 0) > 0 ? 'partial' : 'failed'
    return (await patchRun(id, {
      status, provider_status: p.status, provider_dataset_id: datasetId, result_count: count ?? 0,
      actual_amount: actual, finished_at: new Date().toISOString(),
      status_reason: !complete ? 'results could not be fully retrieved; retry the run status to resume'
        : p.status !== 'succeeded' ? `provider run ${p.status}${p.message ? `: ${p.message}` : ''}`
        : (count ?? 0) === 0 ? 'completed with zero matches' : null,
    })) ?? getRun(id)
  }
  return run
}

async function fail(run: Row, e: unknown, uncertainIfNetwork: boolean): Promise<Row> {
  const err = e instanceof ProviderError ? e : new ProviderError('provider_error', e instanceof Error ? e.message : 'unknown error')
  const uncertain = uncertainIfNetwork && err.kind === 'network'
  return (await patchRun(run.id, uncertain
    ? { status: 'uncertain', error_kind: err.kind, error: err.message, status_reason: 'launch outcome unknown; an admin must reconcile before any retry' }
    : { status: 'failed', error_kind: err.kind, error: err.message, actual_amount: 0, finished_at: new Date().toISOString() })) ?? run
}

// ─── results ────────────────────────────────────────────────────────────────

/** Store normalized items with how they relate to existing CRM records. */
async function storeItems(run: Row, items: NormalizedItem[], simulated: boolean): Promise<number> {
  if (items.length) {
    const matches = await matchCrm(items)
    const rows = items.map((it, i) => ({
      run_id: run.id, source_item_id: it.source_item_id,
      item: simulated ? { ...it, source: { ...it.source, simulated: true } } : it,
      crm_match: matches[i],
    }))
    const { error } = await db().from('tool_run_results').upsert(rows, { onConflict: 'run_id,source_item_id', ignoreDuplicates: true })
    if (error) throw dbError(error)
  }
  const { count } = await db().from('tool_run_results').select('id', { count: 'exact', head: true }).eq('run_id', run.id)
  await patchRun(run.id, { result_count: count ?? 0 })
  return count ?? 0
}

/** new | existing_company | existing_contact | existing_lead | suppressed, per item. */
async function matchCrm(items: NormalizedItem[]): Promise<Row[]> {
  const client = db()
  const emails = [...new Set(items.map(i => i.contact?.email?.toLowerCase()).filter(Boolean))] as string[]
  const domains = [...new Set(items.map(i => i.company?.domain?.toLowerCase()).filter(Boolean))] as string[]
  const sources = items.map(i => `${i.source.provider}|${i.source.record_id}`)
  const [contacts, companies, leadsByDomain, leadsBySource] = await Promise.all([
    emails.length ? client.from('contacts').select('id, normalized_email, do_not_contact, company_id').in('normalized_email', emails) : { data: [] },
    domains.length ? client.from('companies').select('id, normalized_domain').in('normalized_domain', domains) : { data: [] },
    domains.length ? client.from('leads').select('id, opportunity_key, status').in('opportunity_key', domains.map(d => `${d}|`)) : { data: [] },
    items.length ? client.from('leads').select('id, source_name, source_external_id').in('source_external_id', items.map(i => i.source.record_id)) : { data: [] },
  ])
  return items.map((it, i) => {
    const email = it.contact?.email?.toLowerCase()
    const domain = it.company?.domain?.toLowerCase()
    const contact = (contacts.data ?? []).find((c: Row) => c.normalized_email === email)
    const company = (companies.data ?? []).find((c: Row) => c.normalized_domain === domain)
    const lead = (leadsBySource.data ?? []).find((l: Row) => `${l.source_name}|${l.source_external_id}` === sources[i])
      ?? (leadsByDomain.data ?? []).find((l: Row) => l.opportunity_key === `${domain}|`)
    const status = contact?.do_not_contact ? 'suppressed' : lead ? 'existing_lead' : contact ? 'existing_contact' : company ? 'existing_company' : 'new'
    return { status, contact_id: contact?.id ?? null, company_id: company?.id ?? null, lead_id: lead?.id ?? null }
  })
}

export async function readResults(run: Row, agent: string | null, cursor: number, limit: number) {
  const grant = agent ? await grantFor(run.tool_id, agent) : null
  const allowed: string[] | null = grant?.allowed_fields ?? null
  const { data, error } = await db().from('tool_run_results').select('id, source_item_id, item, crm_match, lead_id')
    .eq('run_id', run.id).gt('id', cursor).order('id').limit(limit + 1)
  if (error) throw dbError(error)
  const rows = data ?? []
  const page = rows.slice(0, limit)
  return {
    simulated: run.simulated,
    items: page.map((r: Row) => ({ ...filterFields(r.item, allowed), crm_match: r.crm_match, lead_id: r.lead_id })),
    next_cursor: rows.length > limit ? page[page.length - 1].id : null,
  }
}

// ─── cancel ─────────────────────────────────────────────────────────────────

export async function cancelRun(id: string): Promise<Row> {
  const run = await getRun(id)
  if (!ACTIVE.includes(run.status) && run.status !== 'uncertain') {
    throw new ApiError(409, `Run already ${run.status}`, { code: 'not_cancellable' })
  }
  if (run.status === 'reserved') {
    return (await patchRun(id, { status: 'cancelled', actual_amount: 0, finished_at: new Date().toISOString() }, 'reserved')) ?? getRun(id)
  }
  const { tool, account } = await loadTool(run.tool_id)
  const op = getOperation(tool.operation)?.op
  let actual: number | null = null
  if (run.provider_run_id && op?.abort && !run.simulated) {
    const ctx = execContext(tool, run.arguments, await credentialsFor(account))
    try { await op.abort(ctx, run.provider_run_id) } catch { /* reported below */ }
    try { actual = (await op.poll!(ctx, run.provider_run_id)).cost ?? null } catch { /* unknown */ }
  }
  return (await patchRun(id, {
    status: 'cancelled', finished_at: new Date().toISOString(),
    actual_amount: actual ?? Number(run.reserved_amount),
    status_reason: actual == null ? 'cancelled; cost so far unknown, reservation kept until reconciled' : 'cancelled by request',
  })) ?? getRun(id)
}

/** Advance every active run (called on a schedule by the agent service). */
export async function processActiveRuns(limit = 20) {
  const { data } = await db().from('tool_runs').select('id').in('status', ['reserved', 'running']).order('updated_at').limit(limit)
  const out: Row[] = []
  for (const r of data ?? []) {
    try { out.push(await advanceRun(r.id)) } catch (e) { out.push({ id: r.id, error: (e as Error).message }) }
  }
  return out
}

/** Public, credential-free view of a run. */
export function publicRun(r: Row): Row {
  return {
    id: r.id, tool_id: r.tool_id, agent_key: r.agent_key, task_ref: r.task_ref, profile_id: r.profile_id,
    prospecting_run_id: r.prospecting_run_id, status: r.status, status_reason: r.status_reason, simulated: r.simulated,
    provider_run_id: r.provider_run_id, result_count: r.result_count,
    cost: { unit: r.cost_unit, reserved: Number(r.reserved_amount), actual: r.actual_amount == null ? null : Number(r.actual_amount) },
    error: r.error ? { kind: r.error_kind, message: r.error } : null,
    created_at: r.created_at, started_at: r.started_at, finished_at: r.finished_at,
  }
}

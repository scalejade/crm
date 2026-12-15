// Admin-side helpers: connection tests, credential storage, sanitized views.
import { ApiError, audit, db, dbError, type Caller } from '@/lib/api-v1'
import { encryptCredentials, decryptCredentials, maskSecret } from './crypto.ts'
import { ADAPTERS, getAdapter, getOperation } from './adapters/index.ts'
import { effectiveSchema } from './engine.ts'
import type { Credentials, TestResult } from './types.ts'

/* eslint-disable @typescript-eslint/no-explicit-any */
type Row = Record<string, any>

export function requireAdmin(caller: Caller): asserts caller is Extract<Caller, { kind: 'human' }> {
  if (caller.kind !== 'human' || !caller.canApprove) throw new ApiError(403, 'Only a CRM admin can manage integrations')
}

/** Validate credential fields for a provider. Unknown fields are dropped. */
export function cleanCredentials(provider: string, input: unknown): Credentials {
  const adapter = getAdapter(provider)
  if (!adapter || adapter.status !== 'available') throw new ApiError(422, `${provider} is not available yet`)
  const src = (input && typeof input === 'object' ? input : {}) as Record<string, unknown>
  const out: Credentials = {}
  for (const f of adapter.credentialFields) {
    const v = typeof src[f.name] === 'string' ? (src[f.name] as string).trim() : ''
    if (!v) throw new ApiError(422, `${f.label} is required`)
    out[f.name] = v
  }
  return out
}

export async function runTest(provider: string, creds: Credentials): Promise<TestResult> {
  const adapter = getAdapter(provider)!
  try {
    return await adapter.test(creds, fetch)
  } catch (e) {
    return { ok: false, capabilities: {}, missingScopes: [], errorKind: 'provider_error', error: (e as Error).message }
  }
}

/** Persist a test outcome on the account (never the credential). */
export async function recordTest(accountId: string, creds: Credentials, provider: string, t: TestResult, keepStatus = false) {
  const secretField = getAdapter(provider)!.credentialFields.find(f => f.secret)?.name
  const patch: Row = {
    last_test_at: new Date().toISOString(), last_test_ok: t.ok,
    last_test_error_kind: t.ok ? null : t.errorKind ?? 'provider_error', last_test_error: t.ok ? null : t.error ?? null,
    capabilities: t.capabilities, missing_scopes: t.missingScopes, plan: t.plan ?? null,
    masked_identifier: t.identifier ?? (secretField ? maskSecret(creds[secretField]) : null),
    updated_at: new Date().toISOString(),
  }
  if (!keepStatus) patch.status = t.ok ? 'active' : 'error'
  const { error } = await db().from('integration_accounts').update(patch).eq('id', accountId)
  if (error) throw dbError(error)
}

export async function storeCredentials(accountId: string, creds: Credentials) {
  const { ciphertext, keyVersion } = encryptCredentials(accountId, creds)
  const { error } = await db().from('integration_secrets')
    .upsert({ account_id: accountId, ciphertext, key_version: keyVersion, updated_at: new Date().toISOString() })
  if (error) throw dbError(error)
  await db().from('integration_accounts').update({ credential_set: true, key_version: keyVersion }).eq('id', accountId)
}

export async function loadCredentials(accountId: string): Promise<Credentials | null> {
  const { data } = await db().from('integration_secrets').select('ciphertext, key_version').eq('account_id', accountId).maybeSingle()
  return data ? decryptCredentials(accountId, data.ciphertext, data.key_version) : null
}

export function auditAdmin(caller: Caller, entity: string, id: string, action: string, changes?: Row) {
  // Secret values never reach the audit trail.
  const safe = changes ? JSON.parse(JSON.stringify(changes, (k, v) => (k === 'credentials' ? '[redacted]' : v))) : undefined
  return audit(caller, entity, id, action, safe)
}

/** Everything the Settings → Integrations screen needs, without secrets. */
export async function adminOverview() {
  const client = db()
  const [accounts, tools, grants, runs, profiles, pruns, agents] = await Promise.all([
    client.from('integration_accounts').select('*').neq('status', 'removed').order('created_at'),
    client.from('agent_tools').select('*').order('created_at'),
    client.from('tool_grants').select('*'),
    client.from('tool_runs').select('id, tool_id, account_id, agent_key, status, status_reason, simulated, cost_unit, reserved_amount, actual_amount, result_count, provider_run_id, error_kind, error, created_at, finished_at')
      .order('created_at', { ascending: false }).limit(100),
    client.from('prospecting_profiles').select('*').order('created_at'),
    client.from('prospecting_runs').select('*').order('created_at', { ascending: false }).limit(50),
    client.from('team_members').select('key, display_name, kind, active').eq('kind', 'agent').order('key'),
  ])
  for (const r of [accounts, tools, grants, runs, profiles, pruns, agents]) if (r.error) throw dbError(r.error)
  const providers = Object.values(ADAPTERS).map(a => ({
    provider: a.provider, name: a.name, status: a.status, summary: a.summary,
    credential_fields: a.credentialFields.map(f => ({ name: f.name, label: f.label, secret: f.secret, placeholder: f.placeholder, help: f.help })),
    operations: a.operations.map(o => ({
      key: o.key, label: o.label, description: o.description, category: o.category, cost_unit: o.costUnit,
      default_cost: o.defaultCost, needs_resource: !!o.needsResource, input_schema: o.inputSchema,
    })),
  }))
  const spend = await spendSummary()
  return {
    providers,
    accounts: accounts.data,
    tools: (tools.data ?? []).map((t: Row) => ({ ...t, grants: (grants.data ?? []).filter((g: Row) => g.tool_id === t.id) })),
    runs: runs.data, profiles: profiles.data, prospecting_runs: pruns.data, agents: agents.data, spend,
  }
}

/** Spend per account / tool / unit for today and this month (Asia/Jakarta). */
export async function spendSummary(from?: string, to?: string) {
  const tz = 'Asia/Jakarta'
  const now = new Date()
  const local = new Date(now.toLocaleString('en-US', { timeZone: tz }))
  const offset = now.getTime() - local.getTime()
  const day0 = new Date(new Date(local.getFullYear(), local.getMonth(), local.getDate()).getTime() + offset).toISOString()
  const mon0 = new Date(new Date(local.getFullYear(), local.getMonth(), 1).getTime() + offset).toISOString()
  let q = db().from('tool_runs')
    .select('id, tool_id, account_id, agent_key, status, simulated, cost_unit, reserved_amount, actual_amount, result_count, created_at, finished_at, provider_run_id')
    .gte('created_at', from ?? mon0).order('created_at', { ascending: false }).limit(2000)
  if (to) q = q.lte('created_at', to)
  const { data, error } = await q
  if (error) throw dbError(error)
  const committed = (r: Row) => ['reserved', 'launching', 'running', 'uncertain'].includes(r.status)
    ? Math.max(Number(r.reserved_amount), Number(r.actual_amount ?? 0)) : Number(r.actual_amount ?? 0)
  const sum = (rows: Row[], key: 'account_id' | 'tool_id') => {
    const out: Record<string, Record<string, { today: number; period: number; runs: number }>> = {}
    for (const r of rows) {
      if (r.simulated) continue
      const g = (out[r[key]] ??= {})
      const u = (g[r.cost_unit] ??= { today: 0, period: 0, runs: 0 })
      u.period += committed(r); u.runs += 1
      if (r.created_at >= day0) u.today += committed(r)
    }
    return out
  }
  const rows = data ?? []
  return { since: from ?? mon0, day_start: day0, by_account: sum(rows, 'account_id'), by_tool: sum(rows, 'tool_id'), runs: rows }
}

/** Agent-facing tool description (no account ids, Actor ids or credentials). */
export function agentToolView(t: Row, account: Row, grant: Row, spend?: Record<string, { today: number; period: number }>) {
  const op = getOperation(t.operation)?.op
  const used = spend?.[t.cost_unit] ?? { today: 0, period: 0 }
  return {
    id: t.id, name: t.name, description: t.description, category: t.category, operation: t.operation,
    provider: account.provider, simulated: account.mode === 'simulated',
    input_schema: op ? effectiveSchema(t, op) : t.input_schema,
    fixed_inputs: Object.keys(t.defaults ?? {}),
    limits: { max_results: t.max_results, timeout_seconds: t.timeout_seconds, max_concurrency: t.max_concurrency },
    cost: {
      unit: t.cost_unit, per_run: Number(t.cost_per_run), per_result: Number(t.cost_per_result),
      max_per_run: t.max_cost_per_run == null ? null : Number(t.max_cost_per_run),
      remaining_today: t.daily_budget == null ? null : Math.max(0, Number(t.daily_budget) - used.today),
      remaining_month: t.monthly_budget == null ? null : Math.max(0, Number(t.monthly_budget) - used.period),
    },
    allowed_fields: grant.allowed_fields ?? null,
  }
}

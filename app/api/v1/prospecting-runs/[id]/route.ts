import type { NextRequest } from 'next/server'
import { authenticate, audit, db, dbError, readJson, route, ApiError } from '@/lib/api-v1'

const FINAL = ['completed', 'partial', 'blocked', 'failed'] as const

/**
 * Report a prospecting run's outcome. summary: { sources_searched, unique_candidates,
 * duplicates, qualified, spend, shortfalls, failures, coverage_warnings, next_steps }.
 * A completed search with zero matches is "completed" with qualified = 0; blocked or
 * incomplete coverage is "blocked" or "partial".
 */
export async function PATCH(req: NextRequest, ctx: RouteContext<'/api/v1/prospecting-runs/[id]'>) {
  const { id } = await ctx.params
  return route('prospecting_runs.report', async () => {
    const caller = await authenticate(req)
    if (caller.kind !== 'service') throw new ApiError(403, 'Agent service token required')
    const body = await readJson(req)
    if (!FINAL.includes(body.status as (typeof FINAL)[number])) throw new ApiError(422, `status must be one of ${FINAL.join(', ')}`)
    if (!body.summary || typeof body.summary !== 'object') throw new ApiError(422, 'summary object is required')
    const { data: cur } = await db().from('prospecting_runs').select('*, prospecting_profiles(accountable_key)').eq('id', id).maybeSingle()
    if (!cur) throw new ApiError(404, 'Prospecting run not found')
    if (cur.claimed_by !== caller.actor && cur.prospecting_profiles?.accountable_key !== caller.actor) {
      throw new ApiError(403, 'Only the claiming agent or the accountable manager can report this run')
    }
    const { data, error } = await db().from('prospecting_runs')
      .update({ status: body.status, summary: body.summary, finished_at: new Date().toISOString() })
      .eq('id', id).select().single()
    if (error) throw dbError(error)
    await audit(caller, 'prospecting_run', id, 'report', { status: body.status })
    await db().rpc('emit', { p_type: 'prospecting.reported', p_deal: null, p_lead: null, p_version: null,
      p_data: { prospecting_run_id: id, status: body.status }, p_correlation: caller.taskRef })
    return { body: { data } }
  })(req)
}

export async function GET(req: NextRequest, ctx: RouteContext<'/api/v1/prospecting-runs/[id]'>) {
  const { id } = await ctx.params
  return route('prospecting_runs.get', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    const { data, error } = await db().from('prospecting_runs').select('*, prospecting_profiles(*)').eq('id', id).maybeSingle()
    if (error) throw dbError(error)
    if (!data) throw new ApiError(404, 'Prospecting run not found')
    const { data: runs } = await db().from('tool_runs')
      .select('id, tool_id, agent_key, status, simulated, cost_unit, actual_amount, result_count').eq('prospecting_run_id', id)
    return { body: { data: { ...data, tool_runs: runs ?? [] } } }
  })(req)
}

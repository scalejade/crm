import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, route, ApiError } from '@/lib/api-v1'
import { auditAdmin, requireAdmin } from '@/lib/integrations/admin'

/**
 * Reconcile a run whose launch outcome was uncertain (e.g. a timeout). Give the provider
 * run id to resume tracking it, or mark it failed with the actual charge (0 if none).
 */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/admin/tool-runs/[id]/resolve'>) {
  const { id } = await ctx.params
  return route('admin.tool_runs.resolve', async () => {
    const caller = await authenticate(req)
    requireAdmin(caller)
    const body = await readJson(req)
    const { data: run } = await db().from('tool_runs').select('*').eq('id', id).maybeSingle()
    if (!run) throw new ApiError(404, 'Run not found')
    if (run.status !== 'uncertain') throw new ApiError(409, `Run is ${run.status}, not uncertain`)
    let patch: Record<string, unknown>
    if (typeof body.provider_run_id === 'string' && body.provider_run_id.trim()) {
      patch = { status: 'running', provider_run_id: body.provider_run_id.trim(), status_reason: 'reconciled by admin; tracking provider run' }
    } else {
      const actual = Number(body.actual_amount ?? 0)
      if (!Number.isFinite(actual) || actual < 0) throw new ApiError(422, 'actual_amount must be ≥ 0')
      patch = { status: 'failed', actual_amount: actual, finished_at: new Date().toISOString(), status_reason: 'reconciled by admin: launch did not happen' }
    }
    const { data, error } = await db().from('tool_runs').update({ ...patch, updated_at: new Date().toISOString() }).eq('id', id).select().single()
    if (error) throw dbError(error)
    await auditAdmin(caller, 'tool_run', id, 'resolve', patch)
    return { body: { data } }
  })(req)
}

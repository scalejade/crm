import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, route, ApiError } from '@/lib/api-v1'

/** Claim a queued prospecting run (exactly one claimant wins). */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/prospecting-runs/[id]/claim'>) {
  const { id } = await ctx.params
  return route('prospecting_runs.claim', async () => {
    const caller = await authenticate(req)
    if (caller.kind !== 'service') throw new ApiError(403, 'Agent service token required')
    const body = await readJson(req).catch(() => ({} as Record<string, unknown>))
    const { data, error } = await db().from('prospecting_runs')
      .update({ status: 'claimed', claimed_by: caller.actor, claimed_at: new Date().toISOString(), task_ref: (body.task_id as string) ?? caller.taskRef })
      .eq('id', id).eq('status', 'queued').select('*, prospecting_profiles(*)').maybeSingle()
    if (error) throw dbError(error)
    if (!data) {
      const { data: cur } = await db().from('prospecting_runs').select('status, claimed_by').eq('id', id).maybeSingle()
      if (!cur) throw new ApiError(404, 'Prospecting run not found')
      if (cur.claimed_by === caller.actor && cur.status === 'claimed') {
        const { data: same } = await db().from('prospecting_runs').select('*, prospecting_profiles(*)').eq('id', id).single()
        return { body: { data: same, replay: true } }
      }
      throw new ApiError(409, `Run is already ${cur.status}${cur.claimed_by ? ` by ${cur.claimed_by}` : ''}`)
    }
    return { body: { data } }
  })(req)
}

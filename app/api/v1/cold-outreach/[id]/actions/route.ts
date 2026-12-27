import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, requireInt, requireKinds, route, ApiError } from '@/lib/api-v1'
import { COLD_ACTIONS } from '@/lib/cold-outreach'

/** One decision on one record. Agents may only skip or assess; the database checks who may do what. */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/cold-outreach/[id]/actions'>) {
  const { id } = await ctx.params
  return route('cold_outreach.action', async () => {
    const caller = await authenticate(req)
    requireKinds(caller, 'human', 'service')
    const { action, expected_version, ...p } = await readJson(req)
    if (!COLD_ACTIONS.includes(action as never)) throw new ApiError(422, `action must be one of ${COLD_ACTIONS.join(', ')}`)
    const { data, error } = await db().rpc('cold_action', {
      p_id: id, p_action: action, p, p_actor: caller.actor,
      // A person decides on what their screen shows. An agent's answer is checked against the step.
      p_expected_version: caller.kind === 'human' || expected_version !== undefined ? requireInt(expected_version, 'expected_version') : null,
    })
    if (error) throw dbError(error)
    return { body: { data } }
  })(req)
}

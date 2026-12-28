import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, requireFields, requireKinds, route } from '@/lib/api-v1'

/** An admin states how the recipient already knows us, so an ordinary email is not held as a first approach. */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/drafts/[id]/basis'>) {
  const { id } = await ctx.params
  return route('drafts.basis', async () => {
    const caller = await authenticate(req)
    requireKinds(caller, 'human')
    const body = await readJson(req)
    requireFields(body, 'basis')
    const { data, error } = await db().rpc('set_contact_basis', { p_draft: id, p_basis: String(body.basis), p_actor: caller.actor })
    if (error) throw dbError(error)
    return { body: { data } }
  })(req)
}

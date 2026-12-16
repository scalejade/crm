import type { NextRequest } from 'next/server'
import { authenticate, audit, db, readJson, route, ApiError } from '@/lib/api-v1'

/**
 * Set or clear a human team member's Lark ID (open_id, "ou_…"). Admins only, from the CRM.
 * With a Lark ID, an admin can approve or decline from Lark cards; the Lark gateway
 * sends the clicker's open_id and the CRM accepts it only if it belongs to an active admin.
 */
export async function PUT(req: NextRequest, ctx: RouteContext<'/api/v1/admin/members/[key]/lark'>) {
  const { key } = await ctx.params
  return route('admin.members.lark', async () => {
    const caller = await authenticate(req)
    if (caller.kind !== 'human' || !caller.canApprove) throw new ApiError(403, 'Only an admin can set Lark IDs')
    const body = await readJson(req)
    const raw = typeof body.lark_user_id === 'string' ? body.lark_user_id.trim() : body.lark_user_id
    if (raw !== null && raw !== '' && (typeof raw !== 'string' || !/^ou_[A-Za-z0-9]{8,64}$/.test(raw))) {
      throw new ApiError(422, 'lark_user_id must be a Lark open_id like ou_… or empty')
    }
    const larkId = raw ? raw : null

    const client = db()
    const { data: member } = await client.from('team_members').select('key, kind').eq('key', key).maybeSingle()
    if (!member) throw new ApiError(404, 'Team member not found')
    if (member.kind !== 'human') throw new ApiError(422, 'Only people have a Lark ID; agents use bot apps')

    if (larkId) {
      const { data: other } = await client.from('team_members').select('key').eq('lark_user_id', larkId).neq('key', key).maybeSingle()
      if (other) throw new ApiError(409, `That Lark ID already belongs to ${other.key}`)
    }
    const { data, error } = await client.from('team_members').update({ lark_user_id: larkId })
      .eq('key', key).select('key, lark_user_id').single()
    if (error) throw new ApiError(500, error.message)
    await audit(caller, 'team_member', key, 'set_lark_id', { lark_user_id: larkId })
    return { body: { data } }
  })(req)
}

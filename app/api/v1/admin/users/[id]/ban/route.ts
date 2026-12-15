import type { NextRequest } from 'next/server'
import { authenticate, audit, db, dbError, readJson, route, ApiError } from '@/lib/api-v1'

// ~100 years: Supabase has no "forever" ban duration.
const FOREVER = '876000h'

/**
 * Ban or unban a login (admin only, from the CRM). A ban blocks sign-in in Supabase
 * Auth and removes the person's role. Unbanning restores sign-in only; give them a
 * role again in Settings. You cannot ban yourself or an active admin.
 */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/admin/users/[id]/ban'>) {
  const { id } = await ctx.params
  return route('admin.users.ban', async () => {
    const caller = await authenticate(req)
    if (caller.kind !== 'human' || !caller.canApprove) throw new ApiError(403, 'Only an admin can ban users')
    const body = await readJson(req)
    if (typeof body.banned !== 'boolean') throw new ApiError(422, 'banned must be true or false')
    if (id === caller.userId) throw new ApiError(422, 'You cannot ban yourself')

    const client = db()
    const { data: profile } = await client.from('user_profiles').select('id, email').eq('id', id).maybeSingle()
    if (!profile) throw new ApiError(404, 'User not found')
    const { data: member } = await client.from('team_members').select('key, can_approve, active').eq('auth_user_id', id).maybeSingle()
    if (body.banned && member?.can_approve && member.active) {
      throw new ApiError(422, 'Remove the admin role before banning this user')
    }

    const { error: authErr } = await client.auth.admin.updateUserById(id, { ban_duration: body.banned ? FOREVER : 'none' })
    if (authErr) throw new ApiError(500, `Supabase Auth: ${authErr.message}`)

    const { error } = await client.from('user_profiles')
      .update({ banned_at: body.banned ? new Date().toISOString() : null }).eq('id', id)
    if (error) throw dbError(error)
    if (body.banned && member) {
      const { error: tmErr } = await client.from('team_members').update({ active: false, can_approve: false }).eq('key', member.key)
      if (tmErr) throw dbError(tmErr)
    }

    await audit(caller, 'user', id, body.banned ? 'ban' : 'unban', { email: profile.email, team_member: member?.key ?? null })
    return { body: { data: { id, email: profile.email, banned: body.banned } } }
  })(req)
}

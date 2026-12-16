// The admin account is defined by environment variables, not by a person's name.
//
//   ADMIN_EMAIL / ADMIN_PASSWORD  – login for the CRM dashboard. Created on first use if it
//                                   does not exist. The password is only used to create the
//                                   account; changing it later in env does NOT reset it.
//
// This account is the `admin` team member and the owner (user_id) of every record agents
// create through /api/v1. Approving is not limited to it: every active human team member
// with the admin role (can_approve) may approve or decline, in the CRM or from Lark once
// their Lark ID is set in Settings → Users.
import { ApiError, db } from '@/lib/api-v1'

let pending: Promise<string> | null = null

/** auth.users id of the admin, creating the account and linking team_members on first call. */
export function adminUserId(): Promise<string> {
  pending ??= ensureAdmin().catch(e => { pending = null; throw e })
  return pending
}

async function ensureAdmin(): Promise<string> {
  const email = process.env.ADMIN_EMAIL?.trim().toLowerCase()
  const password = process.env.ADMIN_PASSWORD
  if (!email || !password) throw new ApiError(500, 'ADMIN_EMAIL and ADMIN_PASSWORD must be set')
  const client = db()

  let id: string | undefined = (await client.from('user_profiles').select('id').eq('email', email).maybeSingle()).data?.id
  if (!id) {
    const { data, error } = await client.auth.admin.createUser({ email, password, email_confirm: true })
    id = data?.user?.id
    // Already registered but missing from user_profiles: look it up.
    for (let page = 1; !id && page <= 50; page++) {
      const { data: list } = await client.auth.admin.listUsers({ page, perPage: 200 })
      id = list?.users.find(u => u.email?.toLowerCase() === email)?.id
      if (!list || list.users.length < 200) break
    }
    if (!id) throw new ApiError(500, `Could not create admin account: ${error?.message ?? 'unknown error'}`)
  }

  const { error: linkErr } = await client.from('team_members').update({ auth_user_id: id }).eq('key', 'admin')
  if (linkErr) throw new ApiError(500, `Could not link admin team member: ${linkErr.message}`)
  return id
}

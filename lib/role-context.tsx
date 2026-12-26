'use client'

// Whether the signed-in user is an active admin. This only decides what to show:
// the database enforces access to commercial records itself.
import { createContext, useContext, useEffect, useState } from 'react'
import { crmDb } from '@/lib/crm-db'
import { useAuth } from '@/lib/auth-context'

interface Role { user: string; admin: boolean; key: string | null }
const RoleContext = createContext<Role | null>(null)

export function RoleProvider({ children }: { children: React.ReactNode }) {
  const { user } = useAuth()
  const [role, setRole] = useState<Role | null>(null)
  const id = user?.id
  useEffect(() => {
    if (!id) return
    let live = true
    crmDb().from('team_members').select('key, can_approve, active, kind').eq('auth_user_id', id).maybeSingle()
      .then(({ data }: { data: { key: string; can_approve: boolean; active: boolean; kind: string } | null }) => {
        if (live) setRole({ user: id, admin: !!data && data.kind === 'human' && data.can_approve && data.active, key: data?.active ? data.key : null })
      })
    return () => { live = false }
  }, [id])
  return <RoleContext.Provider value={role && role.user === id ? role : null}>{children}</RoleContext.Provider>
}

/** null while loading. */
export const useIsAdmin = () => useContext(RoleContext)?.admin ?? null
/** The signed-in person's team member key, e.g. "admin". */
export const useMemberKey = () => useContext(RoleContext)?.key ?? null

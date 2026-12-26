'use client'

import { useCallback, useEffect, useState } from 'react'
import { supabase } from '@/lib/supabase'

/* eslint-disable @typescript-eslint/no-explicit-any */
export type Row = Record<string, any>

/** The crm schema without generated types: most sales and finance objects are not in types/database.ts. */
export const crmDb = () => supabase.schema('crm' as never) as any

/** Call a database function as the signed-in user. Throws with the database's message. */
export async function rpc<T = Row>(fn: string, args: Row = {}): Promise<T> {
  const { data, error } = await crmDb().rpc(fn, args)
  if (error) throw new Error(error.message)
  return data as T
}

/** Load data on mount and whenever `load` changes (wrap it in useCallback). Old data stays while reloading. */
export function useLoad<T>(load: () => Promise<T>) {
  const [state, setState] = useState<{ data: T | null; error: string | null }>({ data: null, error: null })
  const [tick, setTick] = useState(0)
  useEffect(() => {
    let live = true
    load().then(
      data => { if (live) setState({ data, error: null }) },
      e => { if (live) setState(s => ({ data: s.data, error: (e as Error).message })) },
    )
    return () => { live = false }
  }, [load, tick])
  const reload = useCallback(() => setTick(t => t + 1), [])
  return { ...state, reload }
}

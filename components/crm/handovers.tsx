'use client'

import { useCallback } from 'react'
import { callV1 } from '@/lib/v1-client'
import { useLoad, type Row } from '@/lib/crm-db'
import { HANDOVER_KINDS } from '@/lib/outreach'

const name = (key: string | null) => (key ? key.charAt(0).toUpperCase() + key.slice(1) : 'Nobody')

/** Who had this conversation before, and why it changed hands. Shows nothing while it never did. */
export function Handovers({ path, version }: { path: string; version: number }) {
  // `version` changes with the record, so a new owner shows without opening the page again.
  const load = useCallback(async () => (await callV1<{ data: { handoffs?: Row[] } }>(path, undefined, 'GET')).data.handoffs ?? [], [path, version]) // eslint-disable-line react-hooks/exhaustive-deps
  const { data, error } = useLoad(load)
  if (error) return <p className="text-xs text-amber-300">The handovers could not be loaded: {error}</p>
  if (!data?.length) return null
  return (
    <section>
      <h3 className="text-sm font-semibold text-zinc-200 mb-2">Handovers ({data.length})</h3>
      <ul className="space-y-1.5 text-xs">{data.map((h, i) => (
        <li key={`${h.at}-${i}`} className="text-zinc-400 break-words">
          <span className="text-zinc-200">{name(h.from)} → {name(h.to)}</span>
          {h.kind && ` · ${HANDOVER_KINDS[h.kind] ?? h.kind}`}
          {` · ${new Date(h.at).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric' })}, by ${name(h.by)}`}
          {h.reason && <span className="block text-zinc-500">{h.reason}</span>}
        </li>
      ))}</ul>
    </section>
  )
}

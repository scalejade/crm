'use client'

import { useCallback, useEffect, useState } from 'react'
import Link from 'next/link'
import { supabase } from '@/lib/supabase'
import { toast } from 'sonner'
import { cn } from '@/lib/utils'
import { Loader2, ChevronDown, ChevronUp } from 'lucide-react'

/* eslint-disable @typescript-eslint/no-explicit-any */
type Row = Record<string, any>

const METRICS: [key: string, label: string, note: string][] = [
  ['unique_leads', 'Unique leads', 'Deduplicated by source at intake'],
  ['qualified_conversations', 'Qualified conversations', 'Deals that reached Discovery or later'],
  ['meetings_held', 'Meetings held', 'Logged meetings'],
  ['proposals_sent', 'Proposals sent', 'Deals with a submitted proposal; revisions are not counted twice'],
  ['wins', 'Wins', 'Confirmed by the admin'],
  ['losses', 'Losses', 'With recorded reason'],
  ['overdue_actions', 'Overdue actions', 'Open follow-ups past due, right now'],
  ['open_pipeline', 'Open pipeline', 'Active forecast only; estimates, not booked revenue'],
]
const PERIODS: [string, number | null][] = [['Last 30 days', 30], ['Last 90 days', 90], ['This year', -1], ['All time', null]]

function money(by: Record<string, number> | undefined) {
  const entries = Object.entries(by ?? {})
  if (!entries.length) return null
  return entries.map(([cur, v]) => {
    try { return Number(v).toLocaleString('en-US', { style: 'currency', currency: cur, maximumFractionDigits: 0 }) }
    catch { return `${cur} ${Number(v).toLocaleString()}` }
  })
}

const hrefFor = (r: Row) => r.type === 'lead' ? '/dashboard/leads' : r.type === 'deal' && r.id ? `/dashboard/deals?id=${r.id}` : '/dashboard/inbox'

export default function ReportsPage() {
  const [period, setPeriod] = useState<number | null>(30)
  const [report, setReport] = useState<Row | null>(null)
  const [open, setOpen] = useState<string | null>(null)

  const load = useCallback(async () => {
    const now = new Date()
    const from = period === null ? null
      : period === -1 ? new Date(Date.UTC(now.getUTCFullYear(), 0, 1)).toISOString()
      : new Date(now.getTime() - period * 86400_000).toISOString()
    const { data, error } = await (supabase.schema('crm' as never) as any).rpc('sales_report', { p_from: from, p_to: null })
    if (error) toast.error(error.message)
    setReport(data)
  }, [period])

  useEffect(() => { load() }, [load])

  return (
    <div className="p-6 max-w-5xl mx-auto space-y-4">
      <div className="flex items-end justify-between">
        <div>
          <h1 className="text-2xl font-bold text-zinc-100">Reports</h1>
          <p className="text-zinc-400 text-sm mt-1">Click a metric to see the records behind it. Money is shown per currency and never added across currencies.</p>
        </div>
        <div className="flex rounded-lg border border-zinc-700 overflow-hidden text-xs">
          {PERIODS.map(([label, v]) => (
            <button key={label} onClick={() => setPeriod(v)} className={cn('px-3 py-1.5', period === v ? 'bg-zinc-800 text-zinc-100' : 'text-zinc-500 hover:text-zinc-300')}>{label}</button>
          ))}
        </div>
      </div>

      {!report ? (
        <div className="flex justify-center py-12"><Loader2 className="w-6 h-6 animate-spin text-indigo-400" /></div>
      ) : (
        <div className="space-y-2">
          {METRICS.map(([key, label, note]) => {
            const m = report[key] ?? { count: 0, records: [] }
            const values = money(m.value_by_currency)
            return (
              <div key={key} className="bg-zinc-900 border border-zinc-800 rounded-xl">
                <button className="w-full flex items-center gap-4 px-4 py-3 text-left" onClick={() => setOpen(o => o === key ? null : key)}>
                  <span className="text-2xl font-bold text-zinc-100 w-14">{m.count}</span>
                  <span className="flex-1">
                    <span className="block text-sm text-zinc-200">{label}</span>
                    <span className="block text-xs text-zinc-500">{note}</span>
                  </span>
                  {values && <span className="text-sm text-emerald-400 text-right">{values.map(v => <span key={v} className="block">{v}</span>)}</span>}
                  {open === key ? <ChevronUp className="w-4 h-4 text-zinc-500" /> : <ChevronDown className="w-4 h-4 text-zinc-500" />}
                </button>
                {open === key && (
                  <div className="border-t border-zinc-800 divide-y divide-zinc-800">
                    {m.records.length === 0 && <p className="px-4 py-3 text-xs text-zinc-600">No records.</p>}
                    {m.records.map((r: Row, i: number) => (
                      <Link key={`${r.id}-${r.activity_id ?? r.follow_up_id ?? i}`} href={hrefFor(r)} className="flex px-4 py-2 text-xs text-zinc-300 hover:bg-zinc-800/50">
                        <span className="flex-1">{r.label}</span>
                        {r.currency && <span className="text-zinc-500">{r.currency} {Number(r.value).toLocaleString()}</span>}
                      </Link>
                    ))}
                  </div>
                )}
              </div>
            )
          })}
          <p className="text-xs text-zinc-600">Generated {new Date(report.generated_at).toLocaleString()} · agents read the same numbers from GET /api/v1/reports</p>
        </div>
      )}
    </div>
  )
}

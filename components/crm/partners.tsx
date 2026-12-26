'use client'

import { useCallback, useState } from 'react'
import Link from 'next/link'
import { crmDb, rpc, useLoad, type Row } from '@/lib/crm-db'
import { OWNERS, PARTNER_STATUSES, REPORT_TZ, isClosed, jakartaDate, labelOf } from '@/lib/commercial'
import { useIsAdmin } from '@/lib/role-context'
import { cn } from '@/lib/utils'
import { Button } from '@/components/ui/button'
import { opts } from '@/components/ui/select'
import { optionsOf } from '@/components/crm/classification'
import { Empty, FormDialog, Money, Panel, Spinner, type FormSpec } from '@/components/crm/ui'

const SELECT = '*, companies!inner(id, name, contacts(last_contacted_at), deals(id, title, stage, forecast_status))'
const dealsOf = (p: Row): Row[] => p.companies.deals ?? []
const openDeals = (p: Row) => dealsOf(p).filter(d => !isClosed(d as { stage: string }))
const day = (iso: string | null) => iso ? new Date(iso).toLocaleDateString('en-GB', { timeZone: REPORT_TZ, day: 'numeric', month: 'short', year: 'numeric' }) : '—'

/** Partner relationships, optionally for one company. Money and terms are added for admins only. */
function usePartners(companyId?: string) {
  const isAdmin = useIsAdmin()
  return useLoad(useCallback(async () => {
    let q = crmDb().from('partner_relationships').select(SELECT)
    if (companyId) q = q.eq('company_id', companyId)
    const [{ data, error }, money] = await Promise.all([q, isAdmin ? rpc<Record<string, Row>>('partner_receipts') : null])
    if (error) throw new Error(error.message)
    const partners = (data as Row[]).sort((a, b) => a.companies.name.localeCompare(b.companies.name))
    // Last contact: the newest delivered interaction on any of their deals, or the date on a contact.
    const ids = partners.flatMap(p => dealsOf(p).map(d => d.id))
    const { data: acts } = ids.length
      ? await crmDb().from('activities').select('deal_id, occurred_at').in('deal_id', ids).eq('visibility', 'delivered').order('occurred_at', { ascending: false }).limit(1000)
      : { data: [] }
    const latest = new Map<string, string>()
    for (const a of acts ?? []) if (!latest.has(a.deal_id)) latest.set(a.deal_id, a.occurred_at)
    return partners.map((p): Row => ({
      ...p, money: money?.[p.company_id] ?? null,
      last_contact: [...dealsOf(p).map(d => latest.get(d.id)), ...(p.companies.contacts ?? []).map((c: Row) => c.last_contacted_at)]
        .filter(Boolean).sort((a, b) => Date.parse(b) - Date.parse(a))[0] ?? null,
    }))
  }, [companyId, isAdmin]))
}

const partnerSpec = (companyId: string, name: string, p?: Row): FormSpec => ({
  title: p ? `Partnership with ${name}` : `Track ${name} as a partner`, submit: 'Save',
  note: 'The last two statuses need confirmed receipts: one paid project, then two. Losing an opportunity does not change the relationship.',
  fields: [
    { key: 'status', label: 'Status', type: 'select', initial: p?.status ?? 'identified', options: optionsOf(PARTNER_STATUSES) },
    { key: 'owner', label: 'Owner', type: 'select', initial: p?.owner ?? '', options: [{ value: '', label: 'Unassigned' }, ...opts(OWNERS)] },
    { key: 'next_check_in', label: 'Next check-in', type: 'date', initial: p?.next_check_in ?? '' },
    { key: 'permitted_work', label: 'Work they allow us to do', type: 'textarea', initial: p?.permitted_work ?? '', hint: 'For example subcontracted APIs, without contacting their client' },
    { key: 'notes', label: 'Notes', type: 'textarea', initial: p?.notes ?? '' },
  ],
  run: async v => {
    const row = { status: v.status, owner: v.owner || null, next_check_in: v.next_check_in || null, permitted_work: v.permitted_work || null, notes: v.notes || null }
    const { error } = p
      ? await crmDb().from('partner_relationships').update(row).eq('company_id', companyId)
      : await crmDb().from('partner_relationships').insert({ ...row, company_id: companyId })
    if (error) throw new Error(error.message)
  },
})

export function PartnerList() {
  const isAdmin = useIsAdmin()
  const { data, error } = usePartners()
  const today = jakartaDate()
  if (error && !data) return <p className="text-sm text-red-400">Partners could not be loaded: {error}</p>
  if (!data) return <Spinner />
  if (!data.length) return <div className="border border-zinc-800 rounded-xl"><Empty>No partners yet. Open a company and choose “Track as partner”.</Empty></div>
  return (
    <div className="border border-zinc-800 rounded-xl overflow-x-auto">
      <table className="w-full text-sm">
        <thead className="bg-zinc-900 text-xs text-zinc-400"><tr>
          {['Partner', 'Status', 'Owner', 'Last contact', 'Next check-in', 'Open deals', ...(isAdmin ? ['Paid projects', 'Received'] : [])].map(h => <th key={h} scope="col" className="text-left font-medium px-3 py-2 whitespace-nowrap">{h}</th>)}
        </tr></thead>
        <tbody className="divide-y divide-zinc-800 text-zinc-400">
          {data.map(p => (
            <tr key={p.company_id} className="hover:bg-zinc-900/60">
              <td className="px-3 py-2 min-w-40"><Link href={`/dashboard/companies/detail?id=${p.company_id}`} className="text-zinc-100 hover:text-indigo-300">{p.companies.name}</Link></td>
              <td className="px-3 py-2 whitespace-nowrap">{labelOf(PARTNER_STATUSES, p.status)}</td>
              <td className="px-3 py-2">{p.owner ?? '—'}</td>
              <td className="px-3 py-2 whitespace-nowrap">{day(p.last_contact)}</td>
              <td className={cn('px-3 py-2 whitespace-nowrap', p.next_check_in && p.next_check_in < today && 'text-red-400')}>{day(p.next_check_in)}</td>
              <td className="px-3 py-2">{openDeals(p).length}</td>
              {isAdmin && <><td className="px-3 py-2">{p.money?.paid_engagements ?? 0}</td><td className="px-3 py-2"><Money by={p.money?.receipts} /></td></>}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  )
}

export function PartnerSection({ companyId, name }: { companyId: string; name: string }) {
  const isAdmin = useIsAdmin()
  const { data, error, reload } = usePartners(companyId)
  const [form, setForm] = useState<FormSpec | null>(null)
  const { data: deals } = useLoad(useCallback(async () => {
    const { data: rows, error: failed } = await crmDb().from('deals').select('id, title, stage, repeat_of_deal_id').eq('company_id', companyId).order('created_at', { ascending: false })
    if (failed) throw new Error(failed.message)
    return rows as Row[]
  }, [companyId]))
  const p = data?.[0]
  const editTerms = () => setForm({
    title: `Commercial terms with ${name}`, submit: 'Save terms', note: 'Visible to admins only.',
    fields: [{ key: 'terms', label: 'Terms', type: 'textarea', initial: p?.money?.terms ?? '' }],
    run: v => rpc('save_partner_terms', { p_company: companyId, p_terms: v.terms }),
  })
  return (
    <div className="space-y-6 mb-6">
      <Panel title="Partnership" action={data && <Button size="sm" variant="outline" onClick={() => setForm(partnerSpec(companyId, name, p))}>{p ? 'Edit' : 'Track as partner'}</Button>}>
        {error && <Empty>Could not be loaded: {error}</Empty>}
        {data && !p && <Empty>Not tracked as a partner.</Empty>}
        {p && (
          <dl className="grid grid-cols-1 sm:grid-cols-2 gap-4 p-4 text-sm">
            {([
              ['Status', labelOf(PARTNER_STATUSES, p.status)], ['Owner', p.owner ?? 'Unassigned'], ['Last contact', day(p.last_contact)], ['Next check-in', day(p.next_check_in)],
              ['Work they allow', p.permitted_work ?? '—'], ['Notes', p.notes ?? '—'],
              ...(isAdmin ? [['Paid projects', String(p.money?.paid_engagements ?? 0)], ['Received', <Money key="m" by={p.money?.receipts} />],
                ['Commercial terms', <span key="t">{p.money?.terms ?? '—'} <button className="text-xs text-indigo-400 hover:underline" onClick={editTerms}>Edit terms</button></span>]] : []),
            ] as [string, React.ReactNode][]).map(([label, v]) => <div key={label}><dt className="text-xs text-zinc-500">{label}</dt><dd className="text-zinc-200 whitespace-pre-wrap">{v}</dd></div>)}
          </dl>
        )}
      </Panel>
      <Panel title="Deals" hint="Where this company is the contracting customer">
        {deals && deals.length === 0 && <Empty>No deals yet.</Empty>}
        <div className="divide-y divide-zinc-800">
          {(deals ?? []).map(d => (
            <Link key={d.id} href={`/dashboard/deals?id=${d.id}`} className="flex gap-3 px-4 py-2 text-sm text-zinc-200 hover:bg-zinc-800/40">
              <span className="flex-1">{d.title}{d.repeat_of_deal_id && <span className="text-xs text-zinc-500"> · repeat business</span>}</span><span className="text-zinc-500">{d.stage}</span>
            </Link>
          ))}
        </div>
      </Panel>
      <FormDialog spec={form} onClose={() => setForm(null)} onDone={reload} />
    </div>
  )
}

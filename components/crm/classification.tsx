'use client'

import {
  ACQUISITION_CHANNELS, BUYER_TYPES, COMMON_COUNTRIES, CORE_BRIEF, COUNTRIES, ENGAGEMENTS, SEGMENTS, SEGMENT_KEYS, SERVICES,
  countryName, type BriefField,
} from '@/lib/commercial'
import type { Row } from '@/lib/crm-db'
import { Input } from '@/components/ui/input'
import { Textarea } from '@/components/ui/textarea'
import { Select, type SelectOption } from '@/components/ui/select'
import { Labeled } from '@/components/crm/ui'

export interface Classification {
  buyer_type: string
  market_country: string
  market_time_zone: string
  service: string
  secondary_capabilities: string
  engagement_type: string
  acquisition_channel: string
  brief: Record<string, string>
}

export const classificationOf = (r?: Row | null): Classification => ({
  buyer_type: r?.buyer_type ?? '', market_country: r?.market_country ?? '', market_time_zone: r?.market_time_zone ?? '',
  service: r?.service ?? '', secondary_capabilities: (r?.secondary_capabilities ?? []).join(', '),
  engagement_type: r?.engagement_type ?? '', acquisition_channel: r?.acquisition_channel ?? '',
  brief: { ...(r?.commercial_brief ?? {}) },
})

/** Column values. Empty fields are sent as null, which means unknown. */
export function classificationValues(c: Classification) {
  return {
    buyer_type: c.buyer_type || null, market_country: c.market_country || null, market_time_zone: c.market_time_zone.trim() || null,
    service: c.service || null, secondary_capabilities: c.secondary_capabilities.split(',').map(s => s.trim()).filter(Boolean),
    engagement_type: c.engagement_type || null, acquisition_channel: c.acquisition_channel || null,
    commercial_brief: Object.fromEntries(Object.entries(c.brief).map(([k, v]) => [k, v.trim()]).filter(([, v]) => v)),
  }
}

export const optionsOf = (labels: Record<string, string>, empty?: string): SelectOption[] => [
  ...(empty === undefined ? [] : [{ value: '', label: empty }]),
  ...Object.entries(labels).map(([value, label]) => ({ value, label })),
]
const byName = (codes: readonly string[]) => codes.map(c => ({ value: c, label: countryName(c) })).sort((a, b) => a.label.localeCompare(b.label))
export const COUNTRY_OPTIONS: SelectOption[] = [
  { value: '', label: 'Unknown' },
  ...COMMON_COUNTRIES.map(c => ({ value: c, label: countryName(c) })),
  ...byName(COUNTRIES.filter(c => !COMMON_COUNTRIES.includes(c))),
]
const TIME_ZONES = ['Asia/Jakarta', 'Asia/Singapore', 'Asia/Kuala_Lumpur', 'Australia/Sydney', 'Australia/Perth', 'America/New_York',
  'America/Chicago', 'America/Los_Angeles', 'Europe/London', 'Europe/Berlin', 'Asia/Tokyo', 'Asia/Dubai', 'Asia/Kolkata']

/** Prompts for the views this opportunity belongs to, plus anything already answered. */
export function briefFields(c: { buyer_type?: string | null; market_country?: string | null }, brief: Record<string, string>): { title: string; fields: BriefField[] }[] {
  return [
    { title: 'Commercial evidence', fields: CORE_BRIEF },
    ...SEGMENT_KEYS.map(k => {
      const s = SEGMENTS[k]
      return { title: s.label, fields: s.includes(c) ? s.prompts : s.prompts.filter(p => brief[p.key]) }
    }),
  ].filter(g => g.fields.length)
}

export function ClassificationFields({ value, onChange }: { value: Classification; onChange: (v: Classification) => void }) {
  const set = (k: keyof Classification) => (v: string) => onChange({ ...value, [k]: v })
  return (
    <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
      <Labeled label="Buyer type" hint="Whoever pays ScaleJade for this work">
        <Select size="sm" aria-label="Buyer type" value={value.buyer_type} onValueChange={set('buyer_type')} options={optionsOf(BUYER_TYPES, 'Unknown')} />
      </Labeled>
      <Labeled label="Buyer's country" hint="Not the delivery location or the currency">
        <Select size="sm" aria-label="Buyer's country" value={value.market_country} onValueChange={set('market_country')} options={COUNTRY_OPTIONS} />
      </Labeled>
      <Labeled label="Main service">
        <Select size="sm" aria-label="Main service" value={value.service} onValueChange={set('service')} options={optionsOf(SERVICES, 'Unknown')} />
      </Labeled>
      <Labeled label="Engagement">
        <Select size="sm" aria-label="Engagement" value={value.engagement_type} onValueChange={set('engagement_type')} options={optionsOf(ENGAGEMENTS, 'Unknown')} />
      </Labeled>
      <Labeled label="How we found it">
        <Select size="sm" aria-label="How we found it" value={value.acquisition_channel} onValueChange={set('acquisition_channel')} options={optionsOf(ACQUISITION_CHANNELS, 'Unknown')} />
      </Labeled>
      <Labeled label="Buyer's time zone">
        <Input className="h-9 text-xs" list="crm-time-zones" value={value.market_time_zone} onChange={e => set('market_time_zone')(e.target.value)} placeholder="e.g. Asia/Singapore" />
      </Labeled>
      <Labeled label="Other capabilities" className="sm:col-span-2">
        <Input className="h-9 text-xs" value={value.secondary_capabilities} onChange={e => set('secondary_capabilities')(e.target.value)} placeholder="Separate with commas" />
      </Labeled>
      <datalist id="crm-time-zones">{TIME_ZONES.map(z => <option key={z} value={z} />)}</datalist>
    </div>
  )
}

export function BriefEditor({ value, onChange }: { value: Classification; onChange: (v: Classification) => void }) {
  return (
    <div className="space-y-4">
      {briefFields(value, value.brief).map(g => (
        <fieldset key={g.title} className="space-y-2">
          <legend className="text-xs font-semibold text-zinc-300">{g.title}</legend>
          <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
            {g.fields.map(f => (
              <Labeled key={f.key} label={f.label} hint={f.hint}>
                <Textarea rows={2} className="min-h-0 text-xs" value={value.brief[f.key] ?? ''}
                  onChange={e => onChange({ ...value, brief: { ...value.brief, [f.key]: e.target.value } })} />
              </Labeled>
            ))}
          </div>
        </fieldset>
      ))}
    </div>
  )
}

/** Read-only answers, with unanswered prompts listed so they can be asked. */
export function BriefSummary({ row }: { row: Row }) {
  const brief: Record<string, string> = row.commercial_brief ?? {}
  const groups = briefFields(row, brief)
  const open = groups.flatMap(g => g.fields).filter(f => !brief[f.key])
  return (
    <div className="space-y-2 text-xs">
      {groups.flatMap(g => g.fields).filter(f => brief[f.key]).map(f => (
        <div key={f.key}><p className="text-zinc-500">{f.label}</p><p className="text-zinc-200 whitespace-pre-wrap break-words">{brief[f.key]}</p></div>
      ))}
      {open.length > 0 && <p className="text-amber-300/90">Still to find out: {open.map(f => f.label.replace(/\?$/, '').toLowerCase()).join(', ')}</p>}
    </div>
  )
}

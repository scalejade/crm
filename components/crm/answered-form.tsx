import { callV1 } from '@/lib/v1-client'
import { INTERACTION_CHANNELS } from '@/lib/commercial'
import type { FormSpec } from '@/components/crm/ui'

/** "They answered on WhatsApp": recorded in one step, and every planned email to this person stops waiting at once. */
export function answeredForm(who: { contact_id: string | null; lead_id: string | null; deal_id: string | null; contact_name?: string | null }): FormSpec {
  return {
    title: `${who.contact_name ?? 'This person'} answered elsewhere`, submit: 'Record', done: 'Recorded. Emails to this person are on hold.',
    note: 'For an answer by phone, WhatsApp, LinkedIn or in person. Emails to this person stop at once.',
    fields: [
      { key: 'channel', label: 'Where', type: 'select', required: true, options: (['whatsapp', 'linkedin', 'phone', 'meeting', 'marketplace', 'other'] as const).map(value => ({ value, label: INTERACTION_CHANNELS[value] })) },
      {
        key: 'buyer_signal', label: 'What it means', type: 'select', required: true, options: [
          { value: 'positive', label: 'Interested' }, { value: 'neutral', label: 'A question or a normal answer' }, { value: 'reconnect_later', label: 'Later' },
          { value: 'rejection', label: 'Not interested' }, { value: 'opt_out', label: 'Do not contact again' }, { value: 'ambiguous', label: 'Not clear' },
        ],
      },
      { key: 'reconnect_at', label: 'Contact again on', type: 'date', required: true, when: v => v.buyer_signal === 'reconnect_later' },
      { key: 'body', label: 'What they said', type: 'textarea', required: true },
    ],
    run: ({ channel, reconnect_at, ...v }) => callV1('/activities', {
      ...v, kind: { whatsapp: 'whatsapp', meeting: 'meeting', phone: 'call' }[channel] ?? 'other', channel, direction: 'inbound', visibility: 'delivered',
      contact_id: who.contact_id, lead_id: who.lead_id, deal_id: who.deal_id, ...(reconnect_at && { reconnect_at: `${reconnect_at}T02:00:00Z` }),
    }),
  }
}

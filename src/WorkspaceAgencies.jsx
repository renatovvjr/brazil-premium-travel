import { useState } from 'react'
import Drawer, { useDrawerAction } from './WorkspaceDrawer'
import { workspaceSupabase as supabase } from './lib/workspaceSupabase'
import { amountInMinorUnits, leadOptions } from './lib/workspaceQuotes'
import { sydneyDay } from './lib/workspaceReporting'

const modelLabels = {
  percentage: 'Percentage', per_passenger: 'Fixed per passenger', per_booking: 'Fixed per booking', none: 'No compensation',
}
const money = (minor, currency) => new Intl.NumberFormat('en-AU', { style: 'currency', currency }).format(Number(minor) / 100)
const byId = (rows, id) => rows.find((row) => row.id === id)
const human = (value) => String(value || '').replaceAll('_', ' ')
const reasonLabels = {
  referral_unverified: 'Referral requires verification',
  agency_not_active: 'Agency inactive at confirmation',
  currency_mismatch: 'Agreement and booking currencies differ',
  calculation_basis_pending: 'Percentage basis requires review',
  calculation_out_of_range: 'Calculation requires manual review',
}

function TermsForm({ agency, products, reload }) {
  const [form, setForm] = useState(() => ({
    product: '', model: 'none', amount: '', basis: 'pending_basis', from: sydneyDay(new Date().toISOString()), until: '', reason: '',
  }))
  const [error, setError] = useState('')
  const runAction = useDrawerAction()
  const set = (field, value) => setForm((current) => ({ ...current, [field]: value }))
  function save(event) {
    event.preventDefault()
    return runAction(async () => {
      const amount = form.model === 'none' ? null : amountInMinorUnits(form.amount)
      if (form.model !== 'none' && amount == null) {
        setError('Enter a valid amount.')
        return
      }
      const { error: issue } = await supabase.rpc('workspace_add_agency_agreement', {
        p_agency: agency.id, p_product: form.product || null, p_model: form.model, p_currency: 'AUD',
        p_rate_bps: form.model === 'percentage' ? amount : null,
        p_amount_minor: ['per_passenger', 'per_booking'].includes(form.model) ? amount : null,
        p_basis: form.model === 'percentage' ? form.basis : null,
        p_from: form.from, p_until: form.until || null, p_reason: form.reason,
      })
      if (issue) { setError(human(issue.message)); return }
      setError('')
      setForm((current) => ({ ...current, amount: '', reason: '' }))
      await reload()
    })
  }
  return <form onSubmit={save} className="mb-5 grid gap-3 sm:grid-cols-2">
    <label>Applies to<select className="field mt-1" value={form.product} onChange={(event) => set('product', event.target.value)}>
      <option value="">Default for all products</option>{products.map((item) => <option key={item.id} value={item.id}>{item.name}</option>)}
    </select></label>
    <label>Compensation model<select className="field mt-1" value={form.model} onChange={(event) => set('model', event.target.value)}>
      {Object.entries(modelLabels).map(([value, label]) => <option key={value} value={value}>{label}</option>)}
    </select></label>
    {form.model !== 'none' && <label>{form.model === 'percentage' ? 'Agreed percentage' : `${modelLabels[form.model]} amount`}
      <input required type="number" min="0" step="0.01" max={form.model === 'percentage' ? 100 : undefined} className="field mt-1"
        value={form.amount} onChange={(event) => set('amount', event.target.value)}/>
    </label>}
    <label>Currency<input className="field mt-1" readOnly value="AUD"/></label>
    {form.model === 'percentage' && <label>Negotiated calculation basis
      <select className="field mt-1" value={form.basis} onChange={(event) => set('basis', event.target.value)}>
        <option value="pending_basis">Pending review</option><option value="agreed_booking_total">Agreed total, where explicitly negotiated</option>
      </select>
    </label>}
    <label>Effective from (Sydney)<input required type="date" className="field mt-1" value={form.from} onChange={(event) => set('from', event.target.value)}/></label>
    <label>End date (excluded)<input type="date" className="field mt-1" value={form.until} onChange={(event) => set('until', event.target.value)}/></label>
    <label className="sm:col-span-2">Agreement reference or reason
      <input required minLength={3} maxLength={300} className="field mt-1" value={form.reason} onChange={(event) => set('reason', event.target.value)}/>
    </label>
    {error && <p role="alert" className="text-sm text-red-800 sm:col-span-2">{error}</p>}
    <button className="gold-button justify-center">Save agreement</button>
  </form>
}

function AgreementHistory({ items, products, reload }) {
  const [ending, setEnding] = useState(null)
  const [until, setUntil] = useState('')
  const [error, setError] = useState('')
  const runAction = useDrawerAction()
  const today = sydneyDay(new Date().toISOString())
  function end(event) {
    event.preventDefault()
    return runAction(async () => {
      const { error: issue } = await supabase.rpc('workspace_end_agency_agreement', { p_id: ending, p_until: until })
      if (issue) { setError(human(issue.message)); return }
      setEnding(null)
      await reload()
    })
  }
  return <div className="space-y-3">
    {items.length === 0 && <p className="text-sm text-zinc-600">No configured agreements.</p>}
    {[...items].sort((a, b) => b.effective_from.localeCompare(a.effective_from)).map((row) =>
      <div key={row.id} className="rounded-xl bg-[#f7f5ef] p-3 text-sm">
        <p className="font-semibold">{byId(products, row.product_id)?.name || 'Default agreement'} · {modelLabels[row.compensation_model]}</p>
        <p>{row.effective_from} to {row.effective_until ? `${row.effective_until} (excluded)` : 'open-ended'}</p>
        <p>{row.rate_bps != null ? `${(row.rate_bps / 100).toFixed(2)}% · ${human(row.calculation_basis)}`
          : row.amount_minor != null ? money(row.amount_minor, row.currency) : 'No compensation'} · {row.reason}</p>
        {(!row.effective_until || row.effective_until > today) &&
          <button type="button" className="table-action" onClick={() => { setEnding(row.id); setUntil(''); setError('') }}>Set end date</button>}
      </div>)}
    {ending && <form onSubmit={end} className="grid gap-2 sm:grid-cols-2">
      <label>End date (Sydney, excluded)<input required type="date" className="field mt-1" value={until} onChange={(event) => setUntil(event.target.value)}/></label>
      <button className="gold-button justify-center self-end">End agreement</button>
      {error && <p role="alert" className="text-sm text-red-800">{error}</p>}
    </form>}
  </div>
}

export default function WorkspaceAgencies({ data, search, reload, Table, RecordEditor, History }) {
  const [selected, select] = useState(null)
  const [filter, setFilter] = useState('')
  const agency = byId(data.agencies, selected)
  const references = new Map(leadOptions(data).map((item) => [item.id, item.label]))
  const matches = (...values) => values.some((value) => value?.toLowerCase().includes(search.toLowerCase().trim()))
  const originalReferral = (lead) => lead.entry_agency_partner_id === agency?.id
  const linked = agency ? data.leads.filter((row) => originalReferral(row) || row.agency_partner_id === agency.id) : []
  const estimates = data.commissions.filter((row) => (!filter || row.agency_partner_id === filter) &&
    matches(byId(data.agencies, row.agency_partner_id)?.legal_name, byId(data.bookings, row.booking_id)?.reference, row.status))
  return <div className="space-y-6">
    <button className="gold-button" onClick={() => select('new')}>Add agency partner</button>
    <Table heads={['Code', 'Agency', 'Status', 'Original referrals', 'Current associated enquiries', 'Associated bookings', '']}
      rows={data.agencies.filter((row) => matches(row.code, row.legal_name, row.contact_email, row.country)).map((row) => [
        row.code, row.trading_name || row.legal_name, row.status, data.leads.filter((lead) => lead.entry_agency_partner_id === row.id).length,
        data.leads.filter((lead) => lead.agency_partner_id === row.id).length, data.bookings.filter((booking) => booking.agency_partner_id === row.id).length,
        <button type="button" className="table-action" onClick={() => select(row.id)}>Manage</button>,
      ])}/>
    <label className="block">Compensation by agency<select className="field mt-1 !w-auto" value={filter} onChange={(event) => setFilter(event.target.value)}>
      <option value="">All agencies</option>{data.agencies.map((row) => <option key={row.id} value={row.id}>{row.legal_name}</option>)}
    </select></label>
    <Table heads={['Booking', 'Agency', 'Compensation terms', 'Calculated amount', 'Review status', 'Historical payment status']}
      rows={estimates.map((row) => [
        byId(data.bookings, row.booking_id)?.reference, byId(data.agencies, row.agency_partner_id)?.legal_name,
        row.snapshot_at
          ? [modelLabels[row.compensation_model] || 'Unverified terms', row.negotiated_bps != null && `${(row.negotiated_bps / 100).toFixed(2)}%`,
            row.negotiated_amount_minor != null && money(row.negotiated_amount_minor, row.snapshot_currency),
            `${row.eligible_passengers} passengers`].filter(Boolean).join(' · ')
          : `Legacy percentage snapshot · ${(row.commission_bps / 100).toFixed(2)}%`,
        row.snapshot_at ? row.calculated_amount_minor == null ? '—' : money(row.calculated_amount_minor, row.snapshot_currency)
          : money(row.commission_amount_minor, row.currency),
        [row.snapshot_at && (reasonLabels[row.review_reason] || 'Pending review'), row.refund_review_at && 'Refund review',
          row.cancellation_review_at && 'Cancellation review'].filter(Boolean).join(' · ') || 'Historical',
        row.snapshot_at && row.status === 'estimated' ? '—' : [human(row.status), row.paid_at && sydneyDay(row.paid_at)].filter(Boolean).join(' · '),
      ])}/>
    {selected && <Drawer title={agency?.legal_name || 'New agency'} subtitle={agency?.code || 'Referral settings'} close={() => select(null)}>
      <RecordEditor key={selected} record={agency} table="workspace_agency_partners" fields={[
        ...(!agency ? [['code', 'Referral code', 'required']] : []), ['legal_name', 'Agency name', 'required'],
        ['trading_name', 'Trading name'], ['contact_name', 'Contact person'], ['contact_email', 'Email', 'email'],
        ['contact_phone', 'Telephone', 'tel'], ['country', 'Country'], ['status', 'Partner status', ['prospect', 'active', 'suspended', 'inactive']],
        ['notes', 'Internal notes', 'long'],
      ]} defaults={{ status: 'active' }} reload={async () => { await reload(); if (!agency) select(null) }}/>
      {agency && <>
        <h3 className="my-3 font-semibold">Compensation agreements</h3>
        <p className="mb-3 text-sm">Legacy default percentage {((agency.default_commission_bps || 0) / 100).toFixed(2)}%.</p>
        {agency.status === 'active' && <TermsForm agency={agency} products={data.products} reload={reload}/>}
        <AgreementHistory items={data.agreements.filter((item) => item.agency_partner_id === agency.id)} products={data.products} reload={reload}/>
        <History title="Associated enquiries" rows={linked.map((row) =>
          `${references.get(row.id)} · ${originalReferral(row) ? 'Original referral' : 'Associated referral'} · ${row.referral_reviewed_at ? 'Reviewed' : 'Unverified'}`)}/>
        <History title="Associated bookings" rows={data.bookings.filter((row) => row.agency_partner_id === agency.id)
          .map((row) => [row.reference, human(row.status), money(row.agreed_price_minor, row.currency)].join(' · '))}/>
      </>}
    </Drawer>}
  </div>
}

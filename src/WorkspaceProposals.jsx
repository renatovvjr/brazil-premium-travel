import { useRef, useState } from 'react'
import { workspaceSupabase as supabase } from './lib/workspaceSupabase'
import WorkspaceLeadSelector from './WorkspaceLeadSelector'
import {
  amountInMinorUnits, departureLabel, eligibleDeparture, eligibleOffer, emptyPricing, expiryLabel,
  leadOptions, minorUnitsInput, pricingBases, proposalEnquiryChange, quoteTotal,
} from './lib/workspaceQuotes'

const money = new Intl.NumberFormat('en-AU', { style: 'currency', currency: 'AUD' })
const sydneyDay = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Australia/Sydney', dateStyle: 'short' })
const showMoney = (minor, currency = 'AUD') => currency === 'AUD' ? money.format(minor / 100)
  : new Intl.NumberFormat('en-AU', { style: 'currency', currency }).format(minor / 100)
const labelStatus = (status) => status === 'sent' ? 'Sent (manual)' : status[0].toUpperCase() + status.slice(1)

function Field({ label, children, wide = false }) {
  return <label className={`text-sm font-medium ${wide ? 'md:col-span-2' : ''}`}>{label}{children}</label>
}

export default function WorkspaceProposals({ data, search, reload, openBooking, Card, Table }) {
  const [form, setForm] = useState(() => proposalEnquiryChange(null, data))
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')
  const busyRef = useRef(false)
  const request = useRef(null)
  const allOptions = leadOptions(data)
  const options = allOptions.filter(({ lead, id }) => id === form.leadId || !['booked', 'lost'].includes(lead.status))
  const option = allOptions.find(({ id }) => id === form.leadId)
  const product = data.products.find(({ id }) => id === form.productId)
  const passengers = Number(form.passengers)
  const departures = data.departures.filter((item) => item.product_id === form.productId &&
    eligibleDeparture(item, passengers || 1, data.bookings))
  const departure = departures.find(({ id }) => id === form.departureId)
  const offers = departure ? data.offers.filter((item) => eligibleOffer(item, departure.id, passengers)) : []
  const offer = offers.find(({ id }) => id === form.offerId)
  const price = amountInMinorUnits(form.quotePrice)
  const total = quoteTotal(price, form.basis, passengers)
  const suggested = offer && quoteTotal(Number(offer.price_minor), offer.pricing_basis, passengers)
  const override = offer && total != null && total !== suggested
  const revised = new Set(data.proposals.map(({ revises_proposal_id }) => revises_proposal_id))

  const set = (name, value) => setForm((current) => ({ ...current, [name]: value }))
  function selectProduct(productId, alternative) {
    setForm((current) => ({
      ...current, productId, alternative, alternativeReason: '', departureId: '', ...emptyPricing,
    }))
  }
  function selectOffer(id) {
    const next = offers.find((item) => item.id === id)
    setForm((current) => ({
      ...current, ...emptyPricing, offerId: id, basis: next?.pricing_basis || 'per booking',
      quotePrice: next ? minorUnitsInput(next.price_minor) : '',
    }))
  }
  async function run(name, values, onSuccess) {
    if (busyRef.current) return
    busyRef.current = true
    setBusy(true)
    setError('')
    try {
      const result = await supabase.rpc(name, values)
      if (result.error) throw new Error(result.error.message)
      onSuccess?.(result.data)
      await reload()
    } catch (failure) {
      setError(failure.message.replaceAll('_', ' '))
    } finally {
      busyRef.current = false
      setBusy(false)
    }
  }
  function create(event) {
    event.preventDefault()
    if (!option || !product || !departure || (form.offerId && !offer) || total == null) {
      setError('Select a compatible enquiry, departure and quote.')
      return
    }
    const values = {
      p_lead_id: option.id, p_product_id: product.id, p_departure_id: departure.id,
      p_passenger_count: passengers, p_expiry_date: form.expiry, p_pricing_basis: form.basis,
      p_offer_id: offer?.id || null, p_quote_price_minor: price,
      p_notes: form.notes.trim() || null, p_alternative_reason: form.alternativeReason.trim() || null,
      p_override_reason: override ? form.overrideReason.trim() : null,
      p_revises_id: form.revision?.id || null, p_revision_reason: form.revisionReason.trim() || null,
    }
    const fingerprint = JSON.stringify(values)
    if (request.current?.fingerprint !== fingerprint) request.current = { fingerprint, id: crypto.randomUUID() }
    return run('workspace_create_proposal', { ...values, p_request_id: request.current.id }, () => {
      request.current = null
      setForm(proposalEnquiryChange(null, data))
    })
  }
  function revise(proposal, enquiry) {
    const next = proposalEnquiryChange(enquiry, data, proposal)
    setForm({ ...next, passengers: String(proposal.passenger_count) })
    setError('')
    document.getElementById('proposal-editor')?.scrollIntoView({ block: 'start' })
  }
  function rowActions(proposal, enquiry, booking, expired) {
    const change = (status) => run('workspace_change_proposal_status', { p_proposal_id: proposal.id, p_status: status })
    const button = (label, action) => <button type="button" disabled={busy} className="table-action text-start" onClick={action}>{label}</button>
    return <div className="flex min-w-32 flex-col items-start gap-1">
      {proposal.status === 'draft' && !expired && proposal.pricing_basis && button('Mark sent manually', () => change('sent'))}
      {proposal.status === 'sent' && !expired && proposal.pricing_basis && button('Accept', () => change('accepted'))}
      {proposal.status === 'sent' && !expired && button('Decline', () => change('declined'))}
      {['draft', 'sent'].includes(proposal.status) && (expired
        ? button('Record expiry', () => change('expired'))
        : button('Cancel', () => change('cancelled')))}
      {proposal.status === 'accepted' && (booking
        ? button(`Open ${booking.reference}`, () => openBooking(booking.id))
        : proposal.pricing_basis && button('Create provisional booking', () => run('workspace_convert_accepted_proposal',
          { p_proposal_id: proposal.id }, (created) => openBooking(created.id))))}
      {enquiry && enquiry.lead.status !== 'lost' && proposal.status !== 'superseded' && !revised.has(proposal.id) &&
        button('Create revision', () => revise(proposal, enquiry))}
    </div>
  }

  const stageSearch = search.toLowerCase().trim()
  const rows = data.proposals.map((proposal) => {
    const enquiry = allOptions.find(({ id }) => id === proposal.lead_id)
    const proposedProduct = data.products.find(({ id }) => id === proposal.product_id)
    const proposedDeparture = data.departures.find(({ id }) => id === proposal.departure_id)
    const originalProduct = data.products.find(({ id }) => id === proposal.enquiry_product_id)
    const booking = data.bookings.find(({ accepted_proposal_id }) => accepted_proposal_id === proposal.id)
    const expired = ['draft', 'sent'].includes(proposal.status) && proposal.valid_until && Date.parse(proposal.valid_until) <= Date.now()
    const status = expired ? 'expired' : proposal.status
    if (![proposal.reference, enquiry?.label, proposedProduct?.name, status].some((item) => item?.toLowerCase().includes(stageSearch))) return null
    const prior = data.proposals.find(({ id }) => id === proposal.revises_proposal_id)
    const datedDeparture = proposedDeparture && proposal.departure_snapshot
      ? { ...proposedDeparture, ...proposal.departure_snapshot } : proposedDeparture
    return [
      <div className="space-y-1"><strong>{proposal.reference}</strong>
        {prior && <p className="text-xs">Revision of {prior.reference} · {proposal.revision_reason}</p>}
        {proposal.notes && <p className="whitespace-pre-wrap break-words text-xs">{proposal.notes}</p>}</div>,
      enquiry?.label, <div className="space-y-1">{departureLabel(datedDeparture, proposedProduct?.name)}
        {!datedDeparture && proposedProduct?.name && <p>{proposedProduct.name}</p>}
        {originalProduct && originalProduct.id !== proposal.product_id && <p className="text-xs">Alternative to {originalProduct.name} · {proposal.alternative_product_reason}</p>}</div>,
      <div className="space-y-1"><strong>{showMoney(proposal.quoted_price_minor, proposal.currency)}</strong>
        <p className="text-xs">{proposal.passenger_count} passengers{proposal.pricing_basis && ` · ${proposal.pricing_basis}`}</p>
        {proposal.price_per_passenger_minor != null && <p className="text-xs">{showMoney(proposal.price_per_passenger_minor, proposal.currency)} per passenger</p>}
        {proposal.offer_snapshot && <p className="text-xs">Offer {proposal.offer_snapshot.code}</p>}
        {proposal.price_override_reason && <p className="text-xs">Price override · {proposal.price_override_reason}</p>}</div>,
      expiryLabel(proposal.valid_until), labelStatus(status), rowActions(proposal, enquiry, booking, expired),
    ]
  }).filter(Boolean)

  return <div className="space-y-6">
    <Card><h2 id="proposal-editor" className="text-xl font-semibold">{form.revision ? `Revise ${form.revision.reference}` : 'Create proposal'}</h2>
      {error && <p role="alert" className="mt-3 text-sm text-red-800">{error}</p>}
      <form onSubmit={create} className="mt-4 grid grid-cols-1 gap-4 md:grid-cols-3">
        <WorkspaceLeadSelector options={options} value={form.leadId} disabled={Boolean(form.revision)}
          onChange={(id) => { setError(''); setForm(proposalEnquiryChange(options.find((item) => item.id === id), data)) }}/>
        <Field label="Product">
          {form.alternative ? <select required className="field mt-1" value={form.productId} onChange={(event) => selectProduct(event.target.value, true)}>
            <option value="">Select an alternative product</option>
            {data.products.filter((item) => item.status === 'active' && item.id !== option?.productId)
              .map((item) => <option key={item.id} value={item.id}>{item.name}</option>)}
          </select> : <input readOnly className="field mt-1" value={product?.name || ''}/>}
        </Field>
        {option && <div className="md:col-span-3">
          <button type="button" className="table-action" onClick={() => selectProduct(form.alternative ? option.productId : '', !form.alternative)}>
            {form.alternative ? 'Use original enquiry product' : 'Propose an alternative product'}
          </button>
        </div>}
        {form.alternative && <Field label="Reason for proposing an alternative" wide>
          <input required className="field mt-1" value={form.alternativeReason} onChange={(event) => set('alternativeReason', event.target.value)}/>
        </Field>}
        <Field label="Number of passengers">
          <input required type="number" min="1" max="99" className="field mt-1" value={form.passengers}
            onChange={(event) => setForm({ ...form, ...emptyPricing, passengers: event.target.value })}/>
        </Field>
        <Field label="Departure">
          <select required className="field mt-1" value={departure?.id || ''}
            onChange={(event) => setForm({ ...form, ...emptyPricing, departureId: event.target.value })}>
            <option value="">Select a departure</option>
            {departures.map((item) => <option key={item.id} value={item.id}>{departureLabel(item, product?.name)}</option>)}
          </select>
        </Field>
        <Field label="Linked offer">
          <select className="field mt-1" value={offer?.id || ''} onChange={(event) => selectOffer(event.target.value)}>
            <option value="">No linked offer</option>
            {offers.map((item) => <option key={item.id} value={item.id}>{item.pricing_basis} · {showMoney(item.price_minor)} · {item.code}</option>)}
          </select>
        </Field>
        {form.offerId && !offer && <button type="button" className="table-action text-start" onClick={() => selectOffer('')}>Clear unavailable offer</button>}
        {passengers === 1 && <p className="text-sm md:col-span-3">Use a configured solo offer or enter an explicit solo quote.</p>}
        <Field label="Pricing basis">
          <select className="field mt-1" value={form.basis} disabled={Boolean(offer)}
            onChange={(event) => setForm({ ...form, basis: event.target.value, quotePrice: '' })}>
            {pricingBases.filter((basis) => basis === 'per booking' || (passengers === 1 ? basis === 'per person, solo' : basis !== 'per person, solo'))
              .map((basis) => <option key={basis} value={basis}>{basis}</option>)}
          </select>
        </Field>
        <Field label={form.basis === 'per booking' ? 'Total quoted price (AUD)' : 'Price per passenger (AUD)'}>
          <input required type="number" min="0" step="0.01" className="field mt-1" value={form.quotePrice} onChange={(event) => set('quotePrice', event.target.value)}/>
        </Field>
        {form.basis !== 'per booking' && <Field label="Total quoted price (AUD)">
          <output className="field mt-1 block">{total == null ? '—' : showMoney(total)}</output>
        </Field>}
        {offer && suggested != null && <p className="text-sm md:col-span-3">Suggested total for {passengers} {passengers === 1 ? 'passenger' : 'passengers'} · {showMoney(suggested)}</p>}
        {override && <Field label="Reason for price override" wide>
          <input required className="field mt-1" value={form.overrideReason} onChange={(event) => set('overrideReason', event.target.value)}/>
        </Field>}
        <Field label="Proposal expiry date (Sydney time)">
          <input required type="date" min={sydneyDay.format(new Date())} className="field mt-1" value={form.expiry} onChange={(event) => set('expiry', event.target.value)}/>
        </Field>
        <Field label="Internal notes" wide>
          <textarea className="field mt-1" rows="2" value={form.notes} onChange={(event) => set('notes', event.target.value)}/>
        </Field>
        {form.revision && <Field label="Reason for revision" wide>
          <input required className="field mt-1" value={form.revisionReason} onChange={(event) => set('revisionReason', event.target.value)}/>
        </Field>}
        <div className="flex flex-wrap gap-2 md:col-span-3">
          <button className="gold-button justify-center" disabled={busy}>{form.revision ? 'Save revision as draft' : 'Create proposal'}</button>
          {form.revision && <button type="button" className="table-action" onClick={() => setForm(proposalEnquiryChange(null, data))}>Discard revision</button>}
        </div>
      </form>
    </Card>
    <Table heads={['Proposal', 'Enquiry', 'Proposed departure', 'Total quote', 'Expiry (Sydney)', 'Status', 'Actions']} rows={rows}/>
  </div>
}

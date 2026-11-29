import assert from 'node:assert/strict'
import { test } from 'node:test'
import {
  amountInMinorUnits, eligibleDeparture, eligibleOffer, emptyPricing, expiryLabel, filterLeadOptions,
  leadOptions, minorUnitsInput, proposalEnquiryChange, quoteTotal,
} from '../src/lib/workspaceQuotes.js'

const first = { id: 'lead-1', product_id: 'signature', customer_id: 'customer', departure_id: 'planning', submission_id: 'submission-1', status: 'new' }
const second = { ...first, id: 'lead-2', submission_id: 'submission-2', status: 'qualified' }
const legacy = { ...first, id: 'lead-3', submission_id: null, status: 'contacted', created_at: '2026-03-01T02:30:00Z' }
const data = {
  leads: [first, legacy, second],
  customers: [{ id: 'customer', display_name: 'Canonical Traveller' }],
  products: [{ id: 'signature', name: 'Brazil Signature Journey' }, { id: 'carnaval', name: 'Grand Carnaval Journey' }],
  enquiries: [
    { id: 'submission-1', reference: 'ENQ-101', received_at: '2026-10-01T02:30:00Z' },
    { id: 'submission-2', reference: 'ENQ-102', received_at: '2026-10-02T02:30:00Z', submitted_name: 'Originally Submitted', product_id: 'carnaval' },
  ],
  legacyEnquiries: [{ id: 'lead-3', submitted_name: 'Legacy Name', received_at: '2026-04-01T02:30:00Z' }],
  departures: [{ id: 'planning', product_id: 'signature', status: 'planning' }],
  bookings: [],
}

test('searchable lead identification keeps same-customer enquiries separate and sorts by submission date', () => {
  const options = leadOptions(data)
  assert.deepEqual(options.map(({ id }) => id), ['lead-2', 'lead-1', 'lead-3'])
  assert.match(options[0].label, /Canonical Traveller · Submitted as Originally Submitted · Grand Carnaval Journey · ENQ-102 · 2 Oct 2026 · qualified/)
  const sameProduct = leadOptions({ ...data, enquiries: data.enquiries.map((item) => ({ ...item, product_id: 'signature' })) })
  assert.match(sameProduct[0].label, /ENQ-102/)
  assert.match(sameProduct[1].label, /ENQ-101/)
  assert.deepEqual(filterLeadOptions(options, 'submitted carnaval', '').map(({ id }) => id), ['lead-2'])
  assert.deepEqual(filterLeadOptions(options, 'canonical ENQ-101', '').map(({ id }) => id), ['lead-1'])
  assert.deepEqual(filterLeadOptions(options, 'nothing', 'lead-1').map(({ id }) => id), ['lead-1'])
})

test('legacy enquiry labels use original data when available and a stable distinct identifier', () => {
  const option = leadOptions(data).find(({ id }) => id === legacy.id)
  assert.match(option.label, /Submitted as Legacy Name · Brazil Signature Journey · Legacy lead-3 · 1 Apr 2026/)
  const unmapped = leadOptions({ ...data, legacyEnquiries: [] }).find(({ id }) => id === legacy.id)
  assert.match(unmapped.label, /Legacy lead-3 · 1 Mar 2026/)
})

test('changing enquiry restores its original product and drops incompatible departure and quote state', () => {
  const options = leadOptions(data)
  const previous = proposalEnquiryChange(options[1], data)
  assert.equal(previous.departureId, 'planning')
  const next = proposalEnquiryChange(options[0], data)
  assert.equal(next.productId, 'carnaval')
  assert.equal(next.departureId, '')
  assert.equal(next.alternative, false)
  for (const [key, value] of Object.entries(emptyPricing)) assert.equal(next[key], value)
})

test('availability and offer prefill respect confirmed places, status, dates, currency and solo basis', () => {
  const departure = { id: 'dep', status: 'open', starts_on: '2027-02-01', ends_on: '2027-02-14', capacity: 4 }
  const bookings = [
    { departure_id: 'dep', status: 'confirmed', passenger_count: 2 },
    { departure_id: 'dep', status: 'provisional', passenger_count: 4 },
    { departure_id: 'dep', status: 'cancelled', passenger_count: 4 },
  ]
  assert.equal(eligibleDeparture(departure, 2, bookings, '2027-01-01'), true)
  assert.equal(eligibleDeparture(departure, 3, bookings, '2027-01-01'), false)
  assert.equal(eligibleDeparture(departure, 1, bookings, '2027-02-02'), false)
  const offer = { departure_id: 'dep', status: 'active', currency: 'AUD', pricing_basis: 'per person, twin share', valid_until: '2027-01-06T00:00:00Z' }
  const now = Date.parse('2027-01-05T00:00:00Z')
  assert.equal(eligibleOffer(offer, 'dep', 2, now), true)
  assert.equal(eligibleOffer(offer, 'dep', 1, now), false)
  assert.equal(eligibleOffer({ ...offer, pricing_basis: 'per person, solo' }, 'dep', 1, now), true)
  assert.equal(eligibleOffer({ ...offer, currency: 'NZD' }, 'dep', 2, now), false)
  assert.equal(eligibleOffer({ ...offer, status: 'draft' }, 'dep', 2, now), false)
  assert.equal(eligibleOffer(offer, 'other', 2, now), false)
  assert.equal(eligibleOffer(offer, 'dep', 2, now + 3 * 86400000), false)
})

test('quote arithmetic uses integer minor units and labels the last valid day in Sydney', () => {
  assert.equal(amountInMinorUnits('19900.01'), 1990001)
  assert.equal(amountInMinorUnits('-1'), null)
  assert.equal(quoteTotal(1990001, 'per person, twin share', 3), 5970003)
  assert.equal(quoteTotal(1990001, 'per booking', 3), 1990001)
  assert.equal(quoteTotal(1, 'per booking', 0), null)
  assert.equal(quoteTotal(Number.MAX_SAFE_INTEGER, 'per person', 2), null)
  assert.equal(amountInMinorUnits(minorUnitsInput(Number.MAX_SAFE_INTEGER)), Number.MAX_SAFE_INTEGER)
  assert.equal(expiryLabel('2027-01-20T13:00:00Z'), '20 Jan 2027')
  assert.equal(expiryLabel('2027-07-20T14:00:00Z'), '20 July 2027')
})

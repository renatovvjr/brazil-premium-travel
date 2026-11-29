import assert from 'node:assert/strict'
import { test } from 'node:test'
import { campaignTrackingUrl, sanitizeAttribution, trackEnquiryVisit } from '../src/lib/workspaceAttribution.js'
import { conversionRate, showMoneyTotals, sydneyDay, workspaceReport } from '../src/lib/workspaceReporting.js'

test('session attribution survives navigation and keeps first and last explicit touches', () => {
  const base = 'https://www.curatedbraziltravel.com'
  const first = trackEnquiryVisit(undefined, new URL(base + '/?utm_source=Instagram&utm_campaign=Summer%20%26%20Sun&agency=Example'), '')
  assert.deepEqual(trackEnquiryVisit(first, new URL(base + '/carnaval/rio-bahia')), first)
  const next = trackEnquiryVisit(first, new URL(base + '/carnaval?utm_medium=email&campaign_code=mail'))
  assert.equal(next.campaignCode, 'mail')
  assert.equal(next.firstTouch.campaign, 'Summer & Sun')
  assert.equal(next.firstTouch.agency, 'example')
  assert.equal(next.agency, undefined)
  const direct = trackEnquiryVisit(undefined, new URL(base + '/'))
  assert.equal(direct.kind, 'direct')
  assert.equal(sanitizeAttribution(undefined).kind, undefined)
})

test('only permitted attribution is captured and generated links encode public values', () => {
  const touch = sanitizeAttribution({
    source: '<img onerror=alert(1)>', agency: 'owner@private.example', commission: '100000', role: 'admin',
    referrer: 'https://example.com/private?secret=314', landingPath: '/carnaval?token=private',
    firstTouch: { source: 'instagram', firstTouch: { role: 'admin' } },
  })
  assert.deepEqual(touch, {
    referrer: 'https://example.com', landingPath: '/carnaval', kind: 'referral',
    firstTouch: { source: 'instagram', kind: 'campaign' },
  })
  const link = campaignTrackingUrl({ code: ' Summer ', utm_source: 'Instagram', utm_campaign: 'Summer & Sun' })
  assert.match(link, /^https:\/\/www\.curatedbraziltravel\.com\//)
  assert.match(link, /utm_campaign=Summer\+%26\+Sun/)
  assert.equal(new URL(link).searchParams.get('campaign_code'), 'summer')
})

test('report counts distinct enquiries and bookings and reconciles ledger by currency at Sydney boundaries', () => {
  const stamp = '2027-01-02T13:30:00Z'
  assert.equal(sydneyDay(stamp), '2027-01-03')
  const base = { product_id: 'carnaval', created_at: stamp }
  const leads = [
    { ...base, id: 'a', customer_id: 'customer', submission_id: 's1', status: 'contacted', follow_up_at: stamp, marketing_campaign_id: 'campaign' },
    { ...base, id: 'duplicate', customer_id: 'customer', submission_id: 's1', status: 'new', marketing_campaign_id: 'campaign' },
    { ...base, id: 'b', customer_id: 'customer', submission_id: 's2', status: 'new' },
  ]
  const bookings = [
    { ...base, id: 'booked', status: 'confirmed', confirmed_at: stamp, lead_id: 'a', currency: 'AUD', agreed_price_minor: '10000' },
    { ...base, id: 'provisional', status: 'provisional', lead_id: 'b', currency: 'AUD', agreed_price_minor: '9000' },
    { ...base, id: 'cancelled', status: 'cancelled', cancelled_at: stamp, lead_id: 'a', currency: 'BRL', agreed_price_minor: '8000' },
  ]
  const payments = [
    { id: 'p1', booking_id: 'booked', status: 'manual_confirmed', amount_minor: '5000', currency: 'AUD', received_at: stamp },
    { id: 'p2', booking_id: 'booked', status: 'pending', amount_minor: '9000', currency: 'AUD', received_at: stamp },
    { id: 'p3', booking_id: 'cancelled', status: 'processor_verified', amount_minor: '8000', currency: 'BRL', received_at: stamp },
  ]
  const refunds = [
    { id: 'r1', booking_id: 'cancelled', status: 'completed', amount_minor: '8000', currency: 'BRL', completed_at: stamp },
    { id: 'r2', booking_id: 'booked', status: 'requested', amount_minor: '2000', currency: 'AUD', completed_at: stamp },
  ]
  const result = workspaceReport({
    leads, bookings: [...bookings, bookings[0]], payments: [...payments, payments[0]], refunds,
    enquiries: [{ id: 's1', received_at: stamp, attribution: { firstTouch: { source: 'Instagram' } } }, { id: 's2', received_at: stamp }],
    proposals: [{ ...base, id: 'quote', lead_id: 'a', status: 'accepted', sent_at: stamp, accepted_at: stamp }],
    finances: [
      { booking_id: 'booked', currency: 'AUD', outstanding_minor: '5000' },
      { booking_id: 'provisional', currency: 'AUD', outstanding_minor: '9000' },
      { booking_id: 'cancelled', currency: 'BRL', outstanding_minor: '8000' },
    ],
  }, { from: '2027-01-03', to: '2027-01-03' }, new Date(stamp))
  const counts = new Map(result.counts)
  const values = new Map(result.values.map(([key, totals]) => [key, showMoneyTotals(totals)]))
  assert.equal(counts.get('Unique customers in enquiry cohort'), 1)
  assert.equal(counts.get('Individual enquiries'), 2)
  assert.equal(counts.get('Follow-ups due today'), 1)
  assert.equal(counts.get('Confirmed bookings'), 1)
  assert.equal(counts.get('Cancelled bookings'), 1)
  assert.equal(values.get('Confirmed booking value'), 'AUD 100.00')
  assert.equal(values.get('Provisional booking value'), 'AUD 90.00')
  assert.equal(values.get('Gross completed receipts'), 'AUD 50.00 · BRL 80.00')
  assert.equal(values.get('Completed refunds'), 'BRL 80.00')
  assert.equal(values.get('Net funds received'), 'AUD 50.00 · BRL 0.00')
  assert.equal(values.get('Current outstanding for selected active bookings'), 'AUD 140.00')
  assert.deepEqual(result.sources, [['instagram', 1], ['Unknown / unattributed', 1]])
  assert.equal(result.conversion, '50.0%')
  assert.equal(result.campaigns[0].rate, '100.0%')
  assert.equal(result.campaigns[0].accepted, 1)
  assert.equal(conversionRate(0, 0), '—')
  assert.equal(showMoneyTotals(new Map([['JPY', 1234n], ['KWD', 1234n]])), 'JPY 1,234 · KWD 1.234')
})

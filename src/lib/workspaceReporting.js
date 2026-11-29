const dayInSydney = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Australia/Sydney', dateStyle: 'short' })
export const sydneyDay = (value) => value && Number.isFinite(Date.parse(value)) ? dayInSydney.format(new Date(value)) : null
const liveBooking = (row) => ['confirmed', 'completed'].includes(row.status)
const unique = (rows) => [...new Map(rows.map((row) => [row.id ?? row.booking_id, row])).values()]
const enquiryKey = (lead) => lead.submission_id || lead.id

export function moneyByCurrency(rows, field, sign = 1n, totals = new Map()) {
  for (const row of unique(rows)) {
    const value = row[field] ?? 0
    if (!row.currency || (typeof value === 'number' && !Number.isSafeInteger(value))) continue
    totals.set(row.currency, (totals.get(row.currency) || 0n) + sign * BigInt(value))
  }
  return totals
}

export function showMoneyTotals(totals) {
  return [...totals].sort(([left], [right]) => left.localeCompare(right)).map(([currency, value]) => {
    if (!/^[A-Z]{3}$/.test(currency)) return `${currency} ${value.toLocaleString('en-AU')} minor units`
    const magnitude = value < 0n ? -value : value
    const decimals = new Intl.NumberFormat('en-AU', { style: 'currency', currency }).resolvedOptions().maximumFractionDigits
    const divisor = 10n ** BigInt(decimals)
    const fraction = decimals ? `.${String(magnitude % divisor).padStart(decimals, '0')}` : ''
    return `${currency} ${value < 0n ? '−' : ''}${(magnitude / divisor).toLocaleString('en-AU')}${fraction}`
  }).join(' · ') || '—'
}

export const conversionRate = (converted, total) => total ? `${(100 * converted / total).toFixed(1)}%` : '—'

function acquisitionSource(lead, enquiry) {
  const source = enquiry?.attribution?.firstTouch || enquiry?.attribution
  if (source?.source || (!enquiry?.attribution?.firstTouch && lead.utm_source)) {
    return (source?.source || lead.utm_source).trim().toLowerCase()
  }
  if (source?.kind === 'direct') return 'Direct'
  if (source?.agency) return 'Agency referral'
  if (source?.referrer) {
    try { return new URL(source.referrer).hostname } catch { /* Historical metadata may be incomplete. */ }
  }
  return 'Unknown / unattributed'
}

export function workspaceReport(data, filters = {}, now = new Date()) {
  const { product, from, to } = filters
  const matches = (row) => !product || product === row.product_id
  const inPeriod = (stamp, isDay = false) => {
    if (!from && !to) return true
    const day = isDay ? stamp : sydneyDay(stamp)
    return Boolean(day && (!from || day >= from) && (!to || day <= to))
  }
  const enquiries = new Map(data.enquiries.map((row) => [row.id, row]))
  const legacy = new Map((data.legacyEnquiries || []).map((row) => [row.id, row]))
  const leads = unique(data.leads).filter((lead) => matches(lead) &&
    inPeriod(enquiries.get(lead.submission_id)?.received_at || legacy.get(lead.id)?.received_at || lead.created_at))
  const cohort = new Map(leads.map((lead) => [enquiryKey(lead), lead]))
  const leadsById = new Map(leads.map((lead) => [lead.id, lead]))
  const open = leads.filter((lead) => !['booked', 'lost'].includes(lead.status))
  const today = dayInSydney.format(now)
  const due = open.filter((lead) => sydneyDay(lead.follow_up_at) === today)
  const overdue = open.filter((lead) => lead.follow_up_at && sydneyDay(lead.follow_up_at) < today)
  const proposals = unique(data.proposals)
  const bookings = unique(data.bookings)
  const selectedBookings = bookings.filter(matches)
  const confirmed = selectedBookings.filter((row) => liveBooking(row) && inPeriod(row.confirmed_at))
  const provisional = selectedBookings.filter((row) => row.status === 'provisional' && inPeriod(row.booked_at || row.created_at))
  const cancelled = selectedBookings.filter((row) => row.status === 'cancelled' && inPeriod(row.cancelled_at))
  const bookingIds = new Set(selectedBookings.map((row) => row.id))
  const activeIds = new Set([...confirmed, ...provisional].map((row) => row.id))
  const payments = data.payments.filter((row) => bookingIds.has(row.booking_id) &&
    ['manual_confirmed', 'processor_verified'].includes(row.status) && inPeriod(row.received_at))
  const refunds = data.refunds.filter((row) => bookingIds.has(row.booking_id) && row.status === 'completed' && inPeriod(row.completed_at))
  const outstanding = data.finances.filter((row) => activeIds.has(row.booking_id))

  const issued = new Set(proposals.filter((row) => row.sent_at).map((row) => leadsById.get(row.lead_id)).filter(Boolean).map(enquiryKey))
  const accepted = new Set(proposals.filter((row) => row.accepted_at).map((row) => leadsById.get(row.lead_id)).filter(Boolean).map(enquiryKey))
  const convertedBookings = bookings.filter((row) => liveBooking(row) && leadsById.has(row.lead_id))
  const converted = new Set(convertedBookings.map((row) => enquiryKey(leadsById.get(row.lead_id))))
  const sources = new Map()
  const campaignGroups = new Map()
  for (const [key, lead] of cohort) {
    const source = acquisitionSource(lead, enquiries.get(lead.submission_id))
    sources.set(source, (sources.get(source) || 0) + 1)
    const campaign = lead.marketing_campaign_id || null
    if (!campaignGroups.has(campaign)) campaignGroups.set(campaign, new Set())
    campaignGroups.get(campaign).add(key)
  }
  const campaigns = [...campaignGroups].map(([id, keys]) => {
    const confirmedRows = convertedBookings.filter((row) => keys.has(enquiryKey(leadsById.get(row.lead_id))))
    const hits = [...keys].filter((key) => converted.has(key)).length
    return {
      id, enquiries: keys.size, issued: [...keys].filter((key) => issued.has(key)).length,
      accepted: [...keys].filter((key) => accepted.has(key)).length,
      confirmed: confirmedRows.length, rate: conversionRate(hits, keys.size),
      value: moneyByCurrency(confirmedRows, 'agreed_price_minor'),
    }
  })
  return {
    counts: [
      ['Unique customers in enquiry cohort', new Set([...cohort.values()].map((row) => row.customer_id)).size],
      ['Individual enquiries', cohort.size], ['Open leads', open.length],
      ['Leads currently contacted', leads.filter((row) => row.status === 'contacted').length],
      ['Follow-ups due today', due.length], ['Overdue follow-ups', overdue.length],
      ['Current drafts created in period', proposals.filter((row) => matches(row) && row.status === 'draft' && inPeriod(row.created_at)).length],
      ['Proposals issued', proposals.filter((row) => matches(row) && row.sent_at && inPeriod(row.sent_at)).length],
      ['Proposals accepted', proposals.filter((row) => matches(row) && row.accepted_at && inPeriod(row.accepted_at)).length],
      ['Provisional bookings', provisional.length], ['Confirmed bookings', confirmed.length], ['Cancelled bookings', cancelled.length],
    ],
    values: [
      ['Confirmed booking value', moneyByCurrency(confirmed, 'agreed_price_minor')],
      ['Provisional booking value', moneyByCurrency(provisional, 'agreed_price_minor')],
      ['Gross completed receipts', moneyByCurrency(payments, 'amount_minor')],
      ['Completed refunds', moneyByCurrency(refunds, 'amount_minor')],
      ['Net funds received', moneyByCurrency(refunds, 'amount_minor', -1n, moneyByCurrency(payments, 'amount_minor'))],
      ['Current outstanding for selected active bookings', moneyByCurrency(outstanding, 'outstanding_minor')],
    ],
    sources: [...sources].sort((left, right) => right[1] - left[1] || left[0].localeCompare(right[0])),
    campaigns, conversion: conversionRate(converted.size, cohort.size),
  }
}

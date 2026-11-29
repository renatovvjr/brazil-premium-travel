export const pricingBases = ['per person, twin share', 'per person', 'per person, solo', 'per booking']

const sydneyDate = new Intl.DateTimeFormat('en-AU', {
  day: 'numeric', month: 'short', year: 'numeric', timeZone: 'Australia/Sydney',
})
const departureDate = new Intl.DateTimeFormat('en-AU', {
  day: 'numeric', month: 'short', year: 'numeric', timeZone: 'UTC',
})

export function amountInMinorUnits(value) {
  if (!/^(?:\d+(?:\.\d{0,2})?|\.\d{1,2})$/.test(value)) return null
  const [whole, fraction = ''] = value.split('.')
  const minor = Number(BigInt(whole || '0') * 100n + BigInt(fraction.padEnd(2, '0')))
  return Number.isSafeInteger(minor) ? minor : null
}

export function minorUnitsInput(value) {
  const minor = BigInt(value)
  return `${minor / 100n}.${String(minor % 100n).padStart(2, '0')}`
}

export function occupiedPlaces(bookings, departureId) {
  return bookings.filter((booking) => booking.departure_id === departureId && ['confirmed', 'completed'].includes(booking.status))
    .reduce((total, booking) => total + booking.passenger_count, 0)
}

export function remainingPlaces(departure, bookings) {
  return departure.capacity == null ? null : Math.max(departure.capacity - occupiedPlaces(bookings, departure.id), 0)
}

export function departureLabel(departure, productName) {
  if (!departure) return '—'
  const dates = [departure.starts_on, departure.ends_on].filter(Boolean)
    .map((day) => departureDate.format(new Date(day)))
  return [productName, dates.length ? dates.join(' – ') : 'Dates to be confirmed',
    departure.status === 'planning' ? 'Planning' : ''].filter(Boolean).join(' · ')
}

export function expiryLabel(deadline) {
  return deadline ? sydneyDate.format(new Date(Date.parse(deadline) - 1)) : '—'
}

export function leadOptions(data, leads = data.leads) {
  const customers = new Map(data.customers.map((row) => [row.id, row]))
  const products = new Map(data.products.map((row) => [row.id, row]))
  const enquiries = new Map(data.enquiries.map((row) => [row.id, row]))
  const legacy = new Map((data.legacyEnquiries || []).map((row) => [row.id, row]))
  return leads.map((lead) => {
    const enquiry = enquiries.get(lead.submission_id) || legacy.get(lead.id)
    const customer = customers.get(lead.customer_id)?.display_name || 'Unnamed customer'
    const submitted = enquiry?.submitted_name?.trim()
    const productId = enquiry?.product_id || lead.product_id
    const product = products.get(productId)?.name || 'Unnamed product'
    const reference = enquiry?.reference || `Legacy ${lead.id}`
    const timestamp = Date.parse(enquiry?.received_at || lead.created_at) || 0
    const status = lead.status.replaceAll('_', ' ')
    const label = [customer, submitted && submitted !== customer.trim() && `Submitted as ${submitted}`,
      product, reference, timestamp && sydneyDate.format(timestamp), status].filter(Boolean).join(' · ')
    return { id: lead.id, lead, productId, customer, timestamp, label }
  }).sort((left, right) => right.timestamp - left.timestamp || left.id.localeCompare(right.id))
}

export function filterLeadOptions(options, search, selectedId) {
  const words = search.toLowerCase().trim().split(/\s+/)
  return options.filter(({ id, label }) => id === selectedId || words.every((word) => label.toLowerCase().includes(word)))
}

export function eligibleDeparture(departure, passengers, bookings, today = new Date().toISOString().slice(0, 10)) {
  if (departure.status !== 'planning' && !(departure.status === 'open' && departure.starts_on && departure.ends_on && departure.capacity != null)) {
    return false
  }
  const remaining = remainingPlaces(departure, bookings)
  return (!departure.starts_on || departure.starts_on >= today) && (!departure.ends_on || departure.ends_on >= today) &&
    (remaining == null || remaining >= passengers)
}

export function eligibleOffer(offer, departureId, passengers, now = Date.now()) {
  return offer.departure_id === departureId && offer.status === 'active' && offer.currency === 'AUD' &&
    pricingBases.includes(offer.pricing_basis) && (!offer.valid_from || Date.parse(offer.valid_from) <= now) &&
    (!offer.valid_until || Date.parse(offer.valid_until) >= now) &&
    (passengers === 1 ? offer.pricing_basis === 'per person, solo' : offer.pricing_basis !== 'per person, solo')
}

export function quoteTotal(priceMinor, basis, passengers) {
  if (!Number.isSafeInteger(priceMinor) || priceMinor < 0 || !Number.isInteger(passengers) || passengers < 1 || passengers > 99) return null
  const total = priceMinor * (basis === 'per booking' ? 1 : passengers)
  return Number.isSafeInteger(total) ? total : null
}

export const emptyPricing = { offerId: '', basis: 'per booking', quotePrice: '', overrideReason: '' }

export function proposalEnquiryChange(option, data, revision = null) {
  const departure = data.departures.find((item) => item.id === option?.lead.departure_id && item.product_id === option.productId)
  return {
    leadId: option?.id || '', productId: option?.productId || '', alternative: false, alternativeReason: '',
    departureId: departure && eligibleDeparture(departure, 1, data.bookings) ? departure.id : '', passengers: '1',
    ...emptyPricing, expiry: '', notes: '', revision, revisionReason: '',
  }
}

const campaignFields = ['source', 'medium', 'campaign', 'term', 'content']
const storageKey = 'cbt.enquiryAttribution'
const publicOrigin = 'https://www.curatedbraziltravel.com'
const publicPath = /^\/(?:carnaval(?:\/(?:grand-journey|rio-bahia|rio-minas))?|destino\/[a-z0-9-]+)?\/?$/i

export function attributionCode(value) {
  const code = typeof value === 'string' ? value.trim().toLowerCase() : ''
  return /^[a-z0-9][a-z0-9-]{0,63}$/.test(code) ? code : ''
}

function safeTouch(input) {
  const touch = {}
  for (const field of campaignFields) {
    const value = typeof input?.[field] === 'string' ? input[field].trim() : ''
    if (/^[\p{L}\p{N} ._:+&()-]{1,120}$/u.test(value)) touch[field] = value
  }
  const agency = attributionCode(input?.agency)
  const code = attributionCode(input?.campaignCode)
  if (agency) touch.agency = agency
  if (code) touch.campaignCode = code
  try {
    const referrer = new URL(input?.referrer)
    if (['https:', 'http:'].includes(referrer.protocol) && referrer.origin.length <= 180 && !referrer.username && !referrer.password) {
      touch.referrer = referrer.origin
    }
  } catch { /* The referrer is optional. */ }
  const path = typeof input?.landingPath === 'string' ? input.landingPath.split(/[?#]/, 1)[0] : ''
  if (path.length <= 100 && publicPath.test(path)) touch.landingPath = path
  if (campaignFields.some((field) => touch[field]) || code) touch.kind = 'campaign'
  else if (agency || touch.referrer) touch.kind = 'referral'
  else if (input?.kind === 'direct' && touch.landingPath) touch.kind = 'direct'
  return touch
}

export function sanitizeAttribution(input) {
  const touch = safeTouch(input)
  const first = safeTouch(input?.firstTouch)
  if (!input?.kind && !input?.firstTouch && !input?.campaignCode) delete touch.kind
  return first.kind ? { ...touch, firstTouch: first } : touch
}

export function trackEnquiryVisit(previous, address, referrer = '') {
  if (!publicPath.test(address.pathname)) return previous
  const params = new URLSearchParams(address.search)
  const parameters = Object.fromEntries(campaignFields.map((name) => [name, params.get(`utm_${name}`)]))
  const incoming = safeTouch({ ...parameters, agency: params.get('agency') || params.get('partner'),
    campaignCode: params.get('campaign_code'), landingPath: address.pathname, kind: 'direct',
    referrer: !previous && !referrer.startsWith(`${address.origin}/`) && referrer !== address.origin ? referrer : '',
  })
  if (!previous?.firstTouch) return { ...incoming, firstTouch: incoming }
  return incoming.kind === 'direct' ? previous : { ...incoming, firstTouch: previous.firstTouch }
}

let memory
export function captureEnquiryVisit(browser = window, referrer = document.referrer) {
  try {
    memory ||= sanitizeAttribution(JSON.parse(browser.sessionStorage.getItem(storageKey)))
    if (!memory.firstTouch) memory = undefined
  } catch { /* Session storage may be unavailable. */ }
  memory = trackEnquiryVisit(memory, browser.location, referrer)
  try {
    if (memory) browser.sessionStorage.setItem(storageKey, JSON.stringify(memory))
  } catch { /* Keep attribution in memory for the current page. */ }
  return memory || {}
}

export function campaignTrackingUrl(campaign) {
  const url = new URL('/', publicOrigin)
  const code = attributionCode(campaign.code)
  const touch = safeTouch({ source: campaign.utm_source, medium: campaign.utm_medium, campaign: campaign.utm_campaign })
  if (code) url.searchParams.set('campaign_code', code)
  for (const field of ['source', 'medium', 'campaign']) {
    const value = field === 'campaign' ? touch[field] || code : touch[field]
    if (value) url.searchParams.set(`utm_${field}`, value)
  }
  return url.href
}

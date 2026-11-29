import { useState } from 'react'
import Drawer from './WorkspaceDrawer'
import { workspaceSupabase as supabase } from './lib/workspaceSupabase'
import { campaignTrackingUrl } from './lib/workspaceAttribution'
import { workspaceReport } from './lib/workspaceReporting'

const channels = ['instagram', 'facebook', 'tiktok', 'email', 'partner', 'website', 'whatsapp', 'search', 'social', 'referral', 'other']
const emptySuppression = { p_kind: 'email', p_contact: '', p_reason: '' }

export default function WorkspaceMarketing({ data, search, reload, Card, Table, RecordEditor }) {
  const [selected, select] = useState(null)
  const [suppression, setSuppression] = useState(emptySuppression)
  const [feedback, setFeedback] = useState('')
  const [copyStatus, setCopyStatus] = useState('')
  const campaign = data.campaigns.find((item) => item.id === selected)
  const performance = new Map(workspaceReport(data).campaigns.map((item) => [item.id, item]))
  const matches = (...values) => values.some((value) => value?.toLowerCase().includes(search.toLowerCase().trim()))

  async function updateSuppression(command, values) {
    const { error } = await supabase.rpc(command, values)
    setFeedback(error ? error.message.replaceAll('_', ' ') : '')
    if (error) return false
    await reload()
    return true
  }
  async function suppress(event) {
    event.preventDefault()
    if (await updateSuppression('workspace_suppress_marketing_contact', suppression)) setSuppression(emptySuppression)
  }
  async function copyLink() {
    try {
      await navigator.clipboard.writeText(campaignTrackingUrl(campaign))
      setCopyStatus('Tracking URL copied.')
    } catch {
      setCopyStatus('Select and copy the tracking URL.')
    }
  }
  function open(id) {
    setCopyStatus('')
    select(id)
  }

  return <div className="space-y-6">
    <div className="grid gap-6 xl:grid-cols-2">
      <Card><button className="gold-button" onClick={() => open('new')}>Add campaign</button>
        {selected && <Drawer title={campaign?.name || 'New campaign'} subtitle={campaign?.code || 'Attribution and email drafts'} close={() => select(null)}>
          {campaign && <div className="space-y-2">
            <label className="block">Tracking URL<input className="field mt-1" readOnly value={campaignTrackingUrl(campaign)}/></label>
            <button type="button" className="table-action" onClick={copyLink}>Copy URL</button>
            <p role="status">{copyStatus || (campaign.status === 'active' ? '' : 'Activate the campaign before sharing its tracking URL.')}</p>
          </div>}
          <RecordEditor key={selected} record={campaign} table="workspace_marketing_campaigns" fields={[
            ...(!campaign ? [['code', 'Campaign code', 'required']] : []), ['name', 'Name', 'required'],
            ['channel', 'Channel', channels], ['status', 'Status', ['draft', 'active', 'paused', 'completed', 'archived']],
            ['utm_source', 'UTM source'], ['utm_medium', 'UTM medium'], ['utm_campaign', 'UTM campaign'],
            ['email_subject', 'Draft subject'], ['email_body', 'Draft body', 'long'],
          ]} defaults={{ channel: 'email', status: 'draft' }} reload={async () => { await reload(); select(null) }}/>
        </Drawer>}
      </Card>
      <Card><h2 className="text-xl font-semibold">Suppress contact</h2>
        <p className="mt-2 text-sm text-zinc-500">Suppression applies to promotional communications.</p>
        {feedback && <p role="alert" className="mt-2 text-sm text-red-800">{feedback}</p>}
        <form onSubmit={suppress} className="mt-3 grid gap-3">
          <label>Contact type<select className="field mt-1" value={suppression.p_kind} onChange={(e) => setSuppression({ ...suppression, p_kind: e.target.value })}>
            <option value="email">Email</option><option value="phone">Phone</option>
          </select></label>
          <label>{suppression.p_kind === 'phone' ? 'International phone number' : 'Email address'}
            <input required className="field mt-1" value={suppression.p_contact} onChange={(e) => setSuppression({ ...suppression, p_contact: e.target.value })}/>
          </label>
          <label>Suppression reason<input required className="field mt-1" value={suppression.p_reason} onChange={(e) => setSuppression({ ...suppression, p_reason: e.target.value })}/></label>
          <button className="gold-button justify-center">Suppress contact</button>
        </form>
      </Card>
    </div>
    <Table heads={['Campaign', 'Channel', 'UTM', 'Status', 'Enquiries', 'Confirmed bookings', '']}
      rows={data.campaigns.filter((row) => matches(row.code, row.name, row.channel, row.status, row.utm_campaign)).map((row) => [
        `${row.name} · ${row.code}`, row.channel, [row.utm_source, row.utm_medium, row.utm_campaign].filter(Boolean).join(' / ') || '—', row.status,
        performance.get(row.id)?.enquiries || 0, performance.get(row.id)?.confirmed || 0,
        <button className="table-action" onClick={() => open(row.id)}>Manage</button>,
      ])}/>
    <Table heads={['Contact', 'Kind', 'Reason', 'Status', '']}
      rows={data.suppressions.filter((row) => matches(row.normalized_value, row.reason, row.contact_kind)).map((row) => [
        row.normalized_value, row.contact_kind, row.reason, row.lifted_at ? 'Lifted' : 'Active',
        !row.lifted_at && <button className="table-action" onClick={() => updateSuppression('workspace_lift_marketing_suppression', { p_id: row.id })}>Lift</button>,
      ])}/>
  </div>
}

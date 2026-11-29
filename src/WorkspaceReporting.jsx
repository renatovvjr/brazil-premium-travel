import { useState } from 'react'
import { showMoneyTotals, workspaceReport } from './lib/workspaceReporting'

export default function WorkspaceReporting({ data, Card, Table }) {
  const [filters, setFilters] = useState({ product: '', from: '', to: '' })
  const report = workspaceReport(data, filters)
  const campaignNames = new Map(data.campaigns.map((campaign) => [campaign.id, campaign.name]))
  return <div className="space-y-6">
    <Card>
      <div className="grid gap-4 sm:grid-cols-3">
        <label>Product<select className="field mt-1" value={filters.product} onChange={(e) => setFilters({ ...filters, product: e.target.value })}>
          <option value="">All products</option>{data.products.map((product) => <option key={product.id} value={product.id}>{product.name}</option>)}
        </select></label>
        <label>From<input type="date" className="field mt-1" value={filters.from} max={filters.to || undefined} onChange={(e) => setFilters({ ...filters, from: e.target.value })}/></label>
        <label>To<input type="date" className="field mt-1" value={filters.to} min={filters.from || undefined} onChange={(e) => setFilters({ ...filters, to: e.target.value })}/></label>
      </div>
      <p className="mt-3 text-sm text-zinc-600">Dates use Sydney time. Enquiries use submission dates, bookings use their milestone dates, and receipts and refunds use completion dates. Follow-ups show current leads in the enquiry cohort.</p>
    </Card>
    <div className="grid gap-4 sm:grid-cols-2 xl:grid-cols-4">
      {[...report.counts, ...report.values.map(([label, totals]) => [label, showMoneyTotals(totals)])].map(([label, value]) =>
        <Card key={label}><p className="eyebrow">{label}</p><p className="mt-3 text-xl font-semibold">{value}</p></Card>)}
    </div>
    <div className="grid grid-cols-1 gap-6 xl:grid-cols-[minmax(0,1fr)_minmax(0,3fr)]">
      <Card><h2 className="mb-3 text-xl font-semibold">Acquisition sources</h2>
        <Table heads={['Source', 'Enquiries']} rows={report.sources}/></Card>
      <Card><h2 className="text-xl font-semibold">Campaign performance</h2>
        <p className="mb-3 mt-2 text-sm text-zinc-600">Cohort conversion {report.conversion}. Conversion is the share of distinct enquiries in the selected cohort with an active confirmed or completed booking. Issued and accepted columns count enquiries that reached each milestone. Booking totals show all recorded outcomes for that cohort.</p>
        <Table heads={['Campaign', 'Enquiries', 'Issued', 'Accepted', 'Confirmed bookings', 'Booking value', 'Conversion']}
          rows={report.campaigns.map((row) => [campaignNames.get(row.id) || 'Unknown / unattributed', row.enquiries,
            row.issued, row.accepted, row.confirmed, showMoneyTotals(row.value), row.rate])}/>
      </Card>
    </div>
  </div>
}

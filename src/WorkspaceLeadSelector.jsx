import { useId, useState } from 'react'
import { filterLeadOptions } from './lib/workspaceQuotes'

export default function WorkspaceLeadSelector({ options, value, onChange, disabled = false }) {
  const id = useId()
  const [search, setSearch] = useState('')
  const matches = filterLeadOptions(options, search, value)

  return <div className="grid min-w-0 grid-cols-1 gap-2 md:col-span-2">
    {!disabled && <label className="text-sm font-medium" htmlFor={`${id}-search`}>Search enquiries
      <input id={`${id}-search`} type="search" className="field mt-1" value={search} onChange={(event) => setSearch(event.target.value)}/>
    </label>}
    <label className="text-sm font-medium" htmlFor={id}>Customer enquiry
      <select id={id} required className="field mt-1 min-w-0 max-w-full" value={value} disabled={disabled} onChange={(event) => onChange(event.target.value)}>
        <option value="">Select an enquiry</option>
        {matches.map((option) => <option key={option.id} value={option.id}>{option.label}</option>)}
      </select>
    </label>
    {search && !matches.length && <p role="status" className="text-sm">No matching enquiries.</p>}
  </div>
}

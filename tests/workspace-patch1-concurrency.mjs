import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { spawn } from 'node:child_process'
import { setTimeout as delay } from 'node:timers/promises'

const dsn = new URL(process.env.PATCH1_TEST_DSN ?? 'postgresql://postgres@127.0.0.1:5432/patch1_test')
const psql = process.env.PATCH1_TEST_PSQL ?? 'psql'
assert.equal(dsn.protocol, 'postgresql:')
assert.equal(dsn.hostname, '127.0.0.1')
assert.match(dsn.pathname, /^\/patch[124][a-z0-9_]*$/)
assert.equal(dsn.search, '', 'Use a dedicated loopback scratch database without connection overrides')

const token = randomUUID().replaceAll('-', '')
const administrator = randomUUID()
const customer = randomUUID()
const product = randomUUID()
const departure = randomUUID()
const leadA = randomUUID()
const leadB = randomUUID()
const adminRole = `set local role authenticated; set local "request.jwt.claim.sub" = '${administrator}';`
const serviceRole = 'set local role service_role;'

function openSession() {
  const child = spawn(psql, ['-X', '-qAt', '-v', 'ON_ERROR_STOP=1', '-d', dsn.href], { windowsHide: true })
  let output = ''
  let errors = ''
  child.stdout.setEncoding('utf8').on('data', (chunk) => { output += chunk })
  child.stderr.setEncoding('utf8').on('data', (chunk) => { errors += chunk })
  child.stdin.on('error', (error) => {
    if (error.code !== 'EPIPE') errors += error.message
  })
  const finished = new Promise((resolve) => {
    child.on('error', (error) => resolve({ code: -1, output, errors: error.message }))
    child.on('close', (code) => resolve({ code, output, errors }))
  })
  return { child, finished, output: () => output }
}

async function query(sql) {
  const session = openSession()
  session.child.stdin.end(sql + '\n')
  const result = await session.finished
  assert.equal(result.code, 0, result.errors)
  return result.output.trim()
}

async function waitFor(check, failure) {
  const deadline = Date.now() + 10_000
  while (Date.now() < deadline) {
    if (await check()) return
    await delay(50)
  }
  assert.fail(failure)
}

async function compete({ role, first, second, rejection, distinctResults = false }) {
  const firstSession = openSession()
  let secondSession
  const clientName = `patch1-${randomUUID()}`
  try {
    firstSession.child.stdin.write(`begin; ${role}\n${first};\n\\echo PATCH1_FIRST_READY\n`)
    await waitFor(
      () => firstSession.output().includes('PATCH1_FIRST_READY'),
      'First transaction did not reach the lock barrier',
    )
    secondSession = openSession()
    secondSession.child.stdin.end(
      `set application_name = '${clientName}'; begin; ${role}\n${second};\ncommit;\n`,
    )
    await waitFor(async () => (await query(`
      select exists (select 1 from pg_catalog.pg_stat_activity
        where application_name = '${clientName}' and wait_event_type = 'Lock');
    `)) === 't', 'Second transaction did not wait on the competing transaction')
    firstSession.child.stdin.end('commit;\n')
    const results = await Promise.all([firstSession.finished, secondSession.finished])
    assert.equal(results[0].code, 0, results[0].errors)
    if (rejection) {
      assert.notEqual(results[1].code, 0, 'The competing transaction unexpectedly committed')
      assert.ok(results[1].errors.includes(rejection), results[1].errors)
    } else {
      assert.equal(results[1].code, 0, results[1].errors)
      const firstId = results[0].output.replace('PATCH1_FIRST_READY', '').trim()
      assert.match(firstId, /^[\da-f-]{36}$/)
      if (distinctResults) {
        assert.match(results[1].output.trim(), /^[\da-f-]{36}$/)
        assert.notEqual(results[1].output.trim(), firstId)
      } else assert.equal(results[1].output.trim(), firstId)
    }
  } finally {
    for (const session of [firstSession, secondSession]) {
      if (session?.child.exitCode === null) session.child.kill()
    }
  }
}

const [bookingA, bookingB] = (await query(`
  begin;
  insert into auth.users(id,email,aud,role)
  values ('${administrator}','${token}-race-admin@example.invalid','authenticated','authenticated');
  update public.profiles set role = 'admin' where id = '${administrator}';
  insert into public.crm_customers(id,display_name) values ('${customer}','Synthetic race fixture');
  insert into public.workspace_products(id,code,name,category)
  values ('${product}','patch1-${token}','Synthetic race product','custom');
  insert into public.workspace_departures(id,product_id,code,starts_on,ends_on,capacity,status)
  values ('${departure}','${product}','patch1-${token}',current_date + 30,current_date + 35,1,'open');
  insert into public.crm_leads(id,customer_id,product_id,departure_id) values
  ('${leadA}','${customer}','${product}','${departure}'), ('${leadB}','${customer}','${product}','${departure}');
  ${adminRole}
  select (public.workspace_create_booking('${leadA}',10000,1,gen_random_uuid())).id;
  select (public.workspace_create_booking('${leadB}',10000,1,gen_random_uuid())).id;
  commit;
`)).split(/\s+/)

await compete({
  role: adminRole,
  first: `select public.workspace_confirm_booking('${bookingA}')`,
  second: `select public.workspace_confirm_booking('${bookingB}')`,
  rejection: 'departure_capacity_unavailable',
})
assert.equal(await query(`
  select string_agg(status, ',' order by status) from public.workspace_bookings where departure_id = '${departure}';
`), 'confirmed,provisional')
console.log('PASS concurrent confirmations for the last seat')

await query(`
  begin; ${adminRole}
  select (public.workspace_record_manual_payment('${bookingA}','${token}-p',10000,'bank_transfer',
    p_confirm_received=>true,p_transaction_reference=>'${token}-txn')).id;
  commit;
`)
await compete({
  role: adminRole,
  first: `select public.workspace_record_refund('${bookingA}','${token}-r1',6000,'Synthetic request')`,
  second: `select public.workspace_record_refund('${bookingA}','${token}-r2',6000,'Synthetic request')`,
  rejection: 'refund_exceeds_unallocated_receipts',
})
assert.equal(await query(`
  select count(*)::text || ':' || sum(amount_minor)::text from public.workspace_refunds
  where booking_id = '${bookingA}' and status = 'requested';
`), '1:6000')
console.log('PASS concurrent refund requests reserve receipts exactly once')

function intake(index) {
  return `select public.workspace_submit_enquiry(
    'signature_application','signature-journey',
    jsonb_build_object('fullName','Synthetic race enquiry','email','${token}-${index}@example.invalid'),
    '{}','${token}-${index}','synthetic-hash','${token}','Patch 1 concurrency test','staging')`
}

await query(`begin; ${serviceRole}\n${[1, 2, 3, 4].map(intake).join(';\n')}; commit;`)
await compete({
  role: serviceRole,
  first: intake(5),
  second: intake(6),
  rejection: 'rate_limit_exceeded',
})
assert.equal(await query(`select count(*) from public.workspace_form_submissions where ip_hash = '${token}';`), '5')
console.log('PASS concurrent intake on one IP enforces the five-submission limit')

if (/^\/patch[24]/.test(dsn.pathname)) {
  const quoteLead = randomUUID()
  const quoteDeparture = randomUUID()
  const proposal = await query(`
    begin;
    insert into public.workspace_departures(id,product_id,code,starts_on,ends_on,capacity,status)
    values ('${quoteDeparture}','${product}','patch2-${token}',current_date+30,current_date+35,2,'open');
    insert into public.crm_leads(id,customer_id,product_id,departure_id)
    values ('${quoteLead}','${customer}','${product}','${quoteDeparture}');
    ${adminRole}
    select (public.workspace_create_proposal('${quoteLead}','${product}','${quoteDeparture}',2,
      current_date+7,'per booking',gen_random_uuid(),p_quote_price_minor=>90000)).id;
    commit;
  `)
  await query(`begin; ${adminRole}
    select (public.workspace_change_proposal_status('${proposal}','sent')).id; commit;`)
  const accept = `select (public.workspace_change_proposal_status('${proposal}','accepted')).id`
  await compete({ role: adminRole, first: accept, second: accept })
  assert.equal(await query(`select count(*) from public.workspace_audit_log where table_name='workspace_proposals'
    and record_id='${proposal}' and after_state->>'status'='accepted';`), '1')
  console.log('PASS concurrent proposal acceptance records one transition')
  const convert = `select (public.workspace_convert_accepted_proposal('${proposal}')).id`
  await compete({ role: adminRole, first: convert, second: convert })
  assert.equal(await query(`select count(*)::text || ':' || min(status) from public.workspace_bookings
    where accepted_proposal_id='${proposal}';`), '1:provisional')
  console.log('PASS concurrent accepted-proposal conversion creates one provisional booking')
}

if (dsn.pathname.startsWith('/patch4')) {
  const agency = randomUUID()
  const referral = randomUUID()
  const agencyDeparture = randomUUID()
  const booking = await query(`
    begin;
    insert into public.workspace_agency_partners(id,code,legal_name) values ('${agency}','race-${token}','Synthetic race agency');
    insert into public.workspace_departures(id,product_id,code,starts_on,ends_on,capacity,status)
    values ('${agencyDeparture}','${product}','agency-race-${token}',current_date+30,current_date+35,1,'open');
    insert into public.crm_leads(id,customer_id,product_id,departure_id,agency_partner_id)
    values ('${referral}','${customer}','${product}','${agencyDeparture}','${agency}');
    ${adminRole}
    do $$ begin perform public.workspace_review_lead_agency('${referral}','${agency}','Synthetic evidence'); end $$;
    select (public.workspace_create_booking('${referral}',20000,1,gen_random_uuid())).id;
    commit;
  `)
  const terms = `select (public.workspace_add_agency_agreement('${agency}',null,'per_booking',null,7900,'AUD',null,
    (now() at time zone 'Australia/Sydney')::date,null,'Synthetic negotiated terms')).id`
  const confirm = `select (public.workspace_confirm_booking('${booking}')).id`
  await compete({ role: adminRole, first: terms, second: confirm, distinctResults: true })
  assert.equal(await query(`select status||':'||calculated_amount_minor::text from public.workspace_agency_commissions
    where booking_id='${booking}';`), 'estimated:7900')
  console.log('PASS concurrent agreement change and booking confirmation use one valid pending snapshot')
}

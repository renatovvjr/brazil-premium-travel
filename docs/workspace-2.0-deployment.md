# Workspace 2.0 deployment gate

Workspace 2.0 is opt-in. The production site keeps the legacy Workspace and form paths unless `VITE_WORKSPACE_V2_ENABLED=true` is explicitly configured and a new build is deployed.

Development is local-only. Do not use the InvoicXEasy VM/EC2, Docker, a remote development host or the production Supabase project. Workspace 2.0 uses the dedicated `VITE_WORKSPACE_V2_SUPABASE_URL` and `VITE_WORKSPACE_V2_SUPABASE_ANON_KEY`; when they are absent its client fails closed.

## Staging sequence

1. Create or identify an isolated Supabase project; never reuse the production project reference.
2. Verify a recoverable production backup before any production migration.
3. Compare remote history with the local migration files and apply only pending migrations in timestamp order. Run `084500` before the original chain on a database with legacy profiles. Run `110000` only where both legacy CRM tables exist. The newer completion and private-grant migrations also work on isolated staging without the legacy CRM tables.
4. Run `supabase/tests/001_workspace_2_security.test.sql` against staging.
5. Configure staging-only `SUPABASE_SERVICE_ROLE_KEY`, `INTAKE_HASH_SECRET`, `INTAKE_ALLOWED_ORIGINS`, `OUTBOX_WORKER_SECRET` and Resend test credentials.
6. Configure the isolated public client variables `VITE_WORKSPACE_V2_SUPABASE_URL` and `VITE_WORKSPACE_V2_SUPABASE_ANON_KEY`.
7. Enable `VITE_WORKSPACE_V2_ENABLED=true` only in the staging build.
8. Run the form, authorization, booking, payment, refund, consent and unsubscribe acceptance checks with synthetic data.
9. Verify rollback in staging using `supabase/rollbacks/20261124_workspace_2_rollback.sql`.

## Production approval gate

Separate explicit approval is required to: apply any production migration; change Vercel or Supabase secrets; set `WORKSPACE_V2_PRODUCTION_APPROVED=true`; enable the feature flag; schedule the outbox worker; send transactional test email; merge, push or deploy.

The compatibility migrations do not delete or update the legacy `leads` or `luxury_applications` rows. They map each source row once through the unique `(source_table, source_id)` key, preserve source timestamps/statuses/notes, and deduplicate CRM customers by normalized contact points. Existing `profiles` rows and administrator roles remain in place; the legacy required email is populated from `auth.users` for future profile inserts.

## Production release configuration

Keep these gates during migration and the initial deployment:

```dotenv
VITE_WORKSPACE_V2_ENABLED=false
VITE_WORKSPACE_V2_INTAKE_ENABLED=false
WORKSPACE_V2_PRODUCTION_APPROVED=false
MARKETING_DISPATCH_ENABLED=false
EMAIL_DELIVERY_ENABLED=false
INTAKE_REQUIRE_CAPTCHA=true
```

Do not configure a live payment processor or processor webhook. Workspace financial entries remain manual records only; no payment-card data is accepted or stored.

Production intake requires `VITE_TURNSTILE_SITE_KEY` and a matching server-only `TURNSTILE_SECRET_KEY` for the Curated Brazil Travel hostnames. Verify the widget and a persisted synthetic enquiry before retiring the legacy public intake path.

The legacy Workspace remains active while `VITE_WORKSPACE_V2_ENABLED=false`. Public forms remain on their legacy handlers while `VITE_WORKSPACE_V2_INTAKE_ENABLED=false`, even after the internal Workspace V2 is activated. Apply database migrations before changing either flag. Workspace activation requires a separate approved build and a successful login by an existing production administrator. Intake activation requires its own anti-abuse readiness check.

Transactional delivery is independent of bulk marketing. After separate approval and configuration of `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY`, `RESEND_API_KEY`, `RESEND_FROM_EMAIL`, `APPLICATION_TO_EMAIL` and `OUTBOX_WORKER_SECRET`, an authenticated scheduler must `POST /api/process-email-outbox` with `Authorization: Bearer <OUTBOX_WORKER_SECRET>`. Then, and only then, set `EMAIL_DELIVERY_ENABLED=true`; leave `MARKETING_DISPATCH_ENABLED=false`.

Production uses the Supabase-managed `pg_cron` and `pg_net` extensions. The active job is named `workspace-outbox-every-minute`, runs once per minute, and reads its bearer token dynamically from the Vault secret `workspace_outbox_worker_secret`; the secret must never be embedded in `cron.job` or source control.

The SQL rollback file is destructive and staging-only. Production rollback is: leave/revert the Workspace feature flag to false, keep legacy tables and authentication online, and use a reviewed corrective migration or the verified logical backup. Never run the staging rollback against production.

## Patch 1 database compatibility

Apply only the three `20261129` Patch 1 migrations in order after confirming the release completion and private-grants migrations. The booking and ledger migrations restrict browser and service-role writes to the existing administrative commands. Deploy the Workspace UI together with the database release. During deployment, the old client can still read the workspace and create its first booking for a lead. Its direct passenger writes and receipt confirmations without transaction evidence are rejected by design.

Before production approval, have the owner supply migration history and a verified restore point, or grant scoped read access for those checks and a read-only SQL audit. Compare the production function signatures, owners, grants, RLS, legacy enquiry policies and intake/worker configuration with the staging baseline. Check existing ledger currency mismatches and collisions after uppercasing and collapsing whitespace in payment and refund references. Resolve any conflicts with the owner before applying the ledger migration. Review historical bookings without a valid departure or from a departure with unset or insufficient capacity. The booking migration preserves those records and enforces capacity on future confirmations and capacity edits.

Only open departures with configured capacity can be confirmed. Confirmed and completed bookings occupy seats. Provisional bookings leave seats available. Cancellation releases seats while preserving financial records, and requires a zero net received balance. Existing pending receipts may be reconciled after cancellation with a transaction ID and the actual pre-cancellation receipt time. For new confirmed receipts, use the actual bank transaction ID or numbered receipt. Use a stable account or register prefix if identifiers can repeat between sources. Historic rows without transaction evidence require manual reconciliation. New ordinary payments use AUD. Historical pending receipts and refunds remain in the booking currency.

Run `001_workspace_2_security.test.sql` and `002_workspace_patch_1.test.sql` on isolated staging with `psql -X -v ON_ERROR_STOP=1 -f <file>`. Both contracts roll back their transactions. Run `node tests/workspace-patch1-concurrency.mjs` on a disposable loopback PostgreSQL restore with the migrations applied. Set `PATCH1_TEST_DSN` to that database, whose name must start with `patch1`, and set `PATCH1_TEST_PSQL` if `psql` is outside PATH. The concurrency tests commit synthetic fixtures only in that disposable database. Keep email delivery disabled and do not run the outbox worker against either test fixture set.

## Patch 2 database compatibility

Apply `20261129103000_workspace_catalogue_availability.sql` then `20261129104000_workspace_guarded_proposals.sql` after Patch 1. Reload the PostgREST schema and coordinate the matching Workspace frontend release. The old proposals UI attempts direct table writes, which are denied after the migration. Before production approval, inspect incompatible proposal relationships, existing booking links by accepted proposal, legacy catalogue terms, and production role grants. Resolve any duplicate accepted-proposal booking links with the owner before creating the unique index. The migrations leave historical proposal and booking rows intact. Historical proposals without immutable snapshots can be revised into a new draft for further issue, acceptance or conversion. An existing proposal-linked booking is returned on a conversion retry.

The quoted total is authoritative. New proposals use AUD, store the offer and departure terms, and expire at the start of the day after the stated Australia/Sydney expiry date. An offer for a solo traveller must explicitly use the solo pricing basis. Alternative products, price overrides, and quote revisions require recorded reasons. The Sent status records a manual action. Conversion is provisional and uses the accepted terms. If the departure dates change afterwards, confirmation requires commercial review and revised terms.

Public intake selects an eligible departure by product, current dates and remaining seats. Signature Journey may still use a planning departure. Intake retains an enquiry without a departure when none is suitable. The advertised Carnaval names, dates and prices remain in `src/carnavalContent.js`. Workspace catalogue edits do not update that content, so reconcile advertised terms before publishing a commercial catalogue change.

Run `003_workspace_patch_2.test.sql` alongside the prior SQL contracts on isolated staging. Point the existing concurrency runner at a disposable loopback database whose name starts with `patch2` to exercise concurrent acceptance and conversion as well as the Patch 1 races.

## Patch 3 marketing and reporting

Apply `20261129105000_workspace_marketing_integrity.sql` after Patch 2. The public V2 intake client keeps the first touch and latest explicit touch in per-tab session storage. It stores allowlisted campaign fields, landing pathname and referrer origin. Direct visits are explicit. Missing historical attribution remains unknown. A campaign link uses the public site and the immutable public campaign code. Active campaign codes take precedence over legacy aliases, and ambiguous legacy aliases remain unattributed.

Marketing dispatch stays disabled. Staff can record documented customer withdrawals and contact suppressions. Staff cannot create promotional opt-in. Verified grants require customer evidence tied to the channel and the exact contact point and value. Old unsupported grants remain in history and confer no eligibility. Existing global suppressions remain in force until explicitly lifted. Transactional outbox rules are unchanged.

Dashboard dates use Australia/Sydney. Unique customers and enquiries count distinct identifiers within the selected enquiry cohort. Follow-ups and stage counts describe the current state of those leads. Proposal counts use creation, issue or acceptance dates as labelled. Booking counts use provisioning, confirmation or cancellation dates. Ledger counts use received or completed dates and retain transactions associated with cancelled bookings. Outstanding is the current balance of selected active bookings. Amounts stay in their original currencies. Funnel rates count distinct cohort enquiries with at least one active confirmed or completed booking, divided by cohort enquiries. Sales values and booking counts are separate from the enquiry-based rates.

## Patch 4 agency terms

Apply `20261129110000_workspace_agency_compensation.sql` after Patch 3. Active agency referrals are captured as unverified. Staff review the association with a recorded reason before the proposal or booking. Accepted proposals carry their agency attribution into the booking. Existing associations without review evidence remain historical and unverified.

Effective dates use Sydney calendar days. The start date is inclusive and the end date is exclusive. A product-specific agreement takes precedence over the default for that partner, and overlaps for the same partner and product scope are rejected. New agreements use AUD. A legacy percentage is preserved and remains pending if its commercial basis is unspecified. An explicitly configured agreed-total basis uses integer minor units and rounds down to the nearest minor unit.

Provisional bookings create no compensation. Confirmation snapshots the effective terms and computes an estimate where sufficient evidence exists. All newly calculated values remain pending review. Refunds and cancellations add review flags and preserve the calculation and historical payment state. The zero-net-receipts booking cancellation guard still applies.

See [production readiness](production-release-readiness.md) for the coordinated rollout, recoverability checks, and read-only inventory.

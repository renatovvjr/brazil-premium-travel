begin;

-- Legacy public forms still use their existing INSERT policies. Only admins
-- may read or update historical enquiries through the authenticated role.
do $$
begin
  if to_regclass('public.leads') is not null then
    alter policy "Authenticated users can read leads" on public.leads
      using ((select public.workspace_is_admin()));
    alter policy "Authenticated users can update leads" on public.leads
      using ((select public.workspace_is_admin()))
      with check ((select public.workspace_is_admin()));
  end if;

  if to_regclass('public.luxury_applications') is not null then
    alter policy "Authenticated users can read luxury applications" on public.luxury_applications
      using ((select public.workspace_is_admin()));
    alter policy "Authenticated users can update luxury applications" on public.luxury_applications
      using ((select public.workspace_is_admin()))
      with check ((select public.workspace_is_admin()));
  end if;
end;
$$;

-- TRUNCATE, TRIGGER and REFERENCES are outside row-level security. The
-- legacy form and Workspace paths need none of these privileges.
do $$
declare
  legacy_table text;
begin
  foreach legacy_table in array array['leads', 'luxury_applications'] loop
    if to_regclass(format('public.%I', legacy_table)) is not null then
      execute format(
        'revoke truncate, trigger, references on public.%I from public, anon, authenticated',
        legacy_table
      );
    end if;
  end loop;
end;
$$;

commit;

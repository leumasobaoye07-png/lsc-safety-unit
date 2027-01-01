-- Living Shield: lock tables. Run only after the RPC client (001) is deployed.
-- RLS on + no policies = anon/authenticated get nothing directly; only the
-- SECURITY DEFINER lsc_* functions can touch the data.
do $$ declare t text; begin
  foreach t in array array['members','messages','emergency_alerts','clock_events','incidents',
                           'announcements','cover_requests','special_events','absence_notes','push_subscriptions']
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- Realtime no longer used by Living Shield.
do $$ declare t text; begin
  foreach t in array array['messages','emergency_alerts','clock_events','announcements','cover_requests'] loop
    if exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime drop table public.%I', t);
    end if;
  end loop;
end $$;

-- Schema lint (spec 4.6.5, 4.6.6): RLS everywhere, pinned search paths, guarded definer functions.
begin;
select plan(6);

select is_empty(
  $$ select c.relname from pg_class c
     where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p') and not c.relrowsecurity $$,
  'every public table has row-level security enabled'
);

select is_empty(
  $$ select p.oid::regprocedure::text from pg_proc p
     where p.pronamespace in ('public'::regnamespace, 'private'::regnamespace) and p.prosecdef
       and not coalesce('search_path=""' = any(p.proconfig), false) $$,
  'every security definer function pins search_path to empty'
);

-- Add a function here only together with its guard.
select set_eq(
  $$ select p.proname::text from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prosecdef $$,
  array['get_my_account', 'complete_onboarding', 'create_listing', 'update_listing', 'close_listing',
        'reopen_listing', 'delete_listing', 'mark_sold_elsewhere', 'favorite_counts',
        'get_or_create_chat', 'send_message', 'mark_read', 'set_chat_muted', 'leave_chat',
        'propose_trade', 'accept_trade', 'decline_trade', 'withdraw_trade', 'cancel_trade', 'confirm_trade',
        'submit_review', 'register_push_token', 'unregister_push_token',
        'check_in', 'purchase_item', 'equip_item', 'get_wallet',
        'report', 'block_user', 'unblock_user', 'admin_queue', 'admin_open_case_data', 'admin_resolve_report',
        'admin_set_hidden', 'admin_enforce', 'admin_set_config',
        'open_dispute', 'respond_dispute', 'withdraw_dispute', 'admin_resolve_dispute', 'set_consent',
        'public_profile', 'offer_counts', 'change_display_name', 'log_events',
        'delete_account', 'media_purge_due', 'media_purge_finish', 'listing_preview',
        'counter_trade', 'propose_coin_flip', 'call_coin_flip', 'cancel_coin_flip',
        'create_auction', 'place_bid', 'offer_to_runner_up'],
  'security definer functions in public match the allowlist'
);

select is_empty(
  $$ select p.proname from pg_proc p
     where p.pronamespace = 'public'::regnamespace and p.prosecdef
       and p.prosrc !~ 'private\.require_(user|admin|service)\(' $$,
  'every security definer function in public calls a guard'
);

select is_empty(
  $$ select p.oid::regprocedure::text from pg_proc p
     where p.pronamespace in ('public'::regnamespace, 'private'::regnamespace)
       and p.prokind = 'f' and has_function_privilege('anon', p.oid, 'execute')
       and p.prorettype <> 'trigger'::regtype $$,
  'anon can execute no function'
);

-- Policies may call these private helpers; nothing else in private is callable by users.
select set_eq(
  $$ select p.proname::text from pg_proc p
     where p.pronamespace = 'private'::regnamespace and p.prokind = 'f'
       and has_function_privilege('authenticated', p.oid, 'execute') $$,
  array['my_live_campus_id', 'my_block_list', 'is_chat_party', 'can_join_topic', 'can_see_evidence'],
  'authenticated can execute only the allowlisted private helpers'
);

select * from finish();
rollback;

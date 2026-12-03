-- Auctions (LST-16, spec 4.10.6): a single-item listing sold to the highest bidder, modeled on eBay.
-- Bidders enter the most they would pay and the server bids for them in eBay's increments (proxy
-- bidding), so the price is the runner-up's maximum plus one increment. An auction ends at a fixed time,
-- or, with sudden death on, only once nobody has bid for the seller's chosen number of seconds. The
-- winner and the seller then agree on a meetup in chat at the winning price; the item stays the winner's
-- for 48 hours. The item's price follows the current bid, so feeds, search, sorting and the trade sheet
-- need no changes.

alter type public.penalty_reason add value if not exists 'auction_backout';

update public.app_config
set value = jsonb_set(value, '{penalties,auction_backout}', '1')
where key = 'rank_rules';

create table public.auctions (
  listing_id           uuid primary key references public.listings on delete cascade,
  item_id              uuid not null references public.items on delete cascade,
  start_cents          integer not null check (start_cents between 100 and 10000000),
  buy_now_cents        integer check (buy_now_cents between 101 and 10000000),
  sudden_death_seconds integer check (sudden_death_seconds between 10 and 3600),
  ends_at              timestamptz not null,
  status               text not null default 'live' check (status in ('live', 'ended', 'cancelled')),
  current_cents        integer not null,
  leader_id            uuid references public.profiles,
  bid_count            integer not null default 0,
  reminded             boolean not null default false,   -- "ending soon" sent
  winner_id            uuid references public.profiles,
  winning_cents        integer,
  claim_until          timestamptz,                       -- the item is the winner's until then
  claim_checked        boolean not null default false,    -- the backout check ran for this winner
  passed_over          uuid[] not null default '{}',      -- earlier winners who backed out
  created_at           timestamptz not null default now(),
  check (buy_now_cents is null or buy_now_cents > start_cents)
);

-- Every bid, kept for the proxy calculation; a bidder's maximum is their highest bid. Bidders read only
-- their own, since maximums are secret.
create table public.bids (
  id         uuid primary key default gen_random_uuid(),
  listing_id uuid not null references public.auctions on delete cascade,
  bidder_id  uuid not null references public.profiles,
  max_cents  integer not null check (max_cents between 100 and 10000000),
  created_at timestamptz not null default clock_timestamp()   -- orders bids within one transaction too
);

create index auctions_due_idx on public.auctions (ends_at) where status = 'live';
create index auctions_claim_idx on public.auctions (claim_until) where status = 'ended' and not claim_checked;
create index bids_listing_idx on public.bids (listing_id, max_cents desc, created_at);
create index bids_bidder_idx on public.bids (bidder_id);

alter table public.auctions enable row level security;
alter table public.bids enable row level security;
-- An auction is as visible as its listing; the subquery applies the listings policy.
create policy auctions_select on public.auctions for select to authenticated
  using (exists (select 1 from public.listings l where l.id = listing_id));
create policy bids_select on public.bids for select to authenticated using (bidder_id = (select auth.uid()));

-- Helpers ------------------------------------------------------------------------------------------

-- eBay's bid increments for a price in cents.
create function private.bid_increment(p_cents integer) returns integer
language sql immutable set search_path = '' as $$
  select case
    when p_cents < 100 then 5       when p_cents < 500 then 25     when p_cents < 2500 then 50
    when p_cents < 10000 then 100   when p_cents < 25000 then 250  when p_cents < 50000 then 500
    when p_cents < 100000 then 1000 when p_cents < 250000 then 2500 when p_cents < 500000 then 5000
    else 10000 end;
$$;

create function private.money(p_cents integer) returns text
language sql immutable set search_path = '' as $$
  select '$' || case when p_cents % 100 = 0 then (p_cents / 100)::text
                     else to_char(p_cents / 100.0, 'FM9999990.00') end;
$$;

-- The auction as the app shows it, with the caller's own maximum and the server clock, so a countdown
-- of a few seconds does not depend on the phone's clock.
create function public.auction_state(p_listing_id uuid) returns jsonb
language sql stable set search_path = '' as $$
  select to_jsonb(a) - 'passed_over' || jsonb_build_object(
    'my_max', (select max(b.max_cents) from public.bids b where b.listing_id = a.listing_id and b.bidder_id = auth.uid()),
    'server_now', now())
  from public.auctions a
  where a.listing_id = p_listing_id;
$$;

-- Hands the item to a winner: their chat with the seller (opened if needed) gets a card, both sides are
-- notified, and the item is theirs for 48 hours at the winning price.
create function private.award_auction(p_listing_id uuid, p_winner uuid, p_cents integer) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_listing public.listings;
  v_chat    uuid;
  v_winner  text;
begin
  select * into v_listing from public.listings where id = p_listing_id;
  update public.auctions
  set status = 'ended', winner_id = p_winner, winning_cents = p_cents, claim_until = now() + interval '48 hours',
      claim_checked = false
  where listing_id = p_listing_id;
  perform set_config('campus.auction_price', 'on', true);
  update public.items set price_cents = p_cents
  where id = (select item_id from public.auctions where listing_id = p_listing_id);
  perform set_config('campus.auction_price', 'off', true);

  select id into v_chat from public.chats where listing_id = p_listing_id and member_id = p_winner and closed_at is null;
  if v_chat is null then
    insert into public.chats (listing_id, owner_id, member_id) values (p_listing_id, v_listing.owner_id, p_winner)
    returning id into v_chat;
    insert into public.chat_reads (chat_id, user_id) values (v_chat, v_listing.owner_id), (v_chat, p_winner);
  end if;
  perform private.post_system_message(v_chat, jsonb_build_object('event', 'auction_won', 'user_id', p_winner,
                                                                 'cents', p_cents), null);

  select display_name into v_winner from public.profiles where id = p_winner;
  perform private.push(array[p_winner], 'trades', 'You won the auction',
                       v_listing.title || ' for ' || private.money(p_cents) || '. Agree on a meetup in chat within 48 hours.',
                       jsonb_build_object('type', 'chat', 'chat_id', v_chat));
  perform private.push(array[v_listing.owner_id], 'trades', 'Your auction ended',
                       v_listing.title || ' sold for ' || private.money(p_cents) || ' to ' || coalesce(v_winner, 'the winner') || '.',
                       jsonb_build_object('type', 'chat', 'chat_id', v_chat));
end;
$$;

-- Guards -------------------------------------------------------------------------------------------

-- No trades while bidding is open; after it, only the winner trades, at the winning price, until the
-- claim ends. Counter offers go through propose_trade and meet the same rule.
create function private.auction_trade_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_auction public.auctions;
begin
  select * into v_auction from public.auctions where listing_id = new.listing_id;
  if not found then
    return new;
  elsif v_auction.status = 'live' then
    raise exception using errcode = 'P0001', message = 'AUCTION_LIVE';
  elsif v_auction.winner_id is not null and now() < v_auction.claim_until then
    if new.buyer_id <> v_auction.winner_id then
      raise exception using errcode = 'P0001', message = 'ITEM_UNAVAILABLE';
    elsif new.total_cents <> v_auction.winning_cents then
      perform private.fail('VALIDATION_FAILED', 'total_cents');
    end if;
  end if;
  return new;
end;
$$;

-- While bidding is open the price moves only with bids. The seller can end it early only while nobody
-- has bid; closing, deleting or selling elsewhere then cancels it. Account deletion and admins (no
-- signed-in owner) can always end it.
create function private.auction_item_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_auction public.auctions;
begin
  select * into v_auction from public.auctions where item_id = new.id and status = 'live' for update;
  if not found then
    return new;
  end if;
  if new.price_cents <> old.price_cents and current_setting('campus.auction_price', true) is distinct from 'on' then
    raise exception using errcode = 'P0001', message = 'AUCTION_LIVE';
  end if;
  if new.status = 'sold' and old.status <> 'sold' then
    if v_auction.bid_count > 0 and auth.uid() = (select owner_id from public.listings where id = new.listing_id) then
      raise exception using errcode = 'P0001', message = 'AUCTION_HAS_BIDS';
    end if;
    update public.auctions set status = 'cancelled' where listing_id = v_auction.listing_id;
  end if;
  return new;
end;
$$;

create function private.auction_listing_guard() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_auction public.auctions;
begin
  if not ((new.deleted_at is not null and old.deleted_at is null) or (new.status = 'closed' and old.status <> 'closed')) then
    return new;
  end if;
  select * into v_auction from public.auctions where listing_id = new.id and status = 'live' for update;
  if found then
    if v_auction.bid_count > 0 and auth.uid() = new.owner_id then
      raise exception using errcode = 'P0001', message = 'AUCTION_HAS_BIDS';
    end if;
    update public.auctions set status = 'cancelled' where listing_id = new.id;
  end if;
  return new;
end;
$$;

create trigger trades_auction_guard before insert on public.trades
  for each row execute function private.auction_trade_guard();
create trigger items_auction_guard before update on public.items
  for each row execute function private.auction_item_guard();
create trigger listings_auction_guard before update on public.listings
  for each row execute function private.auction_listing_guard();

-- Functions ----------------------------------------------------------------------------------------

-- Posts a single-item listing as an auction. p_auction: start price from the item, duration_days
-- (1, 3, 5 or 7), optional buy_now_cents, optional sudden_death_seconds (10 to 3600). A retry with the
-- same request id returns the first result.
create function public.create_auction(p_listing jsonb, p_auction jsonb, p_request_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid     uuid := private.require_user();
  v_listing jsonb;
  v_item    jsonb;
  v_days    int := (p_auction ->> 'duration_days')::int;
  v_sudden  int := (p_auction ->> 'sudden_death_seconds')::int;
  v_buy_now int := (p_auction ->> 'buy_now_cents')::int;
begin
  if p_listing ->> 'kind' is distinct from 'item' then
    perform private.fail('VALIDATION_FAILED', 'kind');
  elsif v_days is null or v_days not in (1, 3, 5, 7) then
    perform private.fail('VALIDATION_FAILED', 'duration_days');
  elsif v_sudden is not null and v_sudden not between 10 and 3600 then
    perform private.fail('VALIDATION_FAILED', 'sudden_death_seconds');
  elsif coalesce((p_listing #>> '{items,0,price_cents}')::int, 0) < 100 then
    perform private.fail('VALIDATION_FAILED', 'price_cents');
  elsif v_buy_now is not null and v_buy_now <= (p_listing #>> '{items,0,price_cents}')::int then
    perform private.fail('VALIDATION_FAILED', 'buy_now_cents');
  end if;

  v_listing := public.create_listing(p_listing, p_request_id);
  v_item := v_listing -> 'items' -> 0;
  insert into public.auctions (listing_id, item_id, start_cents, current_cents, buy_now_cents, sudden_death_seconds, ends_at)
  values ((v_listing ->> 'id')::uuid, (v_item ->> 'id')::uuid, (v_item ->> 'price_cents')::int,
          (v_item ->> 'price_cents')::int, v_buy_now, v_sudden, now() + make_interval(days => v_days))
  on conflict (listing_id) do nothing;
  return v_listing || jsonb_build_object('auction', public.auction_state((v_listing ->> 'id')::uuid));
end;
$$;

-- Places or raises the caller's maximum. The price becomes the runner-up's maximum plus one increment,
-- capped at the leader's maximum; on a tie the earlier bid leads. A maximum at or above the buy-now price
-- before the first bid wins at once. With sudden death, a bid that changes the price or the leader moves
-- the end to that many seconds after it.
create function public.place_bid(p_listing_id uuid, p_max_cents integer) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid     uuid := private.require_user();
  v_auction public.auctions;
  v_listing public.listings;
  v_mine    int;
  v_min     int;
  v_leader  uuid;
  v_top     int;
  v_second  int;
  v_price   int;
begin
  select * into v_auction from public.auctions where listing_id = p_listing_id for update;
  -- The listings policy, applied by hand since this function bypasses RLS.
  select * into v_listing from public.listings l
  where l.id = p_listing_id and l.deleted_at is null and not l.hidden and l.status = 'active'
    and (l.visibility = 'open' or l.campus_id = private.my_live_campus_id());
  if v_auction.listing_id is null or v_listing.id is null then
    raise exception using errcode = 'P0001', message = 'NOT_FOUND';
  elsif v_listing.owner_id = v_uid then
    raise exception using errcode = 'P0001', message = 'SELF_ACTION';
  elsif v_listing.owner_id = any (private.my_block_list()) then
    raise exception using errcode = 'P0001', message = 'BLOCKED';
  elsif v_auction.status <> 'live' or now() >= v_auction.ends_at then
    raise exception using errcode = 'P0001', message = 'AUCTION_ENDED';
  elsif p_max_cents is null or p_max_cents > 10000000 then
    perform private.fail('VALIDATION_FAILED', 'max_cents');
  end if;

  select max(max_cents) into v_mine from public.bids where listing_id = p_listing_id and bidder_id = v_uid;
  v_min := case when v_auction.leader_id = v_uid then v_mine + 1
                when v_auction.leader_id is null then v_auction.start_cents
                else v_auction.current_cents + private.bid_increment(v_auction.current_cents) end;
  if p_max_cents < v_min then
    raise exception using errcode = 'P0001', message = 'BID_TOO_LOW', detail = json_build_object('min_cents', v_min)::text;
  end if;
  insert into public.bids (listing_id, bidder_id, max_cents) values (p_listing_id, v_uid, p_max_cents);

  if v_auction.buy_now_cents is not null and v_auction.bid_count = 0 and p_max_cents >= v_auction.buy_now_cents then
    update public.auctions set leader_id = v_uid, current_cents = buy_now_cents, bid_count = 1, ends_at = now()
    where listing_id = p_listing_id;
    perform private.award_auction(p_listing_id, v_uid, v_auction.buy_now_cents);
    return public.auction_state(p_listing_id);
  end if;

  select bidder_id, max_cents into v_leader, v_top
  from public.bids where listing_id = p_listing_id order by max_cents desc, created_at limit 1;
  select max(max_cents) into v_second from public.bids where listing_id = p_listing_id and bidder_id <> v_leader;
  v_price := case when v_second is null then v_auction.start_cents
                  else greatest(v_auction.start_cents, least(v_top, v_second + private.bid_increment(v_second))) end;

  update public.auctions
  set leader_id = v_leader, current_cents = v_price, bid_count = bid_count + 1,
      ends_at = case when sudden_death_seconds is not null
                          and (v_price <> v_auction.current_cents or v_leader is distinct from v_auction.leader_id)
                     then greatest(ends_at, now() + make_interval(secs => sudden_death_seconds)) else ends_at end
  where listing_id = p_listing_id;
  perform set_config('campus.auction_price', 'on', true);
  update public.items set price_cents = v_price where id = v_auction.item_id and price_cents <> v_price;
  perform set_config('campus.auction_price', 'off', true);

  if v_auction.leader_id is not null and v_auction.leader_id <> v_leader then
    perform private.push(array[v_auction.leader_id], 'trades', 'You were outbid',
                         v_listing.title || ' is now ' || private.money(v_price) || '.',
                         jsonb_build_object('type', 'listing', 'listing_id', p_listing_id));
  end if;
  return public.auction_state(p_listing_id);
end;
$$;

-- After a winner backs out, the seller offers the item to the highest bidder who has not had it yet, at
-- that bidder's maximum, as eBay's second chance offer does.
create function public.offer_to_runner_up(p_listing_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid     uuid := private.require_user();
  v_auction public.auctions;
  v_next    uuid;
  v_cents   int;
begin
  perform private.own_listing(p_listing_id, v_uid);
  select * into v_auction from public.auctions where listing_id = p_listing_id for update;
  if not found or v_auction.status <> 'ended' or v_auction.winner_id is null or not v_auction.claim_checked
     or exists (select 1 from public.trades where listing_id = p_listing_id and status in ('accepted', 'completed', 'disputed')) then
    raise exception using errcode = 'P0001', message = 'INVALID_STATE';
  end if;
  select bidder_id, max(max_cents) into v_next, v_cents
  from public.bids
  where listing_id = p_listing_id and bidder_id <> all (v_auction.passed_over || v_auction.winner_id)
  group by bidder_id
  order by max(max_cents) desc, min(created_at)
  limit 1;
  if v_next is null then
    raise exception using errcode = 'P0001', message = 'NOT_FOUND';
  end if;
  update public.auctions set passed_over = passed_over || winner_id where listing_id = p_listing_id;
  perform private.award_auction(p_listing_id, v_next, v_cents);
  return public.auction_state(p_listing_id);
end;
$$;

-- Job ----------------------------------------------------------------------------------------------

-- Every minute: end auctions whose time is up, remind bidders an hour before the end, and close winners'
-- claims after 48 hours. A winner who never proposed a meetup, and whose item was not traded, backed out:
-- a penalty for them, and the seller may offer it to the next bidder. Bids after the end are refused by
-- place_bid, so the minute this job may lag never changes who wins.
create function private.auctions_advance() returns int
language plpgsql security definer set search_path = '' as $$
declare
  v_auction public.auctions;
  v_title   text;
  v_owner   uuid;
  v_rules   jsonb := (select value from public.app_config where key = 'rank_rules');
  v_count   int := 0;
begin
  if not pg_try_advisory_xact_lock(hashtext('auctions-advance')) then
    return 0;
  end if;

  for v_auction in
    select * from public.auctions where status = 'live' and ends_at <= now() order by ends_at limit 500
    for update skip locked
  loop
    begin
      select title, owner_id into v_title, v_owner from public.listings where id = v_auction.listing_id;
      if v_auction.leader_id is null then
        update public.auctions set status = 'ended' where listing_id = v_auction.listing_id;
        perform private.push(array[v_owner], 'trades', 'Your auction ended with no bids',
                             v_title || ' now sells at ' || private.money(v_auction.start_cents) || '.',
                             jsonb_build_object('type', 'listing', 'listing_id', v_auction.listing_id));
      else
        perform private.award_auction(v_auction.listing_id, v_auction.leader_id, v_auction.current_cents);
      end if;
      v_count := v_count + 1;
    exception when others then
      raise warning 'auctions-advance: auction % failed: %', v_auction.listing_id, sqlerrm;
    end;
  end loop;

  for v_auction in
    select * from public.auctions
    where status = 'live' and not reminded and ends_at <= now() + interval '1 hour' and ends_at > created_at + interval '1 hour'
    for update skip locked
  loop
    update public.auctions set reminded = true where listing_id = v_auction.listing_id;
    perform private.push(array(select distinct bidder_id from public.bids where listing_id = v_auction.listing_id),
                         'trades', 'Auction ending soon',
                         (select title from public.listings where id = v_auction.listing_id) || ' ends in an hour at '
                           || private.money(v_auction.current_cents) || '.',
                         jsonb_build_object('type', 'listing', 'listing_id', v_auction.listing_id));
  end loop;

  for v_auction in
    select * from public.auctions where status = 'ended' and not claim_checked and claim_until <= now()
    for update skip locked
  loop
    begin
      update public.auctions set claim_checked = true where listing_id = v_auction.listing_id;
      if not exists (select 1 from public.trades t
                     where t.listing_id = v_auction.listing_id and t.buyer_id = v_auction.winner_id
                       and (t.proposed_by = v_auction.winner_id or t.status in ('accepted', 'completed', 'disputed'))) then
        insert into public.penalties (user_id, reason, points, source_type, source_id, expires_at)
        values (v_auction.winner_id, 'auction_backout', coalesce((v_rules #>> '{penalties,auction_backout}')::int, 1),
                'auction', v_auction.listing_id, now() + make_interval(days => (v_rules ->> 'penalty_window_days')::int))
        on conflict do nothing;
        perform private.mark_rank_dirty(v_auction.winner_id);
        perform private.push(array[(select owner_id from public.listings where id = v_auction.listing_id)], 'trades',
                             'The winner did not follow through',
                             'You can offer ' || (select title from public.listings where id = v_auction.listing_id)
                               || ' to the next bidder, or sell it to anyone.',
                             jsonb_build_object('type', 'listing', 'listing_id', v_auction.listing_id));
      end if;
    exception when others then
      raise warning 'auctions-advance: claim % failed: %', v_auction.listing_id, sqlerrm;
    end;
  end loop;
  return v_count;
end;
$$;

-- Grants and schedule ------------------------------------------------------------------------------

revoke execute on function private.bid_increment(integer), private.money(integer),
  private.award_auction(uuid, uuid, integer), private.auction_trade_guard(), private.auction_item_guard(),
  private.auction_listing_guard(), private.auctions_advance() from public, anon, authenticated;
revoke execute on function public.auction_state(uuid), public.create_auction(jsonb, jsonb, uuid),
  public.place_bid(uuid, integer), public.offer_to_runner_up(uuid) from public, anon;
grant execute on function public.auction_state(uuid), public.create_auction(jsonb, jsonb, uuid),
  public.place_bid(uuid, integer), public.offer_to_runner_up(uuid) to authenticated;

select cron.schedule('auctions-advance', '* * * * *', 'select private.auctions_advance()');

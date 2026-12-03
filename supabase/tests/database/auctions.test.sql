-- Auctions (LST-16, spec 4.10.6): creation rules, proxy bidding in eBay's increments, who may bid, the
-- end and the winner's chat, trades only for the winner at the winning price, sudden death, buy now,
-- backing out with the runner-up offer, and ending early.
begin;
\ir _helpers.psql
select plan(39);
select tests.build_matrix();

create function tests.auction_as(p_name text, p_auction jsonb, p_extra jsonb default '{}') returns uuid
language plpgsql as $$
declare
  v_id uuid;
begin
  perform tests.login_as(tests.user_id(p_name));
  v_id := (public.create_auction(tests.listing_payload(tests.user_id(p_name), '{"visibility": "open"}'::jsonb || p_extra),
                                 p_auction, gen_random_uuid()) ->> 'id')::uuid;
  perform set_config('role', 'none', true);
  return v_id;
end;
$$;

create function tests.bid_as(p_name text, p_listing uuid, p_cents int) returns jsonb
language plpgsql as $$
declare
  v_state jsonb;
begin
  perform tests.login_as(tests.user_id(p_name));
  v_state := public.place_bid(p_listing, p_cents);
  perform set_config('role', 'none', true);
  return v_state;
end;
$$;

create function tests.propose_as(p_name text, p_listing uuid, p_cents int) returns jsonb
language plpgsql as $$
declare
  v_chat  uuid;
  v_trade jsonb;
begin
  perform tests.login_as(tests.user_id(p_name));
  v_chat := (public.get_or_create_chat(p_listing) ->> 'chat_id')::uuid;
  v_trade := public.propose_trade(v_chat, jsonb_build_object(
    'item_ids', (select jsonb_agg(id) from public.items where listing_id = p_listing), 'total_cents', p_cents,
    'meet_at', now() + interval '1 day', 'place_text', 'Union'), gen_random_uuid());
  perform set_config('role', 'none', true);
  return v_trade;
end;
$$;

grant execute on function tests.auction_as(text, jsonb, jsonb), tests.bid_as(text, uuid, int),
  tests.propose_as(text, uuid, int) to authenticated;

-- Creation.
select tests.login_as(tests.user_id('alpha1'));
select throws_ok($$ select public.create_auction(tests.listing_payload(tests.user_id('alpha1'), '{"kind": "bundle"}'),
  '{"duration_days": 3}', gen_random_uuid()) $$, 'P0001', 'VALIDATION_FAILED', 'only single items go to auction');
select throws_ok($$ select public.create_auction(tests.listing_payload(tests.user_id('alpha1')),
  '{"duration_days": 2}', gen_random_uuid()) $$, 'P0001', 'VALIDATION_FAILED', 'durations are 1, 3, 5 or 7 days');
select throws_ok($$ select public.create_auction(tests.listing_payload(tests.user_id('alpha1')),
  '{"duration_days": 3, "buy_now_cents": 4000}', gen_random_uuid()) $$, 'P0001', 'VALIDATION_FAILED',
  'buy now must be above the start price');
select throws_ok($$ select public.create_auction(tests.listing_payload(tests.user_id('alpha1')),
  '{"duration_days": 3, "sudden_death_seconds": 5}', gen_random_uuid()) $$, 'P0001', 'VALIDATION_FAILED',
  'sudden death waits 10 seconds at least');
reset role;

select tests.remember('a', tests.auction_as('alpha1', '{"duration_days": 3}'));
select is((select status || ' ' || current_cents || ' ' || bid_count from public.auctions where listing_id = tests.id('a')),
  'live 4000 0', 'an auction starts live at its start price');
select ok((select ends_at between now() + interval '71 hours' and now() + interval '73 hours' from public.auctions
  where listing_id = tests.id('a')), 'and ends after its duration');

-- Who may bid.
select throws_ok($$ select tests.bid_as('alpha1', tests.id('a'), 5000) $$, 'P0001', 'SELF_ACTION', 'sellers cannot bid on their own auction');
select tests.remember('campus', tests.auction_as('alpha1', '{"duration_days": 1}', '{"visibility": "campus"}'));
select throws_ok($$ select tests.bid_as('beta1', tests.id('campus'), 5000) $$, 'P0001', 'NOT_FOUND',
  'a campus-only auction is closed to other schools');
select throws_ok($$ select tests.bid_as('alpha2', tests.id('a'), 3000) $$, 'P0001', 'BID_TOO_LOW', 'the first bid meets the start price');

-- Proxy bidding.
select is(tests.bid_as('alpha2', tests.id('a'), 6000) ->> 'current_cents', '4000', 'a single bidder pays the start price');
select is(tests.bid_as('beta1', tests.id('a'), 5000) ->> 'current_cents', '5100',
  'a lower maximum lifts the price to it plus one increment');
select is((select leader_id from public.auctions where listing_id = tests.id('a')), tests.user_id('alpha2'),
  'and the higher maximum keeps the lead');
select throws_ok($$ select tests.bid_as('beta1', tests.id('a'), 5100) $$, 'P0001', 'BID_TOO_LOW',
  'a new bid beats the price by one increment');
select is(tests.bid_as('beta1', tests.id('a'), 7000) ->> 'current_cents', '6100', 'a higher maximum takes the lead at the old one plus an increment');
select is((select payload ->> 'title' from public.notifications where user_id = tests.user_id('alpha2')), 'You were outbid',
  'the old leader hears they were outbid');
select is(tests.bid_as('general1', tests.id('a'), 7000) ->> 'current_cents', '7000', 'a tying maximum raises the price to it');
select is((select leader_id from public.auctions where listing_id = tests.id('a')), tests.user_id('beta1'), 'and the earlier bid wins the tie');
select is((select price_cents from public.items where listing_id = tests.id('a')), 7000, 'the item price follows the bids');

select tests.login_as(tests.user_id('beta1'));
select is(public.auction_state(tests.id('a')) ->> 'my_max', '7000', 'bidders see their own maximum');
select is((select count(*)::int from public.bids), 2, 'and only their own bids');
reset role;

-- While live: no trades, no price edits, no ending early with bids.
select throws_ok($$ select tests.propose_as('alpha2', tests.id('a'), 7000) $$, 'P0001', 'AUCTION_LIVE', 'nobody trades while bidding is open');
select throws_ok($$ update public.items set price_cents = 100 where listing_id = tests.id('a') $$, 'P0001', 'AUCTION_LIVE',
  'the price moves only with bids');
select tests.login_as(tests.user_id('alpha1'));
select throws_ok($$ select public.close_listing(tests.id('a')) $$, 'P0001', 'AUCTION_HAS_BIDS', 'a seller cannot end an auction that has bids');
reset role;

-- The end.
update public.auctions set ends_at = now() - interval '1 second' where listing_id = tests.id('a');
select throws_ok($$ select tests.bid_as('alpha2', tests.id('a'), 9000) $$, 'P0001', 'AUCTION_ENDED', 'bids after the end are refused');
select is(private.auctions_advance(), 1, 'the job ends auctions whose time is up');
select is((select status || ' ' || winning_cents from public.auctions where winner_id = tests.user_id('beta1')), 'ended 7000',
  'the leader wins at the current price');
select is((select m.meta ->> 'event' from public.messages m join public.chats c on c.id = m.chat_id
           where c.listing_id = tests.id('a') and c.member_id = tests.user_id('beta1')), 'auction_won',
  'the winner''s chat with the seller opens with a card');
select throws_ok($$ select tests.propose_as('alpha2', tests.id('a'), 7000) $$, 'P0001', 'ITEM_UNAVAILABLE', 'only the winner trades the item');
select throws_ok($$ select tests.propose_as('beta1', tests.id('a'), 5000) $$, 'P0001', 'VALIDATION_FAILED', 'at the winning price');
select is(tests.propose_as('beta1', tests.id('a'), 7000) ->> 'status', 'proposed', 'the winner proposes a meetup at it');

-- Sudden death.
select tests.remember('sd', tests.auction_as('alpha1', '{"duration_days": 1, "sudden_death_seconds": 15}'));
update public.auctions set ends_at = now() + interval '5 seconds' where listing_id = tests.id('sd');
select ok((tests.bid_as('alpha2', tests.id('sd'), 5000) ->> 'ends_at')::timestamptz >= now() + interval '15 seconds',
  'with sudden death a late bid pushes the end to 15 seconds after it');

-- Buy now.
select tests.remember('bn', tests.auction_as('alpha1', '{"duration_days": 7, "buy_now_cents": 9000}'));
select is(tests.bid_as('alpha2', tests.id('bn'), 9000) ->> 'status', 'ended', 'meeting the buy-now price ends the auction');
select is((select winner_id from public.auctions where listing_id = tests.id('bn')), tests.user_id('alpha2'), 'with that bidder winning');

-- Backing out, and the runner-up offer.
select tests.remember('bo', tests.auction_as('alpha1', '{"duration_days": 1}'));
select tests.bid_as('alpha2', tests.id('bo'), 5000);
select tests.bid_as('beta1', tests.id('bo'), 6000);
update public.auctions set ends_at = now() - interval '1 second' where listing_id = tests.id('bo');
select private.auctions_advance();
update public.auctions set claim_until = now() - interval '1 second' where listing_id = tests.id('bo');
select private.auctions_advance();
select is((select reason::text from public.penalties where user_id = tests.user_id('beta1')), 'auction_backout',
  'a winner who never proposes a meetup within 48 hours gets a penalty');
select tests.login_as(tests.user_id('alpha1'));
select is(public.offer_to_runner_up(tests.id('bo')) ->> 'winning_cents', '5000', 'the seller offers it to the runner-up at their maximum');
reset role;
select is((select winner_id from public.auctions where listing_id = tests.id('bo')), tests.user_id('alpha2'), 'who becomes the winner');

-- Ending early without bids, and ending with none.
select tests.login_as(tests.user_id('alpha1'));
select public.close_listing(tests.id('campus'));
reset role;
select is((select status from public.auctions where listing_id = tests.id('campus')), 'cancelled', 'closing an auction without bids cancels it');
select tests.remember('none', tests.auction_as('alpha1', '{"duration_days": 1}'));
update public.auctions set ends_at = now() - interval '1 second' where listing_id = tests.id('none');
select private.auctions_advance();
select is(tests.propose_as('alpha2', tests.id('none'), 4000) ->> 'status', 'proposed',
  'an auction without bids becomes an ordinary listing at its start price');

select is((select schedule from cron.job where jobname = 'auctions-advance'), '* * * * *', 'the job runs every minute');

select * from finish();
rollback;

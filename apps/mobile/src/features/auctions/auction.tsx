import { useCallback, useEffect, useState } from "react";
import { Alert, Modal, Pressable, Text, View } from "react-native";

import { errorMessage } from "@/lib/errors";
import { formatDate, formatPrice, formatTimeLeft, parsePrice } from "@/lib/format";
import { supabase } from "@/lib/supabase";
import { Button } from "@/ui/Button";
import { Field } from "@/ui/Field";

// Auctions (LST-16, spec 4.10.6): the bid panel on a listing and the bid sheet.

export type Auction = {
  listing_id: string;
  start_cents: number;
  buy_now_cents: number | null;
  sudden_death_seconds: number | null;
  ends_at: string;
  status: "live" | "ended" | "cancelled";
  current_cents: number;
  leader_id: string | null;
  bid_count: number;
  winner_id: string | null;
  winning_cents: number | null;
  claim_until: string | null;
  claim_checked: boolean;
  my_max: number | null;
  server_now: string;
};

// eBay's increments, as the server applies them (private.bid_increment).
function increment(cents: number) {
  const steps: [number, number][] = [
    [100, 5],
    [500, 25],
    [2500, 50],
    [10000, 100],
    [25000, 250],
    [50000, 500],
    [100000, 1000],
    [250000, 2500],
    [500000, 5000],
  ];
  return steps.find(([below]) => cents < below)?.[1] ?? 10000;
}

export function minBid(auction: Auction, myId: string | undefined) {
  if (auction.leader_id === null) return auction.start_cents;
  if (auction.leader_id === myId) return (auction.my_max ?? auction.current_cents) + 1;
  return auction.current_cents + increment(auction.current_cents);
}

async function fetchAuction(listingId: string) {
  const { data } = await supabase.rpc("auction_state", { p_listing_id: listingId });
  return (data as Auction | null) ?? null;
}

// The auction for a listing, or null when it is not one. While bidding is open it reloads every 3
// seconds and ticks every second on the server's clock, since sudden death can end it within seconds.
export function useAuction(listingId: string | undefined) {
  const [auction, setAuction] = useState<Auction | null>(null);
  const [offset, setOffset] = useState(0);
  const [now, setNow] = useState(0);

  const apply = useCallback((next: Auction | null) => {
    setAuction(next);
    if (next) setOffset(new Date(next.server_now).getTime() - Date.now());
  }, []);
  const load = useCallback(async () => {
    if (listingId) apply(await fetchAuction(listingId));
  }, [listingId, apply]);

  useEffect(() => {
    if (!listingId) return;
    let alive = true;
    void fetchAuction(listingId).then((next) => alive && apply(next));
    return () => {
      alive = false;
    };
  }, [listingId, apply]);

  const live = auction?.status === "live";
  useEffect(() => {
    if (!live) return;
    const poll = setInterval(() => void load(), 3000);
    const tick = setInterval(() => setNow(Date.now()), 1000);
    return () => {
      clearInterval(poll);
      clearInterval(tick);
    };
  }, [live, load]);

  const left = auction && now ? new Date(auction.ends_at).getTime() - (now + offset) : null;
  return { auction, left, reload: load, setAuction };
}

export function AuctionPanel({
  auction,
  left,
  myId,
  mine,
}: {
  auction: Auction;
  left: number | null;
  myId: string | undefined;
  mine: boolean;
}) {
  const open = auction.status === "live" && (left === null || left > 0);
  const lines: string[] = [];
  if (open) {
    if (auction.leader_id === myId)
      lines.push(`You're the highest bidder, up to ${formatPrice(auction.my_max ?? 0)}.`);
    else if (auction.my_max) lines.push("You've been outbid.");
    if (auction.buy_now_cents && auction.bid_count === 0)
      lines.push(`Buy it now for ${formatPrice(auction.buy_now_cents)}.`);
    if (auction.sudden_death_seconds)
      lines.push(`Sudden death: ends once nobody bids for ${auction.sudden_death_seconds} seconds.`);
  } else if (auction.status === "cancelled") {
    lines.push("The seller ended this auction.");
  } else if (auction.winner_id === myId) {
    lines.push(
      `You won at ${formatPrice(auction.winning_cents ?? 0)}. Agree on a meetup in chat by ${formatDate(auction.claim_until ?? "")}.`,
    );
  } else if (auction.winner_id) {
    lines.push(
      mine
        ? `Won at ${formatPrice(auction.winning_cents ?? 0)}. Agree on a meetup in chat.`
        : "This auction has a winner.",
    );
  } else if (auction.status === "ended") {
    lines.push("Ended with no bids. It now sells at the starting price.");
  }

  return (
    <View className="gap-1 rounded-2xl bg-surface p-4">
      <View className="flex-row items-baseline justify-between">
        <Text className="text-sm font-bold text-ink">
          {open ? "Auction" : "Auction ended"} · {auction.bid_count}{" "}
          {auction.bid_count === 1 ? "bid" : "bids"}
        </Text>
        {open && left !== null ? (
          <Text
            accessibilityLabel={`Ends in ${formatTimeLeft(left)}`}
            className={`text-[15px] font-extrabold ${left < 60_000 ? "text-danger" : "text-ink"}`}
          >
            {formatTimeLeft(left)}
          </Text>
        ) : null}
      </View>
      {lines.map((line) => (
        <Text key={line} className="text-[15px] text-ink">
          {line}
        </Text>
      ))}
    </View>
  );
}

// The most the bidder would pay; the server bids for them only as much as it takes.
export function BidSheet({
  auction,
  myId,
  onClose,
  onBid,
}: {
  auction: Auction | null;
  myId: string | undefined;
  onClose: () => void;
  onBid: (next: Auction) => void;
}) {
  const [text, setText] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const min = auction ? minBid(auction, myId) : 0;

  const place = async () => {
    if (!auction) return;
    const cents = parsePrice(text);
    if (cents === null || cents < min) return setError(`Enter ${formatPrice(min)} or more.`);
    setBusy(true);
    const { data, error: bidError } = await supabase.rpc("place_bid", {
      p_listing_id: auction.listing_id,
      p_max_cents: cents,
    });
    setBusy(false);
    if (bidError) {
      if (bidError.message === "BID_TOO_LOW") {
        const detail = JSON.parse(bidError.details ?? "{}") as { min_cents?: number };
        return setError(`Someone bid more. Enter ${formatPrice(detail.min_cents ?? min)} or more.`);
      }
      return Alert.alert("Couldn't place your bid", errorMessage(bidError));
    }
    setText("");
    setError(null);
    onBid(data as Auction);
    onClose();
  };

  return (
    <Modal visible={!!auction} transparent animationType="fade" onRequestClose={onClose}>
      <View className="flex-1 justify-end bg-black/50">
        <Pressable accessibilityLabel="Close" className="absolute inset-0" onPress={onClose} />
        {auction ? (
          <View className="gap-4 rounded-t-3xl bg-bg p-6 pb-10">
            <View className="gap-1">
              <Text className="text-lg font-extrabold text-ink">Place a bid</Text>
              <Text className="text-[15px] text-muted">
                {`Current bid ${formatPrice(auction.current_cents)}. Enter the most you'd pay; we bid for you only as much as it takes to stay ahead. A winning bid is a promise to buy.`}
              </Text>
            </View>
            <Field
              label="Your maximum"
              value={text}
              onChangeText={(t) => {
                setText(t);
                setError(null);
              }}
              placeholder={`${formatPrice(min)} or more`}
              keyboardType="decimal-pad"
              error={error}
              autoFocus
            />
            <Button label={busy ? "Bidding…" : "Place bid"} onPress={() => void place()} disabled={busy} />
          </View>
        ) : null}
      </View>
    </Modal>
  );
}

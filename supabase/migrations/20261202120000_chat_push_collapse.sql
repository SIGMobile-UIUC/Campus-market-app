-- One notification per chat, like a messenger: each chat push replaces the one before it from the same
-- chat (Expo `tag` on Android, `collapseId` on iOS, both the chat id) and counts the unread messages.

create or replace function private.push(p_users uuid[], p_type text, p_title text, p_body text, p_data jsonb,
                                        p_hidden_body text default null, p_log boolean default true) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_messages jsonb;
  v_tokens   text[];
  v_request  bigint;
  v_replace  jsonb := case when p_type = 'chats' and p_data ? 'chat_id'
                           then jsonb_build_object('tag', p_data ->> 'chat_id', 'collapseId', p_data ->> 'chat_id')
                           else '{}' end;
begin
  insert into public.notifications (user_id, type, payload)
  select u, p_type, jsonb_build_object('title', p_title, 'body', p_body) || p_data
  from unnest(p_users) u
  where p_log;

  -- Expo takes up to 100 messages per request.
  for v_messages, v_tokens in
    select jsonb_agg(jsonb_build_object('to', t.token, 'title', p_title, 'sound', 'default', 'data', p_data,
             'body', case when p_hidden_body is not null and not coalesce(s.lock_screen_preview, true) then p_hidden_body else p_body end)
             || v_replace
             order by t.token),
           array_agg(t.token order by t.token)
    from (select pt.*, (row_number() over (order by pt.token) - 1) / 100 as batch
          from public.push_tokens pt where pt.user_id = any (p_users)) t
    left join public.user_settings s on s.user_id = t.user_id
    where coalesce(s.push_prefs ->> p_type, 'true') <> 'false'
    group by t.batch
  loop
    v_request := net.http_post(url := 'https://exp.host/--/api/v2/push/send', body := v_messages,
                               headers := '{"Content-Type": "application/json", "Accept": "application/json"}');
    insert into private.push_requests (request_id, kind, tokens) values (v_request, 'send', v_tokens);
  end loop;
end;
$$;

-- New chat messages go to the other side unless they muted or left the chat (pref "chats"). The title
-- carries the number of messages they have not read in the chat, since the push replaces the last one.
create or replace function private.push_message() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_recipient uuid;
  v_sender    text;
  v_unread    int;
begin
  if new.kind = 'system' then
    return null;
  end if;
  select case when c.owner_id = new.sender_id then c.member_id else c.owner_id end into v_recipient
  from public.chats c where c.id = new.chat_id;
  if exists (select 1 from public.chat_reads r
             where r.chat_id = new.chat_id and r.user_id = v_recipient and (r.muted or r.left_at is not null)) then
    return null;
  end if;
  select count(*) into v_unread
  from public.messages m
  where m.chat_id = new.chat_id and m.sender_id = new.sender_id
    and m.seq > coalesce((select r.last_read_seq from public.chat_reads r
                          where r.chat_id = new.chat_id and r.user_id = v_recipient), 0);
  select display_name into v_sender from public.profiles where id = new.sender_id;
  v_sender := coalesce(v_sender, 'New message');
  perform private.push(array[v_recipient], 'chats',
                       case when v_unread > 1 then v_sender || ' (' || v_unread || ')' else v_sender end,
                       case when new.kind = 'image' then 'Sent a photo' else new.body end,
                       jsonb_build_object('type', 'chat', 'chat_id', new.chat_id),
                       case when v_unread > 1 then v_unread || ' new messages' else 'New message' end, false);
  return null;
end;
$$;

-- Bug fix: a moderated room (one using "Phone Remote" / approve-before-it-
-- hits-the-screen mode) could get wrongly auto-deleted by
-- cleanup_expired_rooms() even while participants were actively
-- submitting to it.
--
-- Why: append_pending_item() (called every time a participant submits
-- something to a moderated room) only ever updated the MOD-<code> shadow
-- row's `updated_at` — never the main <code> row's. cleanup_expired_rooms()
-- judges each row's staleness independently off its own `updated_at`. So if
-- a host set up a moderated room and didn't open the moderation queue
-- again for 48+ hours (entirely plausible — e.g. a multi-day feedback
-- board), the main row's clock looked stale even though the shadow row kept
-- getting fresh submissions the whole time, and the main row (which holds
-- the room's config/type, i.e. its actual identity) got deleted out from
-- under a room that was demonstrably still in use. This is almost
-- certainly what happened to the "WMWS" room reported via the contact
-- form: a real room, genuinely being used, deleted by a bug in the
-- cleanup logic rather than genuine 48h inactivity.
--
-- Fix: append_pending_item() now also bumps the main row's `updated_at`,
-- so a participant submission counts as activity for both rows, matching
-- every other submission path (append_post, submit_word, increment_votes,
-- append_ranking, record_student_response all already update the main row
-- directly). The content/approval-queue behavior of the function is
-- unchanged — this only adds a second, content-free timestamp touch.
--
-- This does not and cannot recover rooms already deleted by the bug prior
-- to this fix — cleanup_expired_rooms() does a hard DELETE with no
-- trash/undo table, so that data is genuinely gone. This migration only
-- stops it from happening again.
--
-- Run this in the Supabase SQL Editor after reviewing it.

begin;

create or replace function public.append_pending_item(
  p_code text,
  p_column text,
  p_item jsonb
)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  mod_code text := 'MOD-' || p_code;
  session_key text := coalesce(p_item ->> 'sessionId', '');
  item_text text := p_item ->> 'text';
  current_col jsonb;
  ceiling int;
  affected int;
begin
  if p_column not in ('posts', 'words', 'votes', 'responses') then
    raise exception 'append_pending_item: invalid column %', p_column;
  end if;

  if public.session_is_blocked(p_code, session_key) then
    return 'blocked';
  end if;

  if not public.check_rate_limit(p_code, session_key, 'append_pending_item_' || p_column,
       case when p_column in ('posts', 'words') then 10 else 3 end, 30) then
    return 'rate_limited';
  end if;

  if p_column in ('posts', 'words') and public.contains_blocked_word(item_text) then
    return 'blocked_word';
  end if;

  ceiling := case
    when p_column in ('posts', 'words') then 500
    when p_column = 'votes' then 2000
    else null
  end;

  if ceiling is not null then
    execute format('select %I from public.rooms where code = $1', p_column)
      into current_col
      using mod_code;
    current_col := coalesce(current_col, '[]'::jsonb);
    if jsonb_typeof(current_col) = 'array' and jsonb_array_length(current_col) >= ceiling then
      return 'room_full';
    end if;
  end if;

  update public.rooms
  set
    updated_at = now(),
    posts     = case when p_column = 'posts'     then coalesce(posts, '[]'::jsonb) || jsonb_build_array(p_item) else posts end,
    words     = case when p_column = 'words'     then coalesce(words, '[]'::jsonb) || jsonb_build_array(p_item) else words end,
    votes     = case when p_column = 'votes'     then coalesce(votes, '[]'::jsonb) || jsonb_build_array(p_item) else votes end,
    responses = case when p_column = 'responses' then coalesce(responses, '[]'::jsonb) || jsonb_build_array(p_item) else responses end
  where code = mod_code;

  get diagnostics affected = row_count;
  if affected = 0 then
    raise exception 'append_pending_item: room % not found or not initialized for moderation', p_code;
  end if;

  -- The fix: a pending submission is real room activity, so it should
  -- also reset the MAIN room's staleness clock, not just the shadow row's
  -- — otherwise a moderated room the host isn't actively watching can look
  -- abandoned to cleanup_expired_rooms() while participants keep using it.
  update public.rooms
  set updated_at = now()
  where code = p_code;

  return 'ok';
end;
$$;

commit;

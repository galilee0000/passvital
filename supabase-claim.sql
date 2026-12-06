-- =====================================================================
-- PassVital – one sleeve = one account
-- The first account that logs in after scanning a new sleeve reserves it.
-- From then on, nobody else can create an account with this sleeve or link it.
-- Run once in Supabase > SQL Editor (already applied to the passvital project).
-- =====================================================================

alter table public.sleeves add column if not exists claimed_by uuid references auth.users (id) on delete set null;
alter table public.sleeves add column if not exists claimed_at timestamptz;
create index if not exists sleeves_claimed_by_idx on public.sleeves (claimed_by);

-- Sleeves already activated belong to the owner of their card.
update public.sleeves s set claimed_by = p.owner_id, claimed_at = coalesce(s.activated_at, now())
from public.profiles p where p.id = s.profile_id and s.claimed_by is null;

-- Reserve a sleeve for the logged-in account (called right after login / sign-up).
create or replace function public.claim_sleeve(p_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.sleeves; uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not_authenticated'; end if;
  select * into s from sleeves where id = p_id for update;
  if not found then return jsonb_build_object('status', 'unknown'); end if;
  if s.status = 'revoked' then return jsonb_build_object('status', 'revoked', 'label', s.label); end if;
  if s.claimed_by = uid then return jsonb_build_object('status', 'mine', 'label', s.label, 'sleeve_status', s.status); end if;
  if s.claimed_by is null and s.status = 'available' then
    update sleeves set claimed_by = uid, claimed_at = now() where id = p_id;
    return jsonb_build_object('status', 'mine', 'label', s.label, 'sleeve_status', s.status);
  end if;
  return jsonb_build_object('status', 'taken', 'label', s.label);
end $$;

-- Linking a sleeve to a card: only the account that reserved it.
create or replace function public.activate_sleeve(p_id text, p_profile uuid)
returns text language plpgsql security definer set search_path = public as $$
declare s public.sleeves; uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not_authenticated'; end if;
  if not exists (select 1 from profiles where id = p_profile and owner_id = uid) then raise exception 'not_your_profile'; end if;
  select * into s from sleeves where id = p_id for update;
  if not found then raise exception 'unknown_sleeve'; end if;
  if s.status = 'revoked' then raise exception 'sleeve_taken'; end if;
  if s.claimed_by = uid or (s.claimed_by is null and s.status = 'available') then
    update sleeves set status = case when status = 'suspended' then 'suspended' else 'active' end,
      profile_id = p_profile, claimed_by = uid, claimed_at = coalesce(claimed_at, now()),
      activated_at = coalesce(activated_at, now()) where id = p_id;
    return s.label;
  end if;
  raise exception 'sleeve_taken';
end $$;

-- Suspend / reactivate: only the account that owns the sleeve.
create or replace function public.set_sleeve_status(p_id text, p_status text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or p_status not in ('active', 'suspended') then return false; end if;
  update sleeves s set status = p_status
  where s.id = p_id and s.profile_id is not null and s.claimed_by = auth.uid();
  return found;
end $$;

-- Public scan: a reserved sleeve no longer offers sign-up to other people.
create or replace function public.scan_sleeve(p_id text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare s public.sleeves; p public.profiles; m jsonb;
begin
  select * into s from sleeves where id = p_id;
  if not found then return jsonb_build_object('status', 'unknown'); end if;
  if s.status = 'available' and s.claimed_by is not null then
    return jsonb_build_object('status', 'claimed', 'label', s.label, 'mine', s.claimed_by = auth.uid());
  end if;
  if s.status <> 'active' or s.profile_id is null then
    return jsonb_build_object('status', s.status, 'label', s.label);
  end if;
  select * into p from profiles where id = s.profile_id and published;
  if not found then return jsonb_build_object('status', 'pending', 'label', s.label, 'mine', s.claimed_by = auth.uid()); end if;
  select coalesce(jsonb_agg(jsonb_build_object('path', path, 'kind', kind, 'name', name) order by created_at), '[]')
    into m from media where profile_id = p.id and show_public;
  return jsonb_build_object('status', 'active', 'label', s.label, 'card', jsonb_build_object(
    'nom_public', coalesce(nullif(p.nom_public, ''), p.prenom),
    'initiales', upper(left(coalesce(p.prenom, ''), 1) || left(coalesce(p.nom, ''), 1)),
    'photo_path', p.photo_path,
    'adresse', case when p.show_adresse then concat_ws(', ', nullif(p.adresse, ''), nullif(concat_ws(' ', p.code_postal, p.ville), '')) end,
    'contact_nom', p.contact_nom, 'contact_lien', p.contact_lien, 'contact_tel', p.contact_tel,
    'alerte', (p.alerte_scan and coalesce(p.contact_email, '') <> ''),
    'allergie_grave', p.allergie_grave, 'allergies', p.allergies, 'allergie_reaction', p.allergie_reaction,
    'stylo_adrenaline', p.stylo_adrenaline, 'allergie_autre', p.allergie_autre,
    'pathologies', p.pathologies, 'pathologie_details', p.pathologie_details,
    'traitements', p.traitements, 'traitements_prioritaires', p.traitements_prioritaires,
    'groupe_sanguin', p.groupe_sanguin, 'langues', p.langues, 'infos', p.infos,
    'updated_at', p.updated_at, 'media', m));
end $$;

-- An account sees the sleeves it reserved (even before they are linked to a card).
drop policy if exists "own sleeves read" on public.sleeves;
create policy "own sleeves read" on public.sleeves for select to authenticated
  using (claimed_by = (select auth.uid())
         or exists (select 1 from public.profiles p where p.id = profile_id and p.owner_id = (select auth.uid())));

revoke all on function public.claim_sleeve(text), public.activate_sleeve(text, uuid), public.set_sleeve_status(text, text), public.scan_sleeve(text) from public, anon;
grant execute on function public.claim_sleeve(text), public.activate_sleeve(text, uuid), public.set_sleeve_status(text, text) to authenticated;
grant execute on function public.scan_sleeve(text) to anon, authenticated;

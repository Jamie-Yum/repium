-- Re:PIUM 홈페이지 DB (OTR과 같은 Supabase 프로젝트, rp_ 접두사)
-- 테이블은 RLS로 직접 접근을 막고, 모든 읽기·쓰기는 아래 RPC로만 한다.
-- 관리자 비밀번호는 rp_secret.sql(커밋 제외)에서 넣는다.

create extension if not exists pgcrypto with schema extensions;

create table if not exists rp_admin (pw_hash text not null, upload_key text not null default encode(extensions.gen_random_bytes(18),'hex'));

create table if not exists rp_members (
  id uuid primary key default gen_random_uuid(),
  name text not null default '',
  name_en text default '',
  title text default '',
  company text default '',
  fields text[] default '{}',
  bio text default '',
  quote text default '',
  interest text default '',
  joined_year int,
  photo_url text default '',
  sort_order int default 0,
  is_public boolean default false,
  edit_token text unique default encode(extensions.gen_random_bytes(16),'hex'),
  draft jsonb,
  draft_at timestamptz,
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

alter table rp_members add column if not exists interest text default '';

create table if not exists rp_photos (
  id uuid primary key default gen_random_uuid(),
  member_id uuid references rp_members(id) on delete set null,
  url text not null,
  year int,
  caption text default '',
  status text default '검토 대기' check (status in ('검토 대기','승인','숨김')),
  in_timeline boolean default false,
  sort_order int default 0,
  created_at timestamptz default now()
);

create table if not exists rp_inquiries (
  id uuid primary key default gen_random_uuid(),
  name text not null, org text default '', email text not null,
  kind text default '기타', message text not null,
  status text default '신규' check (status in ('신규','확인','완료')),
  memo text default '',
  created_at timestamptz default now()
);

create table if not exists rp_notify_emails (
  id uuid primary key default gen_random_uuid(),
  email text unique not null,
  created_at timestamptz default now()
);

create table if not exists rp_settings (key text primary key, value jsonb not null);
insert into rp_settings values ('facts','{"since":2016,"years":10,"members":null}') on conflict do nothing;

alter table rp_admin enable row level security;
alter table rp_members enable row level security;
alter table rp_photos enable row level security;
alter table rp_inquiries enable row level security;
alter table rp_notify_emails enable row level security;
alter table rp_settings enable row level security;

-- ── 사진 저장소: 1장 500KB 상한, 이미지 형식만 ──
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('rp-photos','rp-photos',true,512000,array['image/webp','image/jpeg'])
on conflict (id) do update set public=true, file_size_limit=512000, allowed_mime_types=array['image/webp','image/jpeg'];

-- 업로드 폴더 = 편집 링크(또는 관리자 키)의 sha256. 공개 주소에 링크 자체는 드러나지 않는다.
create or replace function rp_folder(k text) returns text language sql immutable set search_path = public, extensions as $$
  select encode(extensions.digest(k,'sha256'),'hex');
$$;
create or replace function rp_can_upload(folder text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from rp_members where rp_folder(edit_token) = folder)
      or exists (select 1 from rp_admin where rp_folder(upload_key) = folder);
$$;
drop policy if exists rp_photos_upload on storage.objects;
create policy rp_photos_upload on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'rp-photos' and public.rp_can_upload((storage.foldername(name))[1]));

-- ── 공통 ──
create or replace function rp_auth(pw text) returns boolean
language sql security definer set search_path = public, extensions as $$
  select exists (select 1 from rp_admin where pw_hash = crypt(pw, pw_hash));
$$;
create or replace function rp_need(pw text) returns void language plpgsql security definer set search_path = public, extensions as $$
begin if not rp_auth(pw) then raise exception 'unauthorized'; end if; end $$;

create or replace function rp_clean_member(d jsonb) returns jsonb language sql immutable as $$
  select jsonb_build_object(
    'name', left(coalesce(d->>'name',''),40),
    'name_en', left(coalesce(d->>'name_en',''),60),
    'title', left(coalesce(d->>'title',''),60),
    'company', left(coalesce(d->>'company',''),60),
    'fields', coalesce((select jsonb_agg(left(f,20)) from (select jsonb_array_elements_text(coalesce(d->'fields','[]')) f limit 3) x),'[]'),
    'bio', left(coalesce(d->>'bio',''),150),
    'quote', left(coalesce(d->>'quote',''),60),
    'interest', left(coalesce(d->>'interest',''),30),
    'joined_year', case when (d->>'joined_year') ~ '^\d{4}$' then (d->>'joined_year')::int end,
    'photo_url', left(coalesce(d->>'photo_url',''),500));
$$;

-- ── 공개(홈페이지) ──
create or replace function rp_public() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'members', coalesce((select jsonb_agg(jsonb_build_object('name',name,'title',title,'company',company,'fields',fields,
        'bio',bio,'quote',quote,'interest',interest,'joined_year',joined_year,'photo_url',photo_url) order by sort_order, created_at)
      from rp_members where is_public and name <> ''),'[]'),
    'timeline', coalesce((select jsonb_agg(jsonb_build_object('url',url,'year',year,'caption',caption) order by year, sort_order)
      from rp_photos where status='승인' and in_timeline and year is not null),'[]'),
    'facts', (select value from rp_settings where key='facts'));
$$;

create or replace function rp_inquire(p_name text, p_org text, p_email text, p_kind text, p_message text, p_hp text) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(p_hp,'') <> '' then return true; end if;               -- 봇이 채우는 숨은 칸
  if length(trim(coalesce(p_name,''))) = 0 or p_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(trim(coalesce(p_message,''))) < 2 then
    raise exception 'invalid';
  end if;
  if (select count(*) from rp_inquiries where email = lower(p_email) and created_at > now() - interval '10 minutes') >= 2
     or (select count(*) from rp_inquiries where created_at > now() - interval '1 minute') >= 5 then
    raise exception 'too many';
  end if;
  insert into rp_inquiries(name, org, email, kind, message)
  values (left(p_name,40), left(coalesce(p_org,''),60), lower(left(p_email,120)), left(coalesce(p_kind,'기타'),30), left(p_message,2000));
  return true;
end $$;

-- ── 멤버(개인 편집 링크) ──
create or replace function rp_me(token text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare m rp_members;
begin
  select * into m from rp_members where edit_token = token;
  if m.id is null then raise exception 'invalid link'; end if;
  return jsonb_build_object(
    'live', rp_clean_member(to_jsonb(m)) || jsonb_build_object('is_public', m.is_public),
    'draft', m.draft, 'draft_at', m.draft_at, 'folder', rp_folder(token),
    'photos', coalesce((select jsonb_agg(jsonb_build_object('id',id,'url',url,'year',year,'caption',caption,'status',status) order by created_at desc)
                        from rp_photos where member_id = m.id),'[]'));
end $$;

-- 멤버 저장은 승인 없이 바로 홈페이지에 반영. 처음 저장할 때 공개로 켜고, 관리자가 숨긴 뒤에는 그대로 둔다
create or replace function rp_me_save(token text, d jsonb) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
declare c jsonb := rp_clean_member(d); m rp_members;
begin
  select * into m from rp_members where edit_token = token;
  if m.id is null then raise exception 'invalid link'; end if;
  if btrim(c->>'name') = '' then raise exception '이름을 적어 주세요.'; end if;
  if c->>'photo_url' <> '' and c->>'photo_url' is distinct from m.photo_url
     and position('/rp-photos/' || rp_folder(token) || '/' in c->>'photo_url') = 0 then raise exception 'invalid photo'; end if;
  update rp_members set name=c->>'name', name_en=c->>'name_en', title=c->>'title', company=c->>'company',
    fields=array(select jsonb_array_elements_text(c->'fields')), bio=c->>'bio', quote=c->>'quote', interest=c->>'interest',
    joined_year=(c->>'joined_year')::int, photo_url=c->>'photo_url',
    is_public = case when updated_at = created_at then true else is_public end,
    draft=null, draft_at=null, updated_at=now()
  where id = m.id;
  return true;
end $$;

create or replace function rp_me_photo_add(token text, p_url text, p_year int, p_caption text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare m rp_members; rid uuid;
begin
  select * into m from rp_members where edit_token = token;
  if m.id is null then raise exception 'invalid link'; end if;
  if position('/rp-photos/' || rp_folder(token) || '/' in p_url) = 0 then raise exception 'invalid url'; end if;
  if (select count(*) from rp_photos where member_id = m.id) >= 50 then raise exception 'limit'; end if;
  insert into rp_photos(member_id, url, year, caption) values (m.id, p_url, p_year, left(coalesce(p_caption,''),80)) returning id into rid;
  return rid;
end $$;

create or replace function rp_me_photo_delete(token text, pid uuid) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  delete from rp_photos p using rp_members m
   where p.id = pid and p.member_id = m.id and m.edit_token = token and p.status = '검토 대기';
  return found;
end $$;

-- ── 관리자 ──
create or replace function rp_admin_data(pw text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform rp_need(pw);
  return jsonb_build_object(
    'members', coalesce((select jsonb_agg(to_jsonb(m) order by sort_order, created_at) from rp_members m),'[]'),
    'photos', coalesce((select jsonb_agg(to_jsonb(p) || jsonb_build_object('member_name',(select name from rp_members where id=p.member_id)) order by created_at desc) from rp_photos p),'[]'),
    'inquiries', coalesce((select jsonb_agg(to_jsonb(i) order by created_at desc) from rp_inquiries i),'[]'),
    'emails', coalesce((select jsonb_agg(to_jsonb(e) order by created_at) from rp_notify_emails e),'[]'),
    'facts', (select value from rp_settings where key='facts'),
    'invite', (select value->>'code' from rp_settings where key='invite'),
    'folder', (select rp_folder(upload_key) from rp_admin limit 1));
end $$;

create or replace function rp_member_save(pw text, d jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare c jsonb := rp_clean_member(d); rid uuid := nullif(d->>'id','')::uuid;
begin
  perform rp_need(pw);
  if rid is null then
    insert into rp_members(name, sort_order) values (c->>'name', coalesce((select max(sort_order)+1 from rp_members),1)) returning id into rid;
  end if;
  update rp_members set name=c->>'name', name_en=c->>'name_en', title=c->>'title', company=c->>'company',
    fields=array(select jsonb_array_elements_text(c->'fields')), bio=c->>'bio', quote=c->>'quote', interest=c->>'interest',
    joined_year=(c->>'joined_year')::int, photo_url=c->>'photo_url',
    is_public=coalesce((d->>'is_public')::boolean, is_public), updated_at=now()
  where id = rid;
  return rid;
end $$;

create or replace function rp_member_approve(pw text, mid uuid, ok boolean) returns boolean
language plpgsql security definer set search_path = public as $$
declare d jsonb;
begin
  perform rp_need(pw);
  select draft into d from rp_members where id = mid;
  if ok and d is not null then
    perform rp_member_save(pw, d || jsonb_build_object('id', mid));
  end if;
  update rp_members set draft = null, draft_at = null where id = mid;
  return true;
end $$;

create or replace function rp_member_token(pw text, mid uuid) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare t text := encode(extensions.gen_random_bytes(16),'hex');
begin
  perform rp_need(pw);
  update rp_members set edit_token = t where id = mid;
  return t;
end $$;

create or replace function rp_member_order(pw text, ids uuid[]) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  perform rp_need(pw);
  update rp_members m set sort_order = x.ord from unnest(ids) with ordinality x(id, ord) where m.id = x.id;
  return true;
end $$;

create or replace function rp_member_delete(pw text, mid uuid) returns boolean
language plpgsql security definer set search_path = public as $$
begin perform rp_need(pw); delete from rp_members where id = mid; return found; end $$;

create or replace function rp_photo_add(pw text, p_url text, p_year int, p_caption text) returns uuid
language plpgsql security definer set search_path = public as $$
declare rid uuid;
begin
  perform rp_need(pw);
  insert into rp_photos(url, year, caption, status, in_timeline) values (p_url, p_year, left(coalesce(p_caption,''),80), '승인', true) returning id into rid;
  return rid;
end $$;

create or replace function rp_photo_update(pw text, pid uuid, d jsonb) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  perform rp_need(pw);
  update rp_photos set
    year = case when d ? 'year' then nullif(d->>'year','')::int else year end,
    caption = coalesce(left(d->>'caption',80), caption),
    status = coalesce(d->>'status', status),
    in_timeline = coalesce((d->>'in_timeline')::boolean, in_timeline),
    sort_order = coalesce((d->>'sort_order')::int, sort_order)
  where id = pid;
  return found;
end $$;

create or replace function rp_photo_delete(pw text, pid uuid) returns boolean
language plpgsql security definer set search_path = public as $$
begin perform rp_need(pw); delete from rp_photos where id = pid; return found; end $$;

create or replace function rp_inquiry_update(pw text, iid uuid, p_status text, p_memo text) returns boolean
language plpgsql security definer set search_path = public as $$
begin perform rp_need(pw); update rp_inquiries set status = p_status, memo = left(coalesce(p_memo,''),1000) where id = iid; return found; end $$;

create or replace function rp_inquiry_delete(pw text, iid uuid) returns boolean
language plpgsql security definer set search_path = public as $$
begin perform rp_need(pw); delete from rp_inquiries where id = iid; return found; end $$;

create or replace function rp_email_set(pw text, p_email text, add boolean) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  perform rp_need(pw);
  if add then insert into rp_notify_emails(email) values (lower(trim(p_email))) on conflict do nothing;
  else delete from rp_notify_emails where email = lower(trim(p_email)); end if;
  return true;
end $$;

create or replace function rp_facts_save(pw text, v jsonb) returns boolean
language plpgsql security definer set search_path = public as $$
begin perform rp_need(pw); update rp_settings set value = v where key = 'facts'; return true; end $$;

-- 관리자 비밀번호 변경: 현재 비밀번호 확인 후 새 비밀번호를 bcrypt 해시로 저장
create or replace function rp_pw_change(pw text, new_pw text) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform rp_need(pw);
  if new_pw is null or length(new_pw) < 8 then raise exception '새 비밀번호는 8자 이상이어야 합니다.'; end if;
  update rp_admin set pw_hash = crypt(new_pw, gen_salt('bf')) where true;
  return true;
end $$;

-- 공용 등록 링크: 초대 코드 하나로 멤버가 직접 자기 프로필을 만든다
insert into rp_settings values ('invite', jsonb_build_object('code', encode(extensions.gen_random_bytes(9),'hex'))) on conflict do nothing;

-- 이름이 이미 있으면 그 사람의 편집 링크로 보낸다 (멤버끼리 이름이 겹치지 않는다는 전제, 사용자 결정 2026-12-08)
drop function if exists rp_join(text, text);
create or replace function rp_join(code text, p_name text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare t text; n text := left(btrim(coalesce(p_name,'')), 40);
begin
  if code is null or code is distinct from (select value->>'code' from rp_settings where key = 'invite') then raise exception 'invalid invite'; end if;
  if n = '' then raise exception '이름을 적어 주세요.'; end if;
  select edit_token into t from rp_members where lower(replace(name,' ','')) = lower(replace(n,' ','')) order by created_at limit 1;
  if t is not null then return jsonb_build_object('token', t, 'existing', true); end if;
  if (select count(*) from rp_members where created_at > now() - interval '1 hour') >= 30 then raise exception '잠시 후 다시 시도해 주세요.'; end if;
  insert into rp_members(name, sort_order) values (n, coalesce((select max(sort_order)+1 from rp_members), 1)) returning edit_token into t;
  return jsonb_build_object('token', t, 'existing', false);
end $$;

create or replace function rp_invite_reset(pw text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare c text := encode(gen_random_bytes(9),'hex');
begin
  perform rp_need(pw);
  insert into rp_settings values ('invite', jsonb_build_object('code', c)) on conflict (key) do update set value = excluded.value;
  return c;
end $$;


-- 실행 권한: RPC만 공개
-- 같은 프로젝트의 다른 앱 함수는 건드리지 않도록 rp_ 함수만 지정
revoke all on function rp_public, rp_inquire, rp_me, rp_me_save, rp_me_photo_add, rp_me_photo_delete,
  rp_auth, rp_need, rp_admin_data, rp_member_save, rp_member_approve, rp_member_token, rp_member_order, rp_member_delete,
  rp_photo_add, rp_photo_update, rp_photo_delete, rp_inquiry_update, rp_inquiry_delete, rp_email_set, rp_facts_save, rp_pw_change, rp_join, rp_invite_reset,
  rp_can_upload from public;
grant execute on function rp_public, rp_inquire, rp_me, rp_me_save, rp_me_photo_add, rp_me_photo_delete,
  rp_auth, rp_admin_data, rp_member_save, rp_member_approve, rp_member_token, rp_member_order, rp_member_delete,
  rp_photo_add, rp_photo_update, rp_photo_delete, rp_inquiry_update, rp_inquiry_delete, rp_email_set, rp_facts_save, rp_pw_change, rp_join, rp_invite_reset,
  rp_can_upload to anon, authenticated;

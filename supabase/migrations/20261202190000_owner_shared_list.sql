-- Mom (the family owner) can keep her own wish list and share it with people she picks.
-- Everyone else keeps seeing only the kids' lists. Additive: no existing rows are changed.

-- Helpers (private schema, not exposed through the API)
create or replace function private.is_owner_profile(pid uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.profiles p
    where p.id = pid and p.role = 'parent'
      and p.id = (select q.id from public.profiles q
                  where q.family_id = p.family_id and q.role = 'parent'
                  order by q.created_at asc limit 1)
  )
$$;

create or replace function private.is_child_profile(pid uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles where id = pid and role = 'child')
$$;

-- Who may see a non-kid list: the people its owner picked
create table if not exists public.list_access (
  owner_id uuid not null,
  viewer_id uuid not null,
  family_id uuid not null,
  created_at timestamptz not null default now(),
  primary key (owner_id, viewer_id),
  foreign key (owner_id, family_id) references public.profiles (id, family_id) on delete cascade,
  foreign key (viewer_id, family_id) references public.profiles (id, family_id) on delete cascade,
  check (owner_id <> viewer_id)
);
create index if not exists list_access_viewer_idx on public.list_access (viewer_id);
alter table public.list_access enable row level security;
revoke all on public.list_access from anon, authenticated;
grant select, insert, delete on public.list_access to authenticated;
grant all on public.list_access to service_role;

create or replace function private.can_view_list(owner uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.list_access a where a.owner_id = owner and a.viewer_id = (select auth.uid()))
$$;

create or replace function private.item_owner(item uuid)
returns uuid language sql stable security definer set search_path = '' as $$
  select child_id from public.wish_list_items where id = item
$$;

revoke execute on function private.is_owner_profile(uuid), private.is_child_profile(uuid),
  private.can_view_list(uuid), private.item_owner(uuid) from public, anon;
grant execute on function private.is_owner_profile(uuid), private.is_child_profile(uuid),
  private.can_view_list(uuid), private.item_owner(uuid) to authenticated, service_role;

drop policy if exists "owner manages who sees their list" on public.list_access;
create policy "owner manages who sees their list" on public.list_access
  for all to authenticated
  using (owner_id = (select auth.uid()))
  with check (
    owner_id = (select auth.uid())
    and family_id = private.my_family_id()
    and private.is_owner_profile((select auth.uid()))
  );

drop policy if exists "viewers see lists shared with them" on public.list_access;
create policy "viewers see lists shared with them" on public.list_access
  for select to authenticated
  using (viewer_id = (select auth.uid()));

-- Wishes may belong to a kid or to the family owner
create or replace function public.require_child_owner()
returns trigger language plpgsql set search_path = '' as $$
begin
  if not exists (
    select 1 from public.profiles
    where id = new.child_id and family_id = new.family_id
      and (role = 'child' or private.is_owner_profile(id))
  ) then
    raise exception 'child_id must reference a child (or the family owner) in the same family';
  end if;
  return new;
end;
$$;

-- Reading wishes: your own; adults see every kid's list; anyone sees a list shared with them
drop policy if exists "read wish list items" on public.wish_list_items;
create policy "read wish list items" on public.wish_list_items
  for select to authenticated
  using (
    family_id = private.my_family_id()
    and (
      child_id = (select auth.uid())
      or (private.my_role() in ('parent', 'gift_buyer') and private.is_child_profile(child_id))
      or private.can_view_list(child_id)
    )
  );

-- The owner adds, edits and deletes wishes on her own list (kids' rules are unchanged)
drop policy if exists "owner adds own items" on public.wish_list_items;
create policy "owner adds own items" on public.wish_list_items
  for insert to authenticated
  with check (
    child_id = (select auth.uid()) and family_id = private.my_family_id()
    and private.is_owner_profile((select auth.uid()))
  );
drop policy if exists "owner edits own items" on public.wish_list_items;
create policy "owner edits own items" on public.wish_list_items
  for update to authenticated
  using (child_id = (select auth.uid()) and private.is_owner_profile((select auth.uid())))
  with check (child_id = (select auth.uid()) and family_id = private.my_family_id());
drop policy if exists "owner deletes own items" on public.wish_list_items;
create policy "owner deletes own items" on public.wish_list_items
  for delete to authenticated
  using (child_id = (select auth.uid()) and private.is_owner_profile((select auth.uid())));

-- Purchase status: adults on kids' lists (as before); people the owner picked on her list.
-- The owner never sees what was bought from her own list, and kids still never see their own.
drop policy if exists "adults read purchase status" on public.purchase_status;
create policy "adults read purchase status" on public.purchase_status
  for select to authenticated
  using (
    family_id = private.my_family_id()
    and (
      (private.my_role() in ('parent', 'gift_buyer') and private.is_child_profile(private.item_owner(item_id)))
      or private.can_view_list(private.item_owner(item_id))
    )
  );
drop policy if exists "adults update purchase status" on public.purchase_status;
create policy "adults update purchase status" on public.purchase_status
  for update to authenticated
  using (
    family_id = private.my_family_id()
    and (
      (private.my_role() in ('parent', 'gift_buyer') and private.is_child_profile(private.item_owner(item_id)))
      or private.can_view_list(private.item_owner(item_id))
    )
  )
  with check (
    family_id = private.my_family_id()
    and (
      (private.my_role() in ('parent', 'gift_buyer') and private.is_child_profile(private.item_owner(item_id)))
      or private.can_view_list(private.item_owner(item_id))
    )
  );

-- People a list is shared with can see the owner's name
drop policy if exists "viewers read shared list owner" on public.profiles;
create policy "viewers read shared list owner" on public.profiles
  for select to authenticated
  using (private.can_view_list(id));

-- Start with the people Mom asked for: Andy, Jazz and Eli (she can change it in the app)
insert into public.list_access (owner_id, viewer_id, family_id)
select o.id, v.id, o.family_id
from public.profiles o
join public.profiles v on v.family_id = o.family_id and v.id <> o.id and v.display_name in ('Andy', 'Jazz', 'Eli')
where private.is_owner_profile(o.id)
on conflict do nothing;

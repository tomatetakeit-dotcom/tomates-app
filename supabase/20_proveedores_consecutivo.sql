-- ============================================================
-- 20) Proveedores, caja mayor como medio de pago (solo admin) y
--     consecutivo mensual de pedidos (AAMM-0001, se reinicia cada mes).
--     Se puede volver a ejecutar sin problema.
-- ============================================================

-- 1) Proveedores: se registran una vez y se reutilizan en compras y gastos.
create table if not exists public.suppliers (
  id text primary key default gen_random_uuid()::text,
  data jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid default auth.uid()
);
alter table public.suppliers enable row level security;
alter table public.suppliers replica identity full;
drop trigger if exists touch on public.suppliers;
create trigger touch before update on public.suppliers for each row execute function public.touch_row();
drop policy if exists p_read on public.suppliers;
drop policy if exists p_insert on public.suppliers;
drop policy if exists p_update on public.suppliers;
drop policy if exists p_delete on public.suppliers;
create policy p_read on public.suppliers for select to authenticated
  using (public.has_perm('compras.gestionar') or public.has_perm('gastos.gestionar') or public.is_staff());
create policy p_insert on public.suppliers for insert to authenticated
  with check (public.has_perm('compras.gestionar') or public.has_perm('gastos.gestionar'));
create policy p_update on public.suppliers for update to authenticated
  using (public.has_perm('compras.gestionar') or public.has_perm('gastos.gestionar'))
  with check (public.has_perm('compras.gestionar') or public.has_perm('gastos.gestionar'));
create policy p_delete on public.suppliers for delete to authenticated
  using (public.has_perm('registros.eliminar'));
do $$ begin
  alter publication supabase_realtime add table public.suppliers;
exception when duplicate_object then null;
end $$;

-- merge_doc debe aceptar la nueva tabla
create or replace function public.merge_doc(p_table text, p_id text, p_patch jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_table not in ('ingredients','recipes','products','categories','purchases','orders','expenses',
                     'pending_expenses','counts','customers','edit_requests','cash_register',
                     'cash_movements','config','suppliers') then
    raise exception 'Tabla no permitida';
  end if;
  execute format('update public.%I set data = data || $1 where id = $2', p_table) using p_patch, p_id;
end $$;

-- 2) Consecutivo mensual de pedidos.
create table if not exists public.order_counters (
  period text primary key,
  n integer not null default 0
);
alter table public.order_counters enable row level security;

create or replace function public.next_order_number(p_at timestamptz) returns text
language plpgsql security definer set search_path = public as $$
declare
  per text := to_char(p_at at time zone 'America/Bogota', 'YYMM');
  cur integer;
begin
  insert into public.order_counters (period, n) values (per, 1)
  on conflict (period) do update set n = public.order_counters.n + 1
  returning n into cur;
  return per || '-' || lpad(cur::text, 4, '0');
end $$;
revoke all on function public.next_order_number(timestamptz) from public, anon, authenticated;

-- Backfill: pedidos existentes sin número, numerados por mes de creación.
with todo as (
  select id,
         to_char(created_at at time zone 'America/Bogota', 'YYMM') as per,
         row_number() over (partition by to_char(created_at at time zone 'America/Bogota', 'YYMM')
                            order by created_at, id) as rn
    from public.orders
   where coalesce(data->>'numero', '') = ''
)
update public.orders o
   set data = o.data || jsonb_build_object('numero', todo.per || '-' || lpad(todo.rn::text, 4, '0'))
  from todo
 where o.id = todo.id;

insert into public.order_counters (period, n)
select to_char(created_at at time zone 'America/Bogota', 'YYMM'), count(*)
  from public.orders
 group by 1
on conflict (period) do update set n = greatest(public.order_counters.n, excluded.n);

create or replace function public.assign_order_number() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(new.data->>'numero', '') = '' then
    new.data := new.data || jsonb_build_object('numero', public.next_order_number(coalesce(new.created_at, now())));
  end if;
  return new;
end $$;
drop trigger if exists t_order_number on public.orders;
create trigger t_order_number before insert on public.orders
  for each row execute function public.assign_order_number();

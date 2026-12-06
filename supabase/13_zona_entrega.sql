-- 13 · Zona de entrega (polígono) para pedidos web y por WhatsApp
-- - config/zona: { enabled, name, polygon: [[lng,lat], ...] } (lo edita quien tenga config.gestionar).
-- - validar_zona_entrega(lat, lng): true si el punto cae dentro del polígono.
-- - submit_web_order(): para domicilio exige lat/lng dentro de la zona y guarda lat/lng en el pedido.
-- El bot de WhatsApp usa validar_zona_entrega antes de crear un pedido a domicilio.
-- Se puede volver a ejecutar sin problema.

insert into public.config (id, data)
values ('zona', jsonb_build_object(
'enabled', true,
'name', 'Villa Romera Campestre, Sabaneta',
'polygon', '[[-75.6008244,6.1528612],[-75.601908,6.1527865],[-75.602144,6.1532025],[-75.6027019,6.1533518],[-75.6032384,6.1527972],[-75.6033027,6.1519225],[-75.6026376,6.1504504],[-75.6019831,6.1504184],[-75.6015647,6.1510904],[-75.6015432,6.1499704],[-75.6013716,6.1491703],[-75.6009746,6.1486477],[-75.5999339,6.1501837],[-75.598979,6.1505571],[-75.5985606,6.1510158],[-75.5985177,6.1520931],[-75.6001163,6.1528078]]'::jsonb))
on conflict (id) do nothing;

-- 1) Punto dentro del polígono (algoritmo de rayos). Si la zona está desactivada, todo entra.
create or replace function public.validar_zona_entrega(p_lat numeric, p_lng numeric)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare cfg jsonb; poly jsonb; n int; i int; j int;
xi numeric; yi numeric; xj numeric; yj numeric; inside boolean := false;
begin
if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
return false;
end if;
select data into cfg from public.config where id = 'zona';
if cfg is null or not coalesce((cfg->>'enabled')::boolean, false) then return true; end if;
poly := cfg->'polygon';
n := coalesce(jsonb_array_length(poly), 0);
if n < 3 then return false; end if;
j := n - 1;
for i in 0..n-1 loop
xi := (poly->i->>0)::numeric; yi := (poly->i->>1)::numeric;
xj := (poly->j->>0)::numeric; yj := (poly->j->>1)::numeric;
if (yi > p_lat) <> (yj > p_lat) and p_lng < (xj - xi) * (p_lat - yi) / (yj - yi) + xi then
inside := not inside;
end if;
j := i;
end loop;
return inside;
end $$;
revoke all on function public.validar_zona_entrega(numeric, numeric) from public, anon;
grant execute on function public.validar_zona_entrega(numeric, numeric) to authenticated;
-- 2) Pedido web: los domicilios deben caer dentro de la zona; se guardan lat y lng en el pedido.
create or replace function public.submit_web_order(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cfg jsonb; typ text; spot text; name text; phone text; wa text; addr text; note text; pay text;
it jsonb; q int; pa record; pb record; items jsonb := '[]'::jsonb; sub numeric := 0; price numeric;
cid text; oid text; today text := to_char((now() at time zone 'America/Bogota')::date, 'YYYY-MM-DD');
now_ms bigint := (extract(epoch from clock_timestamp())*1000)::bigint; n_pending int; n_recent int;
lat numeric; lng numeric;
begin
select coalesce((select data from public.config where id = 'web'), '{}'::jsonb) into cfg;
if not coalesce((cfg->>'open')::boolean, false) then raise exception 'En este momento no estamos recibiendo pedidos por la web. Escríbenos por WhatsApp.'; end if;
if length(p::text) > 20000 then raise exception 'Pedido demasiado grande'; end if;

typ := coalesce(p->>'type', '');
spot := btrim(coalesce(p->>'spot', ''));
name := left(btrim(coalesce(p->>'name', '')), 80);
phone := regexp_replace(coalesce(p->>'phone', ''), '\D', '', 'g');
wa := lower(regexp_replace(coalesce(p->>'waUser', ''), '\s', '', 'g'));
addr := left(btrim(coalesce(p->>'address', '')), 200);
note := left(btrim(coalesce(p->>'note', '')), 300);
pay := case when p->>'pay' in ('efectivo','qr','datafono') then p->>'pay' else '' end;
lat := case when (p->>'lat') ~ '^-?[0-9]+(\.[0-9]+)?$' then (p->>'lat')::numeric end;
lng := case when (p->>'lng') ~ '^-?[0-9]+(\.[0-9]+)?$' then (p->>'lng')::numeric end;

if typ not in ('domicilio','llevar','local') then raise exception 'Elige si es domicilio, para recoger o en el local'; end if;
if typ = 'local' and spot not in ('Mesa 1','Mesa 2','Mesa 3','Barra 1','Barra 2','Barra 3','Barra 4') then raise exception 'Mesa no válida'; end if;
if name = '' then raise exception 'Escribe tu nombre'; end if;
if typ <> 'local' and phone = '' and wa = '' then raise exception 'Escribe tu usuario de WhatsApp (@…) o tu celular'; end if;
if typ = 'domicilio' and length(addr) < 6 then raise exception 'Escribe la torre, el apartamento y la urbanización'; end if;
if typ = 'domicilio' and not public.validar_zona_entrega(lat, lng) then
raise exception 'Tu ubicación está fuera de nuestra zona de domicilio. Puedes pedir para recoger en el local o escribirnos por WhatsApp.';
end if;
if typ <> 'domicilio' then lat := null; lng := null; end if;

select count(*) into n_pending from public.orders where data->>'webStatus' = 'por_confirmar';
if n_pending >= 25 then raise exception 'Estamos recibiendo muchos pedidos. Escríbenos por WhatsApp, por favor.'; end if;
select count(*) into n_recent from public.orders
where data->>'source' = 'web' and created_at > now() - interval '30 minutes'
and ((phone <> '' and right(regexp_replace(coalesce(data->>'customerPhone',''), '\D','','g'),10) = right(phone,10))
or (wa <> '' and coalesce(data->>'customerWaUser','') = (case when left(wa,1)='@' then wa else '@'||wa end)));
if n_recent >= 3 then raise exception 'Ya recibimos tus pedidos. Si necesitas algo más, escríbenos por WhatsApp.'; end if;

if jsonb_typeof(p->'items') <> 'array' or jsonb_array_length(p->'items') = 0 then raise exception 'Tu pedido está vacío'; end if;
if jsonb_array_length(p->'items') > 30 then raise exception 'Demasiados productos en un solo pedido'; end if;
for it in select * from jsonb_array_elements(p->'items') loop
q := greatest(1, least(20, coalesce((it->>'qty')::int, 1)));
if coalesce(it->>'type','entera') = 'mitad' then
select id, data into pa from public.products where id = it->>'a' and coalesce((data->>'isPizza6')::boolean,false);
select id, data into pb from public.products where id = it->>'b' and coalesce((data->>'isPizza6')::boolean,false);
if pa.id is null or pb.id is null or pa.id = pb.id then raise exception 'Revisa la pizza mitad y mitad'; end if;
price := greatest((pa.data->>'price')::numeric, (pb.data->>'price')::numeric);
items := items || jsonb_build_array(jsonb_build_object('type','mitad','qty',q,'price',price,
'flavorAId',pa.id,'flavorAName',pa.data->>'name','flavorBId',pb.id,'flavorBName',pb.data->>'name',
'name','Mitad '||(pa.data->>'name')||' / Mitad '||(pb.data->>'name')));
else
select id, data into pa from public.products where id = it->>'productId';
if pa.id is null or coalesce((pa.data->>'price')::numeric,0) <= 0 then raise exception 'Un producto ya no está disponible'; end if;
price := (pa.data->>'price')::numeric;
items := items || jsonb_build_array(jsonb_build_object('productId',pa.id,'name',pa.data->>'name','qty',q,'price',price));
end if;
sub := sub + price * q;
end loop;

if typ <> 'local' then
cid := public.upsert_customer_core(phone, wa, name, case when typ='domicilio' then addr else '' end);
end if;
if phone <> '' and length(phone) = 10 then phone := '57' || phone; end if;
if wa <> '' and left(wa,1) <> '@' then wa := '@' || wa; end if;

insert into public.orders (data) values (jsonb_build_object(
'date', today, 'createdAt', now_ms, 'status', 'pendiente',
'source', 'web', 'webStatus', 'por_confirmar', 'webPay', pay, 'webNote', note,
'orderType', typ, 'spot', case when typ='local' then spot else '' end,
'items', items, 'subtotal', sub, 'total', sub, 'deliveryFee', 0, 'deliveryService', '',
'customerId', cid, 'customerName', name, 'customerPhone', phone, 'customerWaUser', wa,
'customerAddress', case when typ='domicilio' then addr else '' end,
'lat', lat, 'lng', lng))
returning id into oid;
return jsonb_build_object('id', oid, 'short', left(oid, 5), 'subtotal', sub, 'items', items);
end $$;
revoke all on function public.submit_web_order(jsonb) from public;
grant execute on function public.submit_web_order(jsonb) to anon, authenticated;

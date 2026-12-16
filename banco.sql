-- Laris Glow - banco do Sistema Comercial e do Catálogo
-- Cada empresa tem seu espaço; os dados do sistema ficam em "docs" (uma linha por registro, conteúdo em JSON).

create table if not exists public.empresas (
  id uuid primary key default gen_random_uuid(),
  slug text unique not null default substr(replace(gen_random_uuid()::text,'-',''),1,8),
  criado_em timestamptz not null default now()
);

create table if not exists public.membros (
  empresa_id uuid not null references public.empresas(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  papel text not null check (papel in ('dono','vendedor')),
  nome text,
  email text,
  criado_em timestamptz not null default now(),
  primary key (empresa_id, user_id)
);
create unique index if not exists membros_um_por_usuario on public.membros(user_id);

create table if not exists public.convites (
  empresa_id uuid not null references public.empresas(id) on delete cascade,
  email text not null,
  criado_em timestamptz not null default now(),
  primary key (empresa_id, email)
);

create table if not exists public.docs (
  empresa_id uuid not null references public.empresas(id) on delete cascade,
  col text not null,
  id text not null,
  data jsonb not null default '{}'::jsonb,
  atualizado_em timestamptz not null default now(),
  primary key (empresa_id, col, id)
);

-- ---------- funções de apoio ----------
create or replace function public.minha_empresa() returns uuid
language sql stable security definer set search_path = public as $$
  select empresa_id from public.membros where user_id = auth.uid() limit 1
$$;

create or replace function public.sou_dono() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.membros where user_id = auth.uid() and papel = 'dono')
$$;

-- entra no sistema: já é membro -> devolve; tem convite -> vira vendedor; p_criar -> cria a empresa como dono
create or replace function public.entrar(p_criar boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  u uuid := auth.uid();
  em text := lower(coalesce(auth.jwt()->>'email',''));
  nm text := nullif(trim(coalesce(auth.jwt()->'user_metadata'->>'nome','')),'');
  m public.membros%rowtype;
  c public.convites%rowtype;
  e uuid;
begin
  if u is null then raise exception 'não autenticado'; end if;
  select * into m from public.membros where user_id = u;
  if found then
    return jsonb_build_object('empresa_id', m.empresa_id, 'papel', m.papel, 'slug', (select slug from public.empresas where id = m.empresa_id));
  end if;
  select * into c from public.convites where lower(email) = em order by criado_em limit 1;
  if found then
    insert into public.membros(empresa_id, user_id, papel, nome, email) values (c.empresa_id, u, 'vendedor', coalesce(nm, split_part(em,'@',1)), em);
    delete from public.convites where lower(email) = em;
    return jsonb_build_object('empresa_id', c.empresa_id, 'papel', 'vendedor', 'slug', (select slug from public.empresas where id = c.empresa_id));
  end if;
  if not p_criar then return null; end if;
  insert into public.empresas default values returning id into e;
  insert into public.membros(empresa_id, user_id, papel, nome, email) values (e, u, 'dono', coalesce(nm, split_part(em,'@',1)), em);
  return jsonb_build_object('empresa_id', e, 'papel', 'dono', 'slug', (select slug from public.empresas where id = e), 'nova', true);
end $$;

-- atualização parcial de um registro (mantém os outros campos)
create or replace function public.doc_merge(p_col text, p_id text, p_data jsonb) returns boolean
language plpgsql security invoker set search_path = public as $$
begin
  update public.docs set data = data || p_data, atualizado_em = now()
   where empresa_id = public.minha_empresa() and col = p_col and id = p_id;
  return found;
end $$;

-- reserva códigos sequenciais sem repetir, mesmo com duas pessoas lançando ao mesmo tempo
create or replace function public.reservar_codigos(p_tab text, p_qtd int, p_campo text default 'codigo') returns int
language plpgsql security invoker set search_path = public as $$
declare e uuid := public.minha_empresa(); base int; ult int;
begin
  if e is null then raise exception 'sem empresa'; end if;
  perform pg_advisory_xact_lock(hashtext(e::text || ':' || p_tab));
  select (data->>'ultimo')::int into ult from public.docs where empresa_id = e and col = 'contadores' and id = p_tab;
  if ult is null then
    select coalesce(max(case when (data->>p_campo) ~ '^\d+(\.0+)?$' then (data->>p_campo)::numeric end), 0)::int into base
      from public.docs where empresa_id = e and col = p_tab;
    ult := base;
  end if;
  insert into public.docs(empresa_id, col, id, data) values (e, 'contadores', p_tab, jsonb_build_object('ultimo', ult + p_qtd))
    on conflict (empresa_id, col, id) do update set data = jsonb_build_object('ultimo', ult + p_qtd), atualizado_em = now();
  return ult + 1;
end $$;

-- dono troca o endereço do catálogo
create or replace function public.definir_slug(p_slug text) returns text
language plpgsql security definer set search_path = public as $$
declare s text := lower(regexp_replace(trim(coalesce(p_slug,'')), '[^a-zA-Z0-9-]+', '-', 'g'));
begin
  if not public.sou_dono() then raise exception 'somente o dono'; end if;
  s := trim(both '-' from s);
  if length(s) < 3 then raise exception 'endereço curto demais'; end if;
  if exists(select 1 from public.empresas where slug = s and id <> public.minha_empresa()) then raise exception 'endereço já usado'; end if;
  update public.empresas set slug = s where id = public.minha_empresa();
  return s;
end $$;

-- catálogo público: só o que o cliente pode ver (sem custo, sem clientes, sem financeiro)
create or replace function public.catalogo(p_slug text) returns jsonb
language sql stable security definer set search_path = public as $$
  with e as (select id from public.empresas where slug = lower(p_slug))
  select case when not exists(select 1 from e) then null else jsonb_build_object(
    'empresa', (select jsonb_build_object('nome', d.data->>'nome', 'telefone', d.data->>'telefone') from public.docs d, e where d.empresa_id = e.id and d.col = 'config' and d.id = 'empresa'),
    'loja', (select d.data from public.docs d, e where d.empresa_id = e.id and d.col = 'config' and d.id = 'catalogo'),
    'categorias', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'nome', d.data->>'nome')) from public.docs d, e where d.empresa_id = e.id and d.col = 'categorias'), '[]'::jsonb),
    'produtos', coalesce((select jsonb_agg(jsonb_build_object('nome', d.data->>'nome', 'preco', d.data->'preco', 'categoria_id', d.data->>'categoria_id',
        'esgotado', coalesce((d.data->>'controla_estoque')::boolean, false) and coalesce((d.data->>'estoque')::numeric, 0) <= 0))
      from public.docs d, e where d.empresa_id = e.id and d.col = 'produtos' and coalesce((d.data->>'ativo')::boolean, true)), '[]'::jsonb),
    'itens', coalesce((select jsonb_agg(d.data || jsonb_build_object('id', d.id)) from public.docs d, e where d.empresa_id = e.id and d.col = 'catalogo_itens'), '[]'::jsonb)
  ) end
$$;

-- ---------- segurança (RLS) ----------
alter table public.empresas enable row level security;
alter table public.membros enable row level security;
alter table public.convites enable row level security;
alter table public.docs enable row level security;

drop policy if exists emp_ler on public.empresas;
create policy emp_ler on public.empresas for select to authenticated using (id = (select public.minha_empresa()));

drop policy if exists mem_ler on public.membros;
create policy mem_ler on public.membros for select to authenticated using (empresa_id = (select public.minha_empresa()));
drop policy if exists mem_dono_apaga on public.membros;
create policy mem_dono_apaga on public.membros for delete to authenticated using (empresa_id = (select public.minha_empresa()) and (select public.sou_dono()) and papel = 'vendedor');
drop policy if exists mem_nome on public.membros;
create policy mem_nome on public.membros for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid() and empresa_id = (select public.minha_empresa()));

drop policy if exists conv_dono on public.convites;
create policy conv_dono on public.convites for all to authenticated
  using (empresa_id = (select public.minha_empresa()) and (select public.sou_dono()))
  with check (empresa_id = (select public.minha_empresa()) and (select public.sou_dono()));

drop policy if exists docs_ler on public.docs;
create policy docs_ler on public.docs for select to authenticated using (empresa_id = (select public.minha_empresa()));
drop policy if exists docs_criar on public.docs;
create policy docs_criar on public.docs for insert to authenticated
  with check (empresa_id = (select public.minha_empresa()) and (col <> 'config' or (select public.sou_dono())));
drop policy if exists docs_alterar on public.docs;
create policy docs_alterar on public.docs for update to authenticated
  using (empresa_id = (select public.minha_empresa()) and (col <> 'config' or (select public.sou_dono())))
  with check (empresa_id = (select public.minha_empresa()) and (col <> 'config' or (select public.sou_dono())));
drop policy if exists docs_apagar on public.docs;
create policy docs_apagar on public.docs for delete to authenticated
  using (empresa_id = (select public.minha_empresa()) and (col <> 'config' or (select public.sou_dono())));

-- o campo "papel" não pode ser trocado pelo próprio usuário
revoke update on public.membros from authenticated;
grant update (nome) on public.membros to authenticated;

revoke all on function public.catalogo(text) from public;
grant execute on function public.catalogo(text) to anon, authenticated;
revoke execute on function public.entrar(boolean), public.doc_merge(text,text,jsonb), public.reservar_codigos(text,int,text), public.definir_slug(text), public.minha_empresa(), public.sou_dono() from anon, public;
grant execute on function public.entrar(boolean), public.doc_merge(text,text,jsonb), public.reservar_codigos(text,int,text), public.definir_slug(text), public.minha_empresa(), public.sou_dono() to authenticated;

-- ---------- fotos do catálogo ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('fotos', 'fotos', true, 3145728, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = true;

drop policy if exists fotos_enviar on storage.objects;
create policy fotos_enviar on storage.objects for insert to authenticated
  with check (bucket_id = 'fotos' and (storage.foldername(name))[1] = (select public.minha_empresa())::text);
drop policy if exists fotos_trocar on storage.objects;
create policy fotos_trocar on storage.objects for update to authenticated
  using (bucket_id = 'fotos' and (storage.foldername(name))[1] = (select public.minha_empresa())::text);
drop policy if exists fotos_apagar on storage.objects;
create policy fotos_apagar on storage.objects for delete to authenticated
  using (bucket_id = 'fotos' and (storage.foldername(name))[1] = (select public.minha_empresa())::text);

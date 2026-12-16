-- Migração 2026-12-16: libera as escalas EAR, ECAP, HCL-32 e MDQ no banco.
-- Sem isto, gerar o link e enviar a resposta dessas escalas falham com
-- "Escala inválida". Rodar inteiro no SQL Editor do Supabase do psico.
-- Pode ser rodado mais de uma vez sem problema.

create or replace function escala_valida(p_escala text)
returns boolean
language sql
immutable
as $$
  select p_escala in (
    'cssrs', 'phq9', 'phq2', 'gad7', 'snap-iv', 'srq20', 'gds15', 'epds',
    'dass21', 'pss10', 'ocir', 'ybocs', 'aq10', 'ear', 'ecap', 'hcl32', 'mdq'
  );
$$;

alter table respostas_escala drop constraint if exists respostas_escala_escala_check;
alter table respostas_escala add constraint respostas_escala_escala_check
  check (escala_valida(escala));

alter table convites_escala drop constraint if exists convites_escala_escala_check;
alter table convites_escala add constraint convites_escala_escala_check
  check (escala_valida(escala));

create or replace function gerar_convite_escala(
  p_paciente_id uuid,
  p_escala text
)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_token text;
begin
  -- Ver comentário em gerar_convite_paciente sobre security definer x RLS.
  if not assinatura_ativa() then
    raise exception 'Assinatura inativa: reative seu plano para enviar escalas.';
  end if;

  if not exists (
    select 1 from pacientes
    where id = p_paciente_id and psicologo_id = auth.uid()
  ) then
    raise exception 'Paciente não encontrado';
  end if;

  if not escala_valida(p_escala) then
    raise exception 'Escala inválida';
  end if;

  select token into v_token
  from convites_escala
  where paciente_id = p_paciente_id and escala = p_escala;

  if v_token is null then
    -- Mesmo motivo do token em gerar_convite_paciente: gen_random_uuid() no
    -- lugar de gen_random_bytes (pgcrypto), que não existe neste projeto.
    v_token := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
    insert into convites_escala (paciente_id, escala, token)
    values (p_paciente_id, p_escala, v_token);
  end if;

  return v_token;
end;
$$;

create or replace function responder_escala_publico(
  p_psicologo_id uuid,
  p_escala text,
  p_paciente_nome text,
  p_respostas jsonb,
  p_token text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_paciente_id uuid;
begin
  if not exists (select 1 from perfis where id = p_psicologo_id) then
    raise exception 'Psicólogo não encontrado';
  end if;

  -- Token inválido/trocado falha alto em vez de gravar como anônimo: uma
  -- resposta que deveria entrar na ficha e some dela é pior que um erro.
  -- A checagem amarra token, escala e psicólogo — link de um paciente não
  -- serve para responder outra escala nem para outro profissional.
  if p_token is not null and p_token <> '' then
    select ce.paciente_id into v_paciente_id
    from convites_escala ce
    join pacientes p on p.id = ce.paciente_id
    where ce.token = p_token
      and ce.escala = p_escala
      and p.psicologo_id = p_psicologo_id;

    if v_paciente_id is null then
      raise exception 'Link inválido ou expirado.';
    end if;
  end if;

  if not escala_valida(p_escala) then
    raise exception 'Escala inválida';
  end if;

  if not checar_rate_limit('escala:' || p_psicologo_id::text, 8, interval '5 minutes') then
    raise exception 'Muitas respostas enviadas em pouco tempo. Aguarde alguns minutos e tente novamente.';
  end if;

  -- Camada extra: freia um único IP respondendo escalas de vários
  -- psicólogos diferentes rápido demais (o freio acima só olha um alvo).
  if client_ip() is not null
    and not checar_rate_limit('escala_ip:' || client_ip(), 20, interval '5 minutes')
  then
    raise exception 'Muitas respostas enviadas em pouco tempo. Aguarde alguns minutos e tente novamente.';
  end if;

  insert into respostas_escala (psicologo_id, escala, paciente_nome, respostas, paciente_id)
  values (p_psicologo_id, p_escala, nullif(trim(p_paciente_nome), ''), p_respostas, v_paciente_id)
  returning id into v_id;

  if v_paciente_id is not null then
    update convites_escala set respondido_em = now() where token = p_token;
  end if;

  return v_id;
end;
$$;

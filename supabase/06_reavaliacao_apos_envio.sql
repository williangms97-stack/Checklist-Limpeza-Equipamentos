-- =============================================================================
-- Checklist de Limpeza de Equipamentos — 06: reavaliação depois do envio
-- -----------------------------------------------------------------------------
-- Rodar depois do 01 ao 05. Pode ser executado de novo sem perder dados.
-- Antes: depois de enviado, o checklist não mudava mais pelo celular.
-- Agora: checklist enviado com item NC ainda não liberado pode receber, de quem o
-- fez, as reavaliações desses itens (até 3 no total por item). O servidor só aceita
-- reavaliações NOVAS em itens NC (as já gravadas não mudam), mais o resultado e o
-- termo recalculados. As não conformidades recebem as reavaliações, mas continuam
-- abertas: só o administrador encerra.
-- =============================================================================

create or replace function public.ckl_enviar_execucao(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  eu public.ckl_perfis := public.ckl_exigir(false);
  e jsonb := p -> 'execucao';
  v_id text := e ->> 'id';
  v_status text := e ->> 'status';
  v_atual jsonb;
  v_novo jsonb;
  v_agora text := to_char(clock_timestamp() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
  v_qtd int := 0;
  k text;
  ra jsonb;
  rn jsonb;
  n_antes int;
  n_novo int;
  x jsonb;
begin
  if v_id is null or coalesce(e ->> 'modeloId', '') = '' then
    raise exception 'Checklist incompleto.' using errcode = 'P0001';
  end if;
  if (e ->> 'responsavelId') is distinct from eu.id::text then
    raise exception 'O checklist pertence a outro usuário. Entre com o usuário que fez o checklist para enviá-lo.' using errcode = 'P0001';
  end if;
  if v_status not in ('em_andamento', 'concluido', 'concluido_nc', 'descartado') then
    raise exception 'Situação do checklist inválida.' using errcode = 'P0001';
  end if;
  if not exists (select 1 from public.ckl_modelos where id = e ->> 'modeloId') then
    raise exception 'O modelo deste checklist não existe no servidor.' using errcode = 'P0001';
  end if;

  select dados into v_atual from public.ckl_execucoes where id = v_id;
  if found then
    if (v_atual ->> 'responsavelId') is distinct from eu.id::text then
      raise exception 'Este checklist pertence a outro usuário.' using errcode = 'P0001';
    end if;

    -- reavaliação de itens NC depois do envio
    if (v_atual ->> 'status') = 'concluido_nc' and v_status = 'concluido_nc'
       and coalesce((e ->> 'reavaliadoAposEnvio')::boolean, false) then
      v_novo := v_atual;
      for k, ra in select key, value from jsonb_each(coalesce(v_atual -> 'respostas', '{}'::jsonb)) loop
        rn := e -> 'respostas' -> k;
        n_antes := jsonb_array_length(coalesce(ra -> 'reavaliacoes', '[]'::jsonb));
        n_novo := coalesce(jsonb_array_length(rn -> 'reavaliacoes'), 0);
        if ra ->> 'avaliacao' = 'NC' and n_novo > n_antes and n_novo <= 3
           and coalesce(ra -> 'reavaliacoes' -> -1 ->> 'resultado', '') <> 'C'
           -- as reavaliações que o servidor já tem continuam iguais (só acrescenta)
           and coalesce((select jsonb_agg(t.v order by t.i) from jsonb_array_elements(rn -> 'reavaliacoes') with ordinality t(v, i) where t.i <= n_antes), '[]'::jsonb)
               = coalesce(ra -> 'reavaliacoes', '[]'::jsonb) then
          v_novo := jsonb_set(v_novo, array['respostas', k, 'reavaliacoes'], rn -> 'reavaliacoes');
          v_qtd := v_qtd + 1;
        end if;
      end loop;
      if v_qtd > 0 then
        v_novo := v_novo || jsonb_build_object('reavaliadoAposEnvio', true, 'resultado', e -> 'resultado',
          'alteradoEm', e -> 'alteradoEm', 'liberadoEm', e -> 'liberadoEm');
        if e ->> 'termo' = 'liberada' then v_novo := v_novo || jsonb_build_object('termo', 'liberada'); end if;
        update public.ckl_execucoes set dados = v_novo where id = v_id;

        -- não conformidades: copia as reavaliações do item (continuam abertas)
        update public.ckl_nao_conformidades n
           set dados = n.dados || jsonb_build_object('reavaliacoes', s.r, 'atualizadoEm', v_agora,
                 'liberadoNaRodada', case when s.r -> -1 ->> 'resultado' = 'C' then s.r -> -1 -> 'rodada' else 'null'::jsonb end)
          from (select key as item, value -> 'reavaliacoes' as r from jsonb_each(v_novo -> 'respostas')) s
         where n.execucao_id = v_id and n.dados ->> 'itemId' = s.item
           and s.r is not null and n.dados -> 'reavaliacoes' is distinct from s.r;

        for x in select * from jsonb_array_elements(coalesce(p -> 'eventos', '[]'::jsonb)) loop
          if x ->> 'entidadeChave' = 'execucao:' || v_id then
            insert into public.ckl_historico (dados) values (x || jsonb_build_object('usuarioId', eu.id::text, 'usuarioNome', eu.nome))
              on conflict (id) do nothing;
          end if;
        end loop;
      end if;
      return jsonb_build_object('situacao', 'reavaliado', 'id', v_id, 'itens', v_qtd);
    end if;

    if (v_atual ->> 'status') <> 'em_andamento' then
      -- já enviado: depois disso só o administrador altera
      return jsonb_build_object('situacao', case when v_status = 'em_andamento' then 'ja_concluido' else 'ja_recebido' end, 'id', v_id);
    end if;
  end if;

  e := e || jsonb_build_object('responsavelNome', eu.nome, 'responsavelUsuario', eu.usuario);
  insert into public.ckl_execucoes (dados) values (e)
    on conflict (id) do update set dados = excluded.dados;

  for x in select * from jsonb_array_elements(coalesce(p -> 'fotos', '[]'::jsonb)) loop
    insert into public.ckl_fotos (dados) values ((x - 'dados') || jsonb_build_object('execucaoId', v_id))
      on conflict (id) do update set dados = excluded.dados;
  end loop;

  -- não conformidades só nascem no envio final; depois disso quem mexe é o administrador
  if v_status in ('concluido', 'concluido_nc') then
    for x in select * from jsonb_array_elements(coalesce(p -> 'naoConformidades', '[]'::jsonb)) loop
      insert into public.ckl_nao_conformidades (dados)
        values (x || jsonb_build_object('execucaoId', v_id, 'registradaPorId', eu.id::text, 'registradaPorNome', eu.nome))
        on conflict (id) do nothing;
    end loop;
  end if;

  for x in select * from jsonb_array_elements(coalesce(p -> 'eventos', '[]'::jsonb)) loop
    if x ->> 'entidadeChave' = 'execucao:' || v_id then
      insert into public.ckl_historico (dados) values (x || jsonb_build_object('usuarioId', eu.id::text, 'usuarioNome', eu.nome))
        on conflict (id) do nothing;
    end if;
  end loop;
  return jsonb_build_object('situacao', 'recebido', 'id', v_id);
end $$;

revoke all on function public.ckl_enviar_execucao(jsonb) from public, anon;
grant execute on function public.ckl_enviar_execucao(jsonb) to authenticated;

select 'Reavaliação depois do envio ativada' as resultado;

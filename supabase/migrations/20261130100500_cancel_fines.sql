alter table public.ledger add column reverses_charge_id bigint unique references public.ledger(id) on delete restrict;
alter table public.ledger drop constraint ledger_amount_pence_check,
  add constraint ledger_amount_pence_check check (
    (reverses_charge_id is null and amount_pence > 0) or
    (reverses_charge_id is not null and direction='charge' and category='fine' and amount_pence < 0 and reverses_charge_id <> id)
  );
alter table public.fines add column cancelled_amount_pence integer,
  add column reversal_ledger_id bigint unique references public.ledger(id) on delete restrict,
  drop constraint fines_amount_pence_check,
  add constraint fines_amount_pence_check check (
    (reversal_ledger_id is null and cancelled_amount_pence is null and amount_pence > 0) or
    (reversal_ledger_id is not null and cancelled_amount_pence is not null and cancelled_amount_pence > 0 and amount_pence = 0 and paid_pence = 0)
  );

create function public.guard_fine_reversal_entries() returns trigger
language plpgsql set search_path = public, pg_temp as $$
begin
  if tg_op <> 'INSERT' then
    if old.reverses_charge_id is not null or exists (select 1 from public.ledger where reverses_charge_id=old.id) then
      raise exception 'A reversed charge and its reversal must stay in the ledger';
    end if;
  end if;
  if tg_op = 'DELETE' then return old; end if;
  if new.reverses_charge_id is not null and (tg_op <> 'INSERT' or current_user in ('anon','authenticated')) then
    raise exception 'Use Cancel fine to reverse a charge';
  end if;
  return new;
end $$;
create trigger guard_fine_reversal_entries before insert or update or delete on public.ledger
for each row execute function public.guard_fine_reversal_entries();

create function public.cancel_fine(p_fine_id bigint, p_reason text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  f public.fines%rowtype;
  charge public.ledger%rowtype;
  reversal_id bigint;
  reason text := trim(coalesce(p_reason,''));
begin
  if auth.uid() is null or not coalesce(public.is_approved(),false) or coalesce(public.current_role(),'') not in ('chair','fines') then
    raise exception 'Only the chair and fines secretaries can cancel fines' using errcode='42501';
  end if;
  if length(reason) not between 1 and 200 then raise exception 'Enter a cancellation reason (up to 200 characters)'; end if;
  select * into strict f from public.fines where id=p_fine_id for update;
  if f.reversal_ledger_id is not null then return; end if;
  select * into charge from public.ledger where id=f.charge_ledger_id for update;
  if not found or charge.category <> 'fine' or charge.direction <> 'charge' or charge.player_id is distinct from f.player_id or charge.amount_pence <> f.amount_pence then
    raise exception 'The linked charge does not match this fine. Ask the treasurer to check the ledger.';
  end if;
  insert into public.ledger(player_id,direction,category,amount_pence,description,entry_date,created_by,reverses_charge_id)
    values(f.player_id,'charge','fine',-f.amount_pence,'Cancelled fine: '||f.fine_type||' — '||reason,current_date,auth.uid(),charge.id)
    returning id into reversal_id;
  update public.fines set amount_pence=0,paid_pence=0,cancelled_amount_pence=f.amount_pence,
    reversal_ledger_id=reversal_id,updated_at=now() where id=f.id;
  perform public.recalculate_fines(f.player_id);
  insert into public.fine_edit_audit(fine_id,edited_by,before_values,after_values)
    values(f.id,auth.uid(),to_jsonb(f),jsonb_build_object('action','cancel','reason',reason,'reversal_ledger_id',reversal_id,'amount_pence',0));
end $$;
revoke all on function public.cancel_fine(bigint,text) from public,anon;
grant execute on function public.cancel_fine(bigint,text) to authenticated;
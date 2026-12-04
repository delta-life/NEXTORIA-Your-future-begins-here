-- NEXTORIA BANK: server-validated virtual banking for NEXTORIA VM.
-- Run once in the Supabase SQL Editor for this project.
create extension if not exists pgcrypto;

create table if not exists public.nextoria_bank_accounts (
  user_id uuid primary key references public.player_profiles(id) on delete cascade,
  account_number text not null unique,
  account_type text not null default 'Everyday' check (account_type in ('Everyday','Premium','Business')),
  savings_balance numeric(18,2) not null default 0 check (savings_balance >= 0),
  savings_goal numeric(18,2) not null default 0 check (savings_goal >= 0),
  card_theme text not null default 'midnight' check (card_theme in ('midnight','royal','emerald','sunset')),
  card_frozen boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.nextoria_bank_transactions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.player_profiles(id) on delete cascade,
  transaction_type text not null,
  amount numeric(18,2) not null check (amount > 0),
  direction text not null check (direction in ('credit','debit','info')),
  counterparty text,
  description text not null default '',
  reference_id uuid not null default gen_random_uuid(),
  request_id uuid,
  balance_after numeric(18,2),
  created_at timestamptz not null default now()
);
create unique index if not exists nextoria_bank_request_once
  on public.nextoria_bank_transactions(user_id, request_id) where request_id is not null;
create index if not exists nextoria_bank_tx_user_date
  on public.nextoria_bank_transactions(user_id, created_at desc);

create table if not exists public.nextoria_bank_loans (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.player_profiles(id) on delete cascade,
  principal numeric(18,2) not null check (principal > 0),
  outstanding numeric(18,2) not null check (outstanding >= 0),
  installment_amount numeric(18,2) not null,
  installments_total integer not null default 5,
  installments_paid integer not null default 0,
  status text not null default 'active' check (status in ('active','paid')),
  created_at timestamptz not null default now(),
  next_due_at timestamptz not null default (now() + interval '7 days')
);
create unique index if not exists nextoria_bank_one_active_loan
  on public.nextoria_bank_loans(user_id) where status='active';

alter table public.nextoria_bank_accounts enable row level security;
alter table public.nextoria_bank_transactions enable row level security;
alter table public.nextoria_bank_loans enable row level security;

drop policy if exists "Players read their NEXTORIA bank account" on public.nextoria_bank_accounts;
create policy "Players read their NEXTORIA bank account"
  on public.nextoria_bank_accounts for select to authenticated using (auth.uid() = user_id);
drop policy if exists "Players read their NEXTORIA bank transactions" on public.nextoria_bank_transactions;
create policy "Players read their NEXTORIA bank transactions"
  on public.nextoria_bank_transactions for select to authenticated using (auth.uid() = user_id);
drop policy if exists "Players read their NEXTORIA bank loans" on public.nextoria_bank_loans;
create policy "Players read their NEXTORIA bank loans"
  on public.nextoria_bank_loans for select to authenticated using (auth.uid() = user_id);

revoke insert, update, delete on public.nextoria_bank_accounts from anon, authenticated;
revoke insert, update, delete on public.nextoria_bank_transactions from anon, authenticated;
revoke insert, update, delete on public.nextoria_bank_loans from anon, authenticated;
grant select on public.nextoria_bank_accounts, public.nextoria_bank_transactions, public.nextoria_bank_loans to authenticated;

create or replace function public.nextoria_bank_open_account()
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_username text;
  v_number text;
  v_account public.nextoria_bank_accounts%rowtype;
begin
  if v_uid is null then raise exception 'Sign in to open a NEXTORIA BANK account.'; end if;
  select username into v_username from public.player_profiles where id=v_uid;
  if v_username is null then raise exception 'Your NEXTORIA player profile was not found.'; end if;
  select * into v_account from public.nextoria_bank_accounts where user_id=v_uid;
  if not found then
    loop
      v_number := 'NX' || lpad((floor(random()*10000000000))::bigint::text,10,'0');
      exit when not exists(select 1 from public.nextoria_bank_accounts where account_number=v_number);
    end loop;
    insert into public.nextoria_bank_accounts(user_id,account_number)
      values(v_uid,v_number) on conflict(user_id) do nothing;
    select * into v_account from public.nextoria_bank_accounts where user_id=v_uid;
  end if;
  return jsonb_build_object('account_number',v_account.account_number,'account_type',v_account.account_type,'created_at',v_account.created_at);
end; $$;

create or replace function public.nextoria_bank_dashboard()
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_profile public.player_profiles%rowtype;
  v_account public.nextoria_bank_accounts%rowtype;
  v_loan jsonb;
  v_transactions jsonb;
begin
  if v_uid is null then raise exception 'Sign in to use NEXTORIA BANK.'; end if;
  perform public.nextoria_bank_open_account();
  select * into v_profile from public.player_profiles where id=v_uid;
  select * into v_account from public.nextoria_bank_accounts where user_id=v_uid;
  select to_jsonb(l) into v_loan from public.nextoria_bank_loans l where l.user_id=v_uid and l.status='active' order by l.created_at desc limit 1;
  select coalesce(jsonb_agg(to_jsonb(t) order by t.created_at desc),'[]'::jsonb) into v_transactions
    from (select * from public.nextoria_bank_transactions where user_id=v_uid order by created_at desc limit 40) t;
  return jsonb_build_object(
    'username',v_profile.username,'available_balance',coalesce(v_profile.balance,0),
    'loan_balance',coalesce(v_profile.loan_balance,0),
    'account',to_jsonb(v_account),'active_loan',coalesce(v_loan,'null'::jsonb),
    'transactions',v_transactions
  );
end; $$;

create or replace function public.nextoria_bank_transfer(
  p_recipient_username text, p_amount numeric, p_description text default '', p_request_id uuid default gen_random_uuid()
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_sender public.player_profiles%rowtype;
  v_recipient public.player_profiles%rowtype;
  v_sender_account public.nextoria_bank_accounts%rowtype;
  v_recipient_account public.nextoria_bank_accounts%rowtype;
  v_sender_new numeric(18,2);
  v_recipient_new numeric(18,2);
  v_ref uuid := gen_random_uuid();
begin
  if v_uid is null then raise exception 'Sign in before transferring VM.'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 1000000000 then raise exception 'Enter a valid transfer amount.'; end if;
  if p_recipient_username is null or length(trim(p_recipient_username)) < 3 then raise exception 'Enter a valid recipient username.'; end if;
  if exists(select 1 from public.nextoria_bank_transactions where user_id=v_uid and request_id=p_request_id) then
    return jsonb_build_object('status','already_processed','reference_id',p_request_id);
  end if;
  select * into v_recipient from public.player_profiles where lower(username)=lower(trim(p_recipient_username));
  if not found then raise exception 'Recipient NEXTORIA username was not found.'; end if;
  if v_recipient.id=v_uid then raise exception 'You cannot transfer VM to yourself.'; end if;
  perform id from public.player_profiles where id in (v_uid,v_recipient.id) order by id for update;
  select * into v_sender from public.player_profiles where id=v_uid;
  select * into v_recipient from public.player_profiles where id=v_recipient.id;
  select * into v_sender_account from public.nextoria_bank_accounts where user_id=v_uid for update;
  if not found then raise exception 'Open your NEXTORIA BANK account first.'; end if;
  select * into v_recipient_account from public.nextoria_bank_accounts where user_id=v_recipient.id;
  if not found then raise exception 'The recipient must open a NEXTORIA BANK account before receiving VM.'; end if;
  if coalesce(v_sender.balance,0) < p_amount then raise exception 'Insufficient available VM balance.'; end if;
  v_sender_new := round(v_sender.balance-p_amount,2);
  v_recipient_new := round(coalesce(v_recipient.balance,0)+p_amount,2);
  update public.player_profiles set balance=v_sender_new where id=v_uid;
  update public.player_profiles set balance=v_recipient_new where id=v_recipient.id;
  insert into public.nextoria_bank_transactions(user_id,transaction_type,amount,direction,counterparty,description,reference_id,request_id,balance_after)
    values(v_uid,'player_transfer',p_amount,'debit',v_recipient.username,left(coalesce(p_description,''),120),v_ref,p_request_id,v_sender_new);
  insert into public.nextoria_bank_transactions(user_id,transaction_type,amount,direction,counterparty,description,reference_id,balance_after)
    values(v_recipient.id,'player_transfer',p_amount,'credit',v_sender.username,left(coalesce(p_description,''),120),v_ref,null,v_recipient_new);
  return jsonb_build_object('status','completed','reference_id',v_ref,'amount',p_amount,'recipient',v_recipient.username,'available_balance',v_sender_new);
end; $$;

create or replace function public.nextoria_bank_savings_move(p_direction text,p_amount numeric)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_profile public.player_profiles%rowtype;
  v_account public.nextoria_bank_accounts%rowtype;
  v_balance numeric(18,2);
  v_savings numeric(18,2);
begin
  if v_uid is null then raise exception 'Sign in to manage savings.'; end if;
  if p_direction not in ('deposit','withdraw') or p_amount is null or p_amount<=0 or p_amount>1000000000 then raise exception 'Enter a valid savings amount.'; end if;
  select * into v_profile from public.player_profiles where id=v_uid for update;
  select * into v_account from public.nextoria_bank_accounts where user_id=v_uid for update;
  if not found then raise exception 'Open your NEXTORIA BANK account first.'; end if;
  if p_direction='deposit' then
    if coalesce(v_profile.balance,0)<p_amount then raise exception 'Insufficient available VM balance.'; end if;
    v_balance:=round(v_profile.balance-p_amount,2); v_savings:=round(v_account.savings_balance+p_amount,2);
  else
    if v_account.savings_balance<p_amount then raise exception 'Insufficient savings balance.'; end if;
    v_balance:=round(coalesce(v_profile.balance,0)+p_amount,2); v_savings:=round(v_account.savings_balance-p_amount,2);
  end if;
  update public.player_profiles set balance=v_balance where id=v_uid;
  update public.nextoria_bank_accounts set savings_balance=v_savings where user_id=v_uid;
  insert into public.nextoria_bank_transactions(user_id,transaction_type,amount,direction,description,balance_after)
    values(v_uid,case when p_direction='deposit' then 'savings_deposit' else 'savings_withdrawal' end,p_amount,
      case when p_direction='deposit' then 'debit' else 'credit' end,'NEXTORIA Savings',v_balance);
  return jsonb_build_object('available_balance',v_balance,'savings_balance',v_savings);
end; $$;

create or replace function public.nextoria_bank_set_savings_goal(p_goal numeric)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid(); v_goal numeric(18,2);
begin
  if v_uid is null then raise exception 'Sign in to set a savings goal.'; end if;
  if p_goal is null or p_goal<0 or p_goal>100000000000 then raise exception 'Enter a valid savings goal.'; end if;
  update public.nextoria_bank_accounts set savings_goal=round(p_goal,2) where user_id=v_uid;
  if not found then raise exception 'Open your NEXTORIA BANK account first.'; end if;
  select savings_goal into v_goal from public.nextoria_bank_accounts where user_id=v_uid;
  return jsonb_build_object('savings_goal',v_goal);
end; $$;

create or replace function public.nextoria_bank_set_card(p_theme text,p_frozen boolean)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_uid uuid:=auth.uid();
begin
  if v_uid is null then raise exception 'Sign in to manage your virtual card.'; end if;
  if p_theme not in ('midnight','royal','emerald','sunset') then raise exception 'Choose a valid card design.'; end if;
  update public.nextoria_bank_accounts set card_theme=p_theme,card_frozen=coalesce(p_frozen,false) where user_id=v_uid;
  if not found then raise exception 'Open your NEXTORIA BANK account first.'; end if;
  return jsonb_build_object('card_theme',p_theme,'card_frozen',coalesce(p_frozen,false));
end; $$;

create or replace function public.nextoria_bank_apply_loan(p_amount numeric)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
  v_uid uuid:=auth.uid(); v_profile public.player_profiles%rowtype; v_loan public.nextoria_bank_loans%rowtype;
  v_installment numeric(18,2); v_balance numeric(18,2);
begin
  if v_uid is null then raise exception 'Sign in to apply for a virtual loan.'; end if;
  if p_amount is null or p_amount<10000 or p_amount>2000000 then raise exception 'Virtual loans must be between ₦10,000 and ₦2,000,000.'; end if;
  select * into v_profile from public.player_profiles where id=v_uid for update;
  if exists(select 1 from public.nextoria_bank_loans where user_id=v_uid and status='active') then raise exception 'Repay your current virtual loan before applying again.'; end if;
  v_installment:=round(p_amount/5,2); v_balance:=round(coalesce(v_profile.balance,0)+p_amount,2);
  insert into public.nextoria_bank_loans(user_id,principal,outstanding,installment_amount) values(v_uid,p_amount,p_amount,v_installment) returning * into v_loan;
  update public.player_profiles set balance=v_balance,loan_balance=coalesce(loan_balance,0)+p_amount where id=v_uid;
  insert into public.nextoria_bank_transactions(user_id,transaction_type,amount,direction,description,balance_after)
    values(v_uid,'virtual_loan_disbursement',p_amount,'credit','Optional 0% game loan · 5 weekly instalments',v_balance);
  return jsonb_build_object('loan_id',v_loan.id,'principal',p_amount,'installment_amount',v_installment,'installments_total',5,'outstanding',p_amount,'available_balance',v_balance);
end; $$;

create or replace function public.nextoria_bank_repay_loan()
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
  v_uid uuid:=auth.uid(); v_profile public.player_profiles%rowtype; v_loan public.nextoria_bank_loans%rowtype;
  v_payment numeric(18,2); v_balance numeric(18,2); v_left numeric(18,2);
begin
  if v_uid is null then raise exception 'Sign in to repay a virtual loan.'; end if;
  select * into v_profile from public.player_profiles where id=v_uid for update;
  select * into v_loan from public.nextoria_bank_loans where user_id=v_uid and status='active' for update;
  if not found then raise exception 'You have no active NEXTORIA virtual loan.'; end if;
  v_payment:=least(v_loan.installment_amount,v_loan.outstanding);
  if coalesce(v_profile.balance,0)<v_payment then raise exception 'Insufficient available VM for this instalment.'; end if;
  v_balance:=round(v_profile.balance-v_payment,2); v_left:=round(v_loan.outstanding-v_payment,2);
  update public.player_profiles set balance=v_balance,loan_balance=greatest(0,coalesce(loan_balance,0)-v_payment) where id=v_uid;
  update public.nextoria_bank_loans set outstanding=v_left,installments_paid=installments_paid+1,
    status=case when v_left=0 then 'paid' else 'active' end,next_due_at=next_due_at+interval '7 days' where id=v_loan.id;
  insert into public.nextoria_bank_transactions(user_id,transaction_type,amount,direction,description,balance_after)
    values(v_uid,'virtual_loan_repayment',v_payment,'debit','Virtual loan instalment',v_balance);
  return jsonb_build_object('payment',v_payment,'outstanding',v_left,'available_balance',v_balance);
end; $$;

revoke all on function public.nextoria_bank_open_account() from public, anon;
revoke all on function public.nextoria_bank_dashboard() from public, anon;
revoke all on function public.nextoria_bank_transfer(text,numeric,text,uuid) from public, anon;
revoke all on function public.nextoria_bank_savings_move(text,numeric) from public, anon;
revoke all on function public.nextoria_bank_set_savings_goal(numeric) from public, anon;
revoke all on function public.nextoria_bank_set_card(text,boolean) from public, anon;
revoke all on function public.nextoria_bank_apply_loan(numeric) from public, anon;
revoke all on function public.nextoria_bank_repay_loan() from public, anon;

grant execute on function public.nextoria_bank_open_account() to authenticated;
grant execute on function public.nextoria_bank_dashboard() to authenticated;
grant execute on function public.nextoria_bank_transfer(text,numeric,text,uuid) to authenticated;
grant execute on function public.nextoria_bank_savings_move(text,numeric) to authenticated;
grant execute on function public.nextoria_bank_set_savings_goal(numeric) to authenticated;
grant execute on function public.nextoria_bank_set_card(text,boolean) to authenticated;
grant execute on function public.nextoria_bank_apply_loan(numeric) to authenticated;
grant execute on function public.nextoria_bank_repay_loan() to authenticated;

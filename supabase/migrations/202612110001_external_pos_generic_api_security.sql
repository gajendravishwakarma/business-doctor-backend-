-- Generic External POS API credentials and replay protection.
-- Secrets are stored as SHA-256 hashes; plaintext is returned only during rotation.
create table if not exists public.external_pos_api_secrets (
  connection_id uuid primary key references public.external_pos_connections(id) on delete cascade,
  secret_hash text not null check (secret_hash ~ '^[a-f0-9]{64}$'),
  rotated_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
alter table public.external_pos_api_secrets enable row level security;
revoke all on public.external_pos_api_secrets from anon, authenticated;
grant all on public.external_pos_api_secrets to service_role;

create table if not exists public.external_pos_webhook_events (
  id uuid primary key default gen_random_uuid(),
  connection_id uuid not null references public.external_pos_connections(id) on delete cascade,
  event_id text not null,
  received_at timestamptz not null default now(),
  unique (connection_id, event_id)
);
alter table public.external_pos_webhook_events enable row level security;
revoke all on public.external_pos_webhook_events from anon, authenticated;
grant all on public.external_pos_webhook_events to service_role;

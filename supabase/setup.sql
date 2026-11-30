-- Web Robo: complete setup for Supabase SQL Editor.
-- Run this file instead of manually running migrations 001–006.
-- Supports a new database or the partial setup created by those migrations.
-- Preserves existing data and settings. Safe to rerun.
-- Does not register migrations in the Supabase CLI migration history.

begin;


create extension if not exists "pgcrypto";

-- O campanie = o căutare (regiune + categorie) care produce lead-uri
create table if not exists public.campaigns (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  region      text not null,            -- ex: "Cluj-Napoca, Cluj"
  category    text not null,            -- ex: "pensiune", "cabinet stomatologic"
  max_results int  not null default 40,
  status      text not null default 'queued'
              check (status in ('queued','discovering','done','failed')),
  created_at  timestamptz not null default now()
);

-- Pipeline-ul unui lead, de la descoperire la răspuns
do $migration$
begin
  if to_regtype('public.lead_status') is null then
    create type public.lead_status as enum (
  'discovered',      -- găsit în Places
  'no_website',      -- nu are site: candidat și mai bun, dar fără audit
  'auditing',
  'audited',         -- are old_site_score
  'rejected',        -- scor prea mic sau respins manual
  'generating',
  'mockup_ready',    -- așteaptă aprobare manuală
  'approved',
  'sending',
  'sent',
  'replied',
  'failed'
);
  end if;
end;
$migration$;

create table if not exists public.leads (
  id              uuid primary key default gen_random_uuid(),
  campaign_id     uuid references public.campaigns(id) on delete cascade,
  slug            text unique not null,
  place_id        text unique,
  name            text not null,
  address         text,
  phone           text,
  website         text,
  email           text,
  cui             text,                  -- completat manual sau dintr-un agregator
  status          public.lead_status not null default 'discovered',

  -- Audit site vechi
  audit           jsonb,                 -- detalii: viewport, https, jquery, copyright_year, pagespeed...
  old_site_score  int,                   -- 0-100, mai mare = mai vechi/mai slab
  old_site_reason text,

  -- Conținut extras + mockup
  extracted       jsonb,                 -- { tagline, services[], about, colors[], logo_url }
  mockup_html     text,
  mockup_screenshot_url text,

  -- Email
  email_subject   text,
  email_body      text,
  sent_at         timestamptz,
  resend_id       text,
  opened_at       timestamptz,
  replied_at      timestamptz,

  error           text,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);

create index if not exists leads_campaign_idx on public.leads(campaign_id);
create index if not exists leads_status_idx   on public.leads(status);

create or replace function public.set_updated_at() returns trigger
set search_path = public
as $$
begin new.updated_at := now(); return new; end;
$$ language plpgsql;

drop trigger if exists leads_updated_at on public.leads;
create trigger leads_updated_at before update on public.leads
  for each row execute function public.set_updated_at();

-- Jurnal de evenimente per lead (util în dashboard pentru debugging)
create table if not exists public.lead_events (
  id         bigserial primary key,
  lead_id    uuid references public.leads(id) on delete cascade,
  step       text not null,
  message    text,
  payload    jsonb,
  created_at timestamptz not null default now()
);
create index if not exists lead_events_lead_idx on public.lead_events(lead_id);

-- RLS: aplicația folosește cheia secretă sb_secret_... pe server (rolul PostgreSQL service_role), deci blocăm accesul anon.
alter table public.campaigns   enable row level security;
alter table public.leads       enable row level security;
alter table public.lead_events enable row level security;
-- Web Robo: etapa Contract + notițe
alter type public.lead_status add value if not exists 'negotiating';
alter type public.lead_status add value if not exists 'won';
alter type public.lead_status add value if not exists 'lost';

alter table public.leads add column if not exists notes text;
alter table public.leads add column if not exists contract_value numeric;
alter table public.leads add column if not exists last_followup_at timestamptz;
-- Web Robo: setări în DB + șabloane de email

create table if not exists public.settings (
  id         int primary key default 1 check (id = 1),
  data       jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
insert into public.settings (id) values (1) on conflict do nothing;

create table if not exists public.email_templates (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  subject     text not null,
  body        text not null,            -- text simplu cu {{variabile}}
  ai_rewrite  boolean not null default false, -- true: LLM personalizează pornind de la șablon
  is_default  boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
drop trigger if exists email_templates_updated_at on public.email_templates;
create trigger email_templates_updated_at before update on public.email_templates
  for each row execute function public.set_updated_at();

alter table public.leads add column if not exists template_id uuid references public.email_templates(id) on delete set null;

alter table public.settings enable row level security;
alter table public.email_templates enable row level security;

-- Șablon implicit
insert into public.email_templates (name, subject, body, ai_rewrite, is_default)
select
  'Propunere standard',
  'Site nou pentru {{firma}} – gratuit, doar 25 $/lună mentenanță',
  'Bună ziua,

Mă numesc {{expeditor}} și construiesc site-uri pentru afaceri locale. Am dat peste {{firma}} și mi-am permis să schițez, gratuit, cum ar putea arăta pagina dumneavoastră principală cu un design actual:

{{link}}

Este doar o propunere – nimic nu a fost publicat în numele dumneavoastră, iar dacă doriți, o șterg imediat.

Cum funcționează: realizarea site-ului este gratuită, pentru că folosesc agenți AI care fac cea mai mare parte din muncă. Plătiți doar mentenanța – găzduire, actualizări, modificări de conținut și suport – 25 $ pe lună, mult sub prețul pieței. Fără contract pe termen lung, puteți renunța oricând.

Dacă vă place direcția, răspundeți la acest email și vă fac site-ul complet în câteva zile.

O zi bună,
{{expeditor}}
{{firma_expeditor}}',
  false,
  not exists (select 1 from public.email_templates where is_default)
where not exists (select 1 from public.email_templates where name = 'Propunere standard');
-- Web Robo: statistici campanie (câte firme găsite / câte noi)
alter table public.campaigns add column if not exists found int;
alter table public.campaigns add column if not exists new_leads int;
-- Web Robo: surse multiple + țintă de firme noi + dedublare pe domeniu

alter table public.campaigns add column if not exists target int not null default 20;         -- câte firme NOI vrem
alter table public.campaigns add column if not exists sources text[] not null default '{places}'; -- places, osm
alter table public.campaigns add column if not exists queries_total int;
alter table public.campaigns add column if not exists queries_done int not null default 0;
alter table public.campaigns add column if not exists log jsonb not null default '[]'::jsonb;   -- [{query, source, found, new}]

alter table public.leads add column if not exists domain text;      -- hostname normalizat (fără www), pentru dedublare între surse
alter table public.leads add column if not exists source text not null default 'places';
alter table public.leads add column if not exists caen text;

update public.leads set domain = lower(regexp_replace(regexp_replace(website, '^https?://(www\.)?', ''), '/.*$', ''))
  where website is not null and domain is null;

create unique index if not exists leads_domain_uniq on public.leads(domain) where domain is not null;
-- Web Robo: marcaje (stea / bookmark / arhivă) — nu schimbă etapa, doar evidențiază
alter table public.leads add column if not exists starred boolean not null default false;
alter table public.leads add column if not exists bookmarked boolean not null default false;
alter table public.leads add column if not exists archived boolean not null default false;
create index if not exists leads_flags_idx on public.leads(starred, bookmarked, archived);

-- Explicit backend privileges; the new secret key uses the service_role DB role.
grant usage on schema public to service_role;
grant all privileges on table public.campaigns, public.leads,
  public.lead_events, public.settings, public.email_templates to service_role;
grant usage, select on sequence public.lead_events_id_seq to service_role;

commit;


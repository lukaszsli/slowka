-- =====================================================================
--  Słówka – schemat bazy danych dla Supabase
--  Wklej całość w: Supabase → SQL Editor → New query → Run
-- =====================================================================

-- Profile: nauczyciel i uczniowie
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  role        text not null check (role in ('teacher','student')),
  name        text not null,
  login       text unique,
  lang        text not null default 'en' check (lang in ('en','es','ru')),
  is_child    boolean not null default false,
  created_at  timestamptz not null default now()
);

-- Lekcje (zestawy słówek) – każda należy do jednego ucznia
create table if not exists public.lessons (
  id          uuid primary key default gen_random_uuid(),
  student_id  uuid not null references public.profiles(id) on delete cascade,
  title       text not null,
  created_at  timestamptz not null default now()
);

-- Słówka
create table if not exists public.words (
  id          uuid primary key default gen_random_uuid(),
  student_id  uuid not null references public.profiles(id) on delete cascade,
  lesson_id   uuid references public.lessons(id) on delete set null,
  polish      text not null,
  tr          jsonb not null default '{}'::jsonb,   -- {"en": "...", "es": "...", "ru": "..."}
  example     text not null default '',
  example_tr  jsonb not null default '{}'::jsonb,
  gender      text not null default '',
  note        text not null default '',
  image_url   text not null default '',             -- mały obrazek jako data:image/jpeg
  source      text not null default 'teacher' check (source in ('teacher','student')),
  verified    boolean not null default true,
  created_at  timestamptz not null default now()
);
create index if not exists words_student_idx on public.words(student_id);
create index if not exists words_lesson_idx on public.words(lesson_id);

-- Postęp nauki (system powtórek)
create table if not exists public.progress (
  word_id     uuid primary key references public.words(id) on delete cascade,
  student_id  uuid not null references public.profiles(id) on delete cascade,
  box         int not null default 0,
  due_at      timestamptz not null default now(),
  correct     int not null default 0,
  wrong       int not null default 0,
  last_seen   timestamptz
);
create index if not exists progress_student_idx on public.progress(student_id);

-- Aktywność dzienna (seria dni, wykres)
create table if not exists public.activity (
  student_id  uuid not null references public.profiles(id) on delete cascade,
  day         date not null,
  answers     int not null default 0,
  correct     int not null default 0,
  primary key (student_id, day)
);

-- ---------- funkcje pomocnicze ----------
create or replace function public.is_teacher() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and role = 'teacher');
$$;

create or replace function public.teacher_exists() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where role = 'teacher');
$$;
grant execute on function public.teacher_exists() to anon, authenticated;

create or replace function public.log_activity(p_day date, p_answers int, p_correct int) returns void
language sql security definer set search_path = public as $$
  insert into activity (student_id, day, answers, correct)
  values (auth.uid(), p_day, p_answers, p_correct)
  on conflict (student_id, day) do update
    set answers = activity.answers + excluded.answers,
        correct = activity.correct + excluded.correct;
$$;
grant execute on function public.log_activity(date, int, int) to authenticated;

create or replace function public.teacher_overview()
returns table (student_id uuid, words int, unverified int, due int, mastered int, days date[])
language sql stable security definer set search_path = public as $$
  select p.id,
    (select count(*) from words w where w.student_id = p.id)::int,
    (select count(*) from words w where w.student_id = p.id and not w.verified)::int,
    (select count(*) from words w left join progress g on g.word_id = w.id
       where w.student_id = p.id and (g.word_id is null or g.due_at <= now()))::int,
    (select count(*) from progress g where g.student_id = p.id and g.box >= 4)::int,
    coalesce((select array_agg(a.day order by a.day desc) from activity a
       where a.student_id = p.id and a.answers > 0 and a.day > current_date - 60), '{}')
  from profiles p
  where p.role = 'student' and public.is_teacher();
$$;
grant execute on function public.teacher_overview() to authenticated;


-- ---------- dostęp aplikacji do tabel (Data API) ----------
-- Potrzebne, gdy przy tworzeniu projektu NIE zaznaczono „Grant API access to new tables automatically”.
-- Same uprawnienia nic nie odsłaniają: o tym, kto co widzi, decydują zasady RLS niżej.
grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on public.profiles, public.lessons, public.words, public.progress, public.activity to authenticated;
grant execute on function public.is_teacher() to authenticated;

-- ---------- zabezpieczenia (Row Level Security) ----------
alter table public.profiles enable row level security;
alter table public.lessons  enable row level security;
alter table public.words    enable row level security;
alter table public.progress enable row level security;
alter table public.activity enable row level security;

-- profiles
drop policy if exists "profiles read"   on public.profiles;
drop policy if exists "profiles teacher" on public.profiles;
drop policy if exists "profiles first teacher" on public.profiles;
create policy "profiles read" on public.profiles for select
  using (id = auth.uid() or public.is_teacher());
create policy "profiles teacher" on public.profiles for all
  using (public.is_teacher()) with check (public.is_teacher());
create policy "profiles first teacher" on public.profiles for insert
  with check (id = auth.uid() and role = 'teacher' and not public.teacher_exists());

-- lessons
drop policy if exists "lessons teacher" on public.lessons;
drop policy if exists "lessons student read" on public.lessons;
create policy "lessons teacher" on public.lessons for all
  using (public.is_teacher()) with check (public.is_teacher());
create policy "lessons student read" on public.lessons for select
  using (student_id = auth.uid());

-- words
drop policy if exists "words teacher" on public.words;
drop policy if exists "words student read" on public.words;
drop policy if exists "words student add" on public.words;
drop policy if exists "words student delete" on public.words;
create policy "words teacher" on public.words for all
  using (public.is_teacher()) with check (public.is_teacher());
create policy "words student read" on public.words for select
  using (student_id = auth.uid());
create policy "words student add" on public.words for insert
  with check (student_id = auth.uid() and source = 'student' and verified = false and lesson_id is null);
create policy "words student delete" on public.words for delete
  using (student_id = auth.uid() and source = 'student' and verified = false);

-- progress
drop policy if exists "progress teacher read" on public.progress;
drop policy if exists "progress student" on public.progress;
create policy "progress teacher read" on public.progress for select
  using (public.is_teacher());
create policy "progress student" on public.progress for all
  using (student_id = auth.uid()) with check (student_id = auth.uid());

-- activity
drop policy if exists "activity teacher read" on public.activity;
drop policy if exists "activity student read" on public.activity;
create policy "activity teacher read" on public.activity for select
  using (public.is_teacher());
create policy "activity student read" on public.activity for select
  using (student_id = auth.uid());

-- ClassWall 匿名問答牆 schema（含按讚硬化）
-- 整檔冪等：可重複執行不會 mutate data / 不會重複 grant
-- 在 Supabase Dashboard → SQL Editor 貼整段，或 `supabase db push` 自動套用

-- 1. questions 表
create table if not exists public.questions (
  id uuid primary key default gen_random_uuid(),
  content text not null check (char_length(content) between 1 and 500),
  likes integer not null default 0 check (likes >= 0),
  created_at timestamptz not null default now()
);

create index if not exists questions_likes_created_idx
  on public.questions (likes desc, created_at desc);

-- 2. answers 表（一對多：一個 question 有多個 answers）
create table if not exists public.answers (
  id uuid primary key default gen_random_uuid(),
  question_id uuid not null references public.questions (id) on delete cascade,
  content text not null check (char_length(content) between 1 and 500),
  created_at timestamptz not null default now()
);

create index if not exists answers_question_id_idx
  on public.answers (question_id);

-- 3. 按讚去重表：一個 anon_id 對一題只能 +1 一次（DB 端強制）
create table if not exists public.question_likes (
  question_id uuid not null references public.questions (id) on delete cascade,
  anon_id text not null,
  created_at timestamptz not null default now(),
  primary key (question_id, anon_id)
);

create index if not exists question_likes_question_id_idx
  on public.question_likes (question_id);

-- 4. 開啟 Realtime（idempotent：判斷表是否已在 publication 內再加）
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
     where pubname = 'supabase_realtime'
       and schemaname = 'public'
       and tablename = 'questions'
  ) then
    execute 'alter publication supabase_realtime add table public.questions';
  end if;
  if not exists (
    select 1 from pg_publication_tables
     where pubname = 'supabase_realtime'
       and schemaname = 'public'
       and tablename = 'answers'
  ) then
    execute 'alter publication supabase_realtime add table public.answers';
  end if;
end $$;

-- 5. RLS
alter table public.questions enable row level security;
alter table public.answers enable row level security;
alter table public.question_likes enable row level security;
-- ⚠️ question_likes 故意「不給任何 policy」→ anon 完全摸不到，
--    只有下方 SECURITY DEFINER 函式以 owner (postgres) 身份能寫入

drop policy if exists "anyone can read questions" on public.questions;
create policy "anyone can read questions"
  on public.questions for select
  using (true);

drop policy if exists "anyone can insert questions" on public.questions;
create policy "anyone can insert questions"
  on public.questions for insert
  with check (true);

-- ⚠️ 不再給 anon UPDATE 權限 — 按讚一律走下方 RPC
drop policy if exists "anyone can like questions" on public.questions;

drop policy if exists "anyone can read answers" on public.answers;
create policy "anyone can read answers"
  on public.answers for select
  using (true);

drop policy if exists "anyone can insert answers" on public.answers;
create policy "anyone can insert answers"
  on public.answers for insert
  with check (true);

-- 6. RPC：原子地寫去重 row + bump likes
-- SECURITY DEFINER → 以 owner (postgres) 身份執行，能寫 question_likes（anon 無 policy）
-- set search_path 鎖死 → 防 search_path injection（SECURITY DEFINER 必備）
create or replace function public.increment_question_like(
  qid uuid,
  anon text
)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  new_likes integer;
begin
  insert into public.question_likes (question_id, anon_id)
  values (qid, anon)
  on conflict do nothing;

  if found then
    update public.questions
       set likes = likes + 1
     where id = qid
    returning likes into new_likes;
  else
    select likes into new_likes
      from public.questions
     where id = qid;
  end if;

  return new_likes;
end;
$$;

revoke all on function public.increment_question_like(uuid, text) from public;
grant execute on function public.increment_question_like(uuid, text) to anon, authenticated;

comment on function public.increment_question_like(uuid, text) is
  'Atomically insert dedup row + increment questions.likes. Anon-callable via supabase.rpc().';

-- 7. seed：教學情境示範資料
do $$
declare
  q1_id uuid;
  q2_id uuid;
  q3_id uuid;
  q4_id uuid;
  q5_id uuid;
  q6_id uuid;
begin
  insert into public.questions (content, likes)
  select '歡迎來到 ClassWall！按下「我也想問 +1」試試看 🎉', 2
  where not exists (
    select 1 from public.questions
    where content = '歡迎來到 ClassWall！按下「我也想問 +1」試試看 🎉'
  );

  insert into public.questions (content, likes)
  select '怎樣才能快速上手 React hooks？', 5
  where not exists (
    select 1 from public.questions
    where content = '怎樣才能快速上手 React hooks？'
  );

  insert into public.questions (content, likes)
  select '為什麼我的 useEffect 會無限迴圈？', 8
  where not exists (
    select 1 from public.questions
    where content = '為什麼我的 useEffect 會無限迴圈？'
  );

  insert into public.questions (content, likes)
  select 'Next.js 16 的 Server Component 跟前一個版本差在哪？', 3
  where not exists (
    select 1 from public.questions
    where content = 'Next.js 16 的 Server Component 跟前一個版本差在哪？'
  );

  insert into public.questions (content, likes)
  select 'Supabase RLS 設定好複雜，有沒有簡單的教學？', 12
  where not exists (
    select 1 from public.questions
    where content = 'Supabase RLS 設定好複雜，有沒有簡單的教學？'
  );

  insert into public.questions (content, likes)
  select '如何在 TypeScript 中正確使用泛型？', 6
  where not exists (
    select 1 from public.questions
    where content = '如何在 TypeScript 中正確使用泛型？'
  );

  select id into q1_id
  from public.questions
  where content = '歡迎來到 ClassWall！按下「我也想問 +1」試試看 🎉';

  select id into q2_id
  from public.questions
  where content = '怎樣才能快速上手 React hooks？';

  select id into q3_id
  from public.questions
  where content = '為什麼我的 useEffect 會無限迴圈？';

  select id into q4_id
  from public.questions
  where content = 'Next.js 16 的 Server Component 跟前一個版本差在哪？';

  select id into q5_id
  from public.questions
  where content = 'Supabase RLS 設定好複雜，有沒有簡單的教學？';

  select id into q6_id
  from public.questions
  where content = '如何在 TypeScript 中正確使用泛型？';

  -- 問題 1 的答案
  insert into public.answers (question_id, content)
  select q1_id, '太棒了！ClassWall 是一個匿名問答系統，你可以自由提出問題和回答！'
  where q1_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q1_id
        and content = '太棒了！ClassWall 是一個匿名問答系統，你可以自由提出問題和回答！'
    );

  -- 問題 2 的答案
  insert into public.answers (question_id, content)
  select q2_id, '從 useState 和 useEffect 開始，多寫幾個小練習就能習慣了。建議先掌握依賴陣列的概念。'
  where q2_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q2_id
        and content = '從 useState 和 useEffect 開始，多寫幾個小練習就能習慣了。建議先掌握依賴陣列的概念。'
    );

  insert into public.answers (question_id, content)
  select q2_id, '官方文件的範例很實用，可以先從 Todo list 開始練習。'
  where q2_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q2_id
        and content = '官方文件的範例很實用，可以先從 Todo list 開始練習。'
    );

  -- 問題 3 的答案
  insert into public.answers (question_id, content)
  select q3_id, '檢查一下 useEffect 的依賴陣列有沒有設定。如果是空陣列 []，只會執行一次。'
  where q3_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q3_id
        and content = '檢查一下 useEffect 的依賴陣列有沒有設定。如果是空陣列 []，只會執行一次。'
    );

  insert into public.answers (question_id, content)
  select q3_id, '常見原因：忘記加依賴陣列，或是陣列裡加了每次 render 都會改變的物件/函式。'
  where q3_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q3_id
        and content = '常見原因：忘記加依賴陣列，或是陣列裡加了每次 render 都會改變的物件/函式。'
    );

  insert into public.answers (question_id, content)
  select q3_id, '記得在 useEffect 最後加上 cleanup function，特別是訂閱 channel 時一定要 removeChannel！'
  where q3_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q3_id
        and content = '記得在 useEffect 最後加上 cleanup function，特別是訂閱 channel 時一定要 removeChannel！'
    );

  -- 問題 4 的答案
  insert into public.answers (question_id, content)
  select q4_id, 'Server Component 成為預設了，只有需要 hooks 的才寫 "use client"。效能會好很多。'
  where q4_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q4_id
        and content = 'Server Component 成為預設了，只有需要 hooks 的才寫 "use client"。效能會好很多。'
    );

  insert into public.answers (question_id, content)
  select q4_id, '頭部不加 "use client"，Supabase query 也可以在 server 端做，再傳資料給 client。'
  where q4_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q4_id
        and content = '頭部不加 "use client"，Supabase query 也可以在 server 端做，再傳資料給 client。'
    );

  -- 問題 5 的答案
  insert into public.answers (question_id, content)
  select q5_id, 'RLS 的核心就三種：select、insert、update 的 policy。定好誰能看、誰能改，就穩了。'
  where q5_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q5_id
        and content = 'RLS 的核心就三種：select、insert、update 的 policy。定好誰能看、誰能改，就穩了。'
    );

  insert into public.answers (question_id, content)
  select q5_id, '建議用 SECURITY DEFINER 函式包 RPC，讓敏感操作在 server 端做，anon 無法直接改。'
  where q5_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q5_id
        and content = '建議用 SECURITY DEFINER 函式包 RPC，讓敏感操作在 server 端做，anon 無法直接改。'
    );

  -- 問題 6 的答案
  insert into public.answers (question_id, content)
  select q6_id, '泛型用 <T> 表示，可以讓函式接受任何型別。例如 function getFirst<T>(arr: T[]): T { ... }'
  where q6_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q6_id
        and content = '泛型用 <T> 表示，可以讓函式接受任何型別。例如 function getFirst<T>(arr: T[]): T { ... }'
    );

  insert into public.answers (question_id, content)
  select q6_id, '最常用在陣列、Promise、API response 的型別抽象，可以寫一份邏輯支援多種型別。'
  where q6_id is not null
    and not exists (
      select 1 from public.answers
      where question_id = q6_id
        and content = '最常用在陣列、Promise、API response 的型別抽象，可以寫一份邏輯支援多種型別。'
    );
end $$;

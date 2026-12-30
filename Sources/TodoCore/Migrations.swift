enum Migrations {
    static let all: [[String]] = [
        [
            """
            create table todos (
              id uuid primary key,
              source text not null check (source in ('mine', 'slack', 'linear')),
              title text not null check (length(title) > 0),
              status text not null default 'open'
                check (status in ('open', 'done', 'removed', 'snoozed')),
              snoozed_until timestamptz,
              created_at timestamptz not null default now(),
              closed_at timestamptz,
              check ((status = 'snoozed') = (snoozed_until is not null)),
              check ((status in ('done', 'removed')) = (closed_at is not null))
            )
            """,
            "create index todos_by_status on todos (status, created_at)",
            """
            create table pending_actions (
              todo_id uuid primary key references todos (id) on delete cascade,
              previous_status text not null,
              previous_snoozed_until timestamptz,
              previous_closed_at timestamptz,
              expires_at timestamptz not null
            )
            """,
        ],
        [
            "alter table todos add column planned boolean not null default false",
            """
            create table linear_issues (
              todo_id uuid primary key references todos (id) on delete cascade,
              issue_id text not null unique,
              identifier text not null,
              url text not null,
              team_id text not null,
              state_id text not null,
              state_name text not null,
              state_type text not null,
              priority integer not null
            )
            """,
            """
            create table source_health (
              source text primary key,
              last_success timestamptz,
              failing_since timestamptz,
              problem text
            )
            """,
        ],
        [
            """
            alter table linear_issues
              add column in_scope boolean not null default true,
              add column has_cycle boolean not null default false,
              add column assigned_to_me boolean not null default true,
              add column assignee_name text
            """,
            "alter table todos drop constraint todos_source_check",
            """
            alter table todos add constraint todos_source_check
              check (source in ('mine', 'slack', 'linear', 'meeting'))
            """,
            """
            create table meetings (
              todo_id uuid primary key references todos (id) on delete cascade,
              event_key text not null unique,
              starts_at timestamptz not null,
              ends_at timestamptz not null,
              join_url text,
              answered boolean not null,
              check (ends_at >= starts_at)
            )
            """,
            "create table hidden_calendars (calendar_id text primary key)",
        ],
        [
            """
            alter table linear_issues
              add column reopen_state_id text,
              add column settled_at timestamptz,
              add column problem text
            """,
            """
            create table linear_changes (
              todo_id uuid primary key references linear_issues (todo_id) on delete cascade,
              token uuid not null default gen_random_uuid(),
              goal text not null check (goal in ('done', 'open')),
              base_state_id text not null,
              base_state_type text not null,
              send_after timestamptz not null,
              attempts integer not null default 0,
              sent_state_id text,
              sent_at timestamptz
            )
            """,
            """
            create function queue_linear_change(
              todo uuid, was text, becomes text, send_at timestamptz, cancel_only boolean
            ) returns boolean language plpgsql as $$
            declare
              wanted text := case when becomes = 'done' then 'done' else 'open' end;
            begin
              update linear_issues set problem = null where todo_id = todo and problem is not null;
              if (was = 'done') = (becomes = 'done') then
                return false;
              end if;
              delete from linear_changes
              where todo_id = todo and goal <> wanted and (cancel_only or sent_state_id is null);
              if found or cancel_only then
                return false;
              end if;
              insert into linear_changes (todo_id, goal, base_state_id, base_state_type, send_after)
              select todo_id, wanted, state_id, state_type, send_at
              from linear_issues where todo_id = todo and assigned_to_me
              on conflict (todo_id) do update
              set token = excluded.token, goal = excluded.goal,
                  base_state_id = excluded.base_state_id, base_state_type = excluded.base_state_type,
                  send_after = excluded.send_after, attempts = 0, sent_at = null;
              return found;
            end
            $$
            """,
        ],
        [
            """
            create table slack_items (
              todo_id uuid primary key references todos (id) on delete cascade,
              channel text,
              ts text,
              todo_ref text unique,
              author text,
              place text,
              permalink text,
              in_scope boolean not null default true,
              is_missing boolean not null default false,
              settled_at timestamptz,
              problem text,
              unique (channel, ts),
              check ((channel is null) = (ts is null))
            )
            """,
            """
            create table slack_marks (
              channel text not null,
              ts text not null,
              emoji text not null,
              active boolean not null,
              changed_at double precision not null,
              needs_todo boolean not null default false,
              is_old boolean not null default false,
              primary key (channel, ts, emoji)
            )
            """,
            """
            create table slack_scans (
              emoji text primary key, first_at timestamptz not null default now())
            """,
            """
            create table slack_names (
              id text primary key, name text not null, fetched_at timestamptz not null default now())
            """,
            """
            create table slack_changes (
              todo_id uuid primary key references slack_items (todo_id) on delete cascade,
              token uuid not null default gen_random_uuid(),
              goal text not null check (goal in ('done', 'open')),
              send_after timestamptz not null,
              attempts integer not null default 0,
              is_sent boolean not null default false
            )
            """,
            """
            create function queue_slack_change(
              todo uuid, was text, becomes text, send_at timestamptz, cancel_only boolean
            ) returns boolean language plpgsql as $$
            declare
              wanted text := case when becomes = 'done' then 'done' else 'open' end;
            begin
              update slack_items set problem = null where todo_id = todo and problem is not null;
              if (was = 'done') = (becomes = 'done') then
                return false;
              end if;
              delete from slack_changes
              where todo_id = todo and goal <> wanted and (cancel_only or not is_sent);
              if found or cancel_only then
                return false;
              end if;
              insert into slack_changes (todo_id, goal, send_after)
              select todo_id, wanted, send_at
              from slack_items where todo_id = todo and todo_ref is not null
              on conflict (todo_id) do update
              set token = excluded.token, goal = excluded.goal, send_after = excluded.send_after,
                  attempts = 0;
              return found;
            end
            $$
            """,
        ],
        [
            """
            create table slack_checks (
              channel text not null,
              ts text not null,
              conversation text not null,
              kind text not null check (kind in ('dm', 'group', 'mention', 'thread')),
              state text not null default 'waiting' check (state in (
                'waiting', 'ask', 'skip', 'followup', 'failed', 'gone', 'added', 'yes', 'no', 'missed')),
              is_trial boolean not null,
              found_at timestamptz not null,
              check_after timestamptz,
              checked_at timestamptz,
              attempts integer not null default 0,
              author text,
              place text,
              snippet text,
              title text,
              permalink text,
              due_on date,
              confidence text,
              has_replied boolean not null default false,
              asked_at double precision not null,
              asked_in text[] not null,
              last_error text,
              primary key (channel, ts)
            )
            """,
            "create index slack_checks_waiting on slack_checks (found_at) where state = 'waiting'",
            """
            create table slack_threads (
              channel text not null,
              conversation text not null,
              last_at double precision not null,
              read_to double precision,
              tried_at double precision,
              primary key (channel, conversation)
            )
            """,
            """
            create table slack_mutes (
              channel text not null,
              conversation text not null,
              name text not null,
              primary key (channel, conversation)
            )
            """,
            """
            create table slack_watch (
              id integer primary key default 1 check (id = 1),
              is_on boolean not null default false,
              trial_from double precision,
              trial_loaded_at timestamptz,
              caught_up_to double precision,
              watching_since double precision,
              calls_since timestamptz,
              calls integer not null default 0
            )
            """,
            """
            alter table slack_items
              add column is_ask boolean not null default false,
              add column kind text,
              add column asked_at double precision,
              add column asked_in text[],
              add column conversation text,
              add column due_on date,
              add column has_replied boolean not null default false
            """,
            """
            create view slack_waiting as
            select c.* from slack_checks c
            where c.state = 'waiting'
              and (c.is_trial or exists (select 1 from slack_watch where is_on))
              and not exists (
                select 1 from slack_mutes m
                where m.channel = c.channel and m.conversation in ('', c.conversation))
            """,
            "delete from slack_names",
            "alter table slack_names add column is_bot boolean not null default false",
        ],
    ]
}

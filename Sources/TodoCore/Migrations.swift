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
    ]
}

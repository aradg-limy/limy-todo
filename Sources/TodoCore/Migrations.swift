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
    ]
}

# Jira Board

Shows the Jira tickets you follow in Dash, in your board's columns or by status. Issues are synced
into Dash's local database through the Atlassian integration, which fetches them from Jira. From the widget you can open a ticket to comment on it, move it, ask
Claude about it, or start an agent on it. Claude gets tools to list the cached issues, read
what Atlassian fetched, follow tickets, comment and transition. It is meant for anyone who works from a Jira
board.

| | |
|---|---|
| Plugin id | `jira-board` (folder `JiraBoard`) |
| Version | 1.18.0 |
| Minimum DashKit | 2.4.0 |
| Layer | feature (provides `jira-board`) |
| Requires | `atlassian` |

## Setup

Prerequisite: the Atlassian integration 1.9 or later, connected. Version 1.8 syncs boards but
can't fetch what the issue sheet shows, and older versions can't fetch boards; Jira Board then
says to update it.

Settings › Jira Board:

- **Boards**: follow several boards. **Find a board** searches the boards you can see by name;
  an empty query lists them all. Each result shows its project and type, with a **Follow**
  button. Followed boards are listed with their id and column count, and each can be
  unfollowed. For each board Dash syncs the active sprint (scrum) or its open issues (kanban).
- **Tickets**: follow individual tickets by key (for example `PROJ-123`). This is local to
  Dash: nothing changes in Jira. Claude can follow tickets for you with `jira_follow`.
- **Query**: **Also follow issues matching (JQL)**. Empty by default, so the widget shows only
  the tickets you follow by hand. For example
  `(assignee = currentUser() OR watcher = currentUser()) AND statusCategory != Done` also follows
  your assigned and watched issues.
- **Keep synced**: while Dash runs, the board syncs every 5 minutes by default. The line has an
  on/off switch and an interval, shows the last sync and how many issues it stored, or the
  error, and has **Run now**. It waits while Atlassian isn't installed or connected.

A single board id saved by an earlier version is carried over as the first followed board, and
the old **Refresh every** value becomes the sync interval.

## What it stores

`JiraIssue` (SwiftData, in Dash's local database) caches every issue fetched from Jira that is
on a followed board, matches the follow JQL, or is followed by key. It holds the key, summary,
status (id, name, category), assignee, priority, type, update time, labels and URL. It also
records whether the issue is on a board, followed, pinned (followed by key), and which followed
boards it is on.

Each sync asks Atlassian to fetch each followed board (`jira.board`), the follow JQL and the
tickets followed by key (`jira.search`), reads what it stored, then refreshes these records and
deletes the ones that are no longer on a board or followed. Jira Board makes no Jira request of
its own for the sync; what Atlassian fetched stays readable offline through its readers. The
sync is also a fetcher, `jira.followed`, so `data_fetch` can run it. Board columns are kept in preferences with the followed boards.
`jira_list_issues` and the home suggestions read this cache. `jira_get_issue` and `jira_search`
read what the Atlassian integration fetched (see below); no Dashii tool here calls Jira.

## Widgets

| Kind | Shows | Options |
|---|---|---|
| `jira.board` (Jira Board) | The issues you follow (by key, or through the follow JQL), in a board's columns or one column per status. Other issues of a followed board are synced but not shown. Opening a ticket shows it like Jira's issue view: comment, reply, react, edit or delete your plain-text comments, run a transition, Ask Claude, or Start Agent (when the Agents feature is enabled). Default size: wide. | **Show**: By status (`mode: "followed"`, default) or In board columns (`"board"`). **Board**: which followed board's columns to use (`board`, a board id; the first board when unset); the picker appears when you follow more than one board. **Hide done** (`hideDone`, default off). |

## Issue sheet: development

The issue sheet's **Development** panel shows the ticket's linked pull requests (fetched by
Atlassian's `jira.development`) and,
with the Agents plugin, its worktrees on this Mac: the branch (click to show it in Finder), its pull
request (open, draft, merged or closed) and what it needs (uncommitted files, commits to push or
pull, a rebase).

## Where the tickets come from

With Atlassian 1.10 or later, what a ticket says (summary, status, assignee, priority, type,
labels, last update) comes from Atlassian's own tables (`atlassian.store`, opened read-only from
Atlassian's `exports["database"]` when its schema version matches), and adds what only Atlassian
keeps: story points and sprint (when the copy came from a board), since when it's in its status,
and its parent or epic. Jira Board's own rows only say which tickets it shows: on a followed
board, followed by query or by key. With an older Atlassian, or another schema version, it shows
its own copy, as before. The board redraws when Atlassian stores Jira data.

## Claude tools

| Tool | What it does | Needs approval |
|---|---|---|
| `jira_list_issues` | Lists cached issues, each with the last sync time (`synced_at`). `scope` is `board`, `followed` or `all` (default), with an optional status-name filter. | No |
| `jira_follow` | Follows (default) or unfollows a ticket by key in Dash only. It answers at once; the sync runs in the background. | No |
| `jira_get_issue` | Reader: one issue as the Atlassian integration fetched it (`data_fetch jira.issue`), through its `jira_issue` reader, with `synced_at` and `stale`, or the "fetch first" hint. | No |
| `jira_search` | Reader: a JQL search as fetched (`data_fetch jira.search`, 25 issues by default, up to 200), through `jira_jql_search`. | No |
| `jira_add_comment` | Posts a comment on an issue as you, through Atlassian's `atlassian.issue.comment.add` action. Dash never gives it to Dashii or agents: they propose the action with `action_propose` and you approve it. | Yes |
| `jira_transition_issue` | Moves an issue through the workflow transition whose name matches, for example "In Progress", as you, through `atlassian.issue.transition`. Dash never gives it to Dashii or agents. | Yes |

`jira_get_issue` and `jira_search` need Atlassian 1.7 or later (the version that fetches, then
reads), and the sync needs 1.8; with an older one they say to update it.

The issue sheet, which you open yourself, reads what Atlassian fetched into Dash: the issue in
full (`jira.issue_view`), your account (`jira.myself`, fetched once), the comments' reactions
(`jira.reactions`), the transitions (`jira.transitions`) and the linked pull requests
(`jira.development`). It shows the stored copy at once, offline too, then asks Atlassian to fetch
it again and re-reads it. A move from the sheet or `jira_transition_issue` reads the transitions
the same way, fetched just before the move. Your comments, edits, deletions, reactions and moves
are Atlassian's actions (`atlassian.issue.*`), run by Dash's actions queue as your own clicks:
they run at once, show in Settings › Automation › Actions (and the Actions tab of Jira Board's
page) with what they did, and offer Undo where Jira allows it. Jira Board never writes to Jira
itself; it needs Atlassian 1.9 or later and a Dash with DashKit 2.5.

## Events

| Kind | When |
|---|---|
| `issue.appeared` | A ticket appeared on a followed board or in the followed list. |
| `issue.status_changed` | A cached ticket changed status. Notable for followed tickets, informational otherwise. |

## Home suggestions

Built from the cached followed issues that aren't done, with no Jira calls.

- **Urgent tickets not started** (urgent): followed issues still in the "new" status category
  with priority Highest, Blocker, Critical, High, P0 or P1. Asks Claude which to pick up first
  and how.
- **Continue KEY / N tickets in progress** (normal, or high when more than 3): asks Claude
  where each stands, or what to finish first.
- **Followed tickets changed today** (low): issues updated in the last 24 hours that aren't in
  progress.

## Knowledge graph and activity

- **Knowledge:** each synced ticket becomes `ticket:KEY`, with its type, status, priority, assignee and labels as searchable text. Commits whose subject mentions the key, PRs and meetings that mention it link to it.
- **Activity series:** `jira-board.updated` (tickets by the day they last changed).

## Build & test

From the registry root. You need Xcode, XcodeGen, and a checkout of the [Dash repository](https://github.com/sessaidi/dash) (point `DASH_ROOT` at it; see `scripts/dash-root.sh`).

```sh
TEST=1 scripts/build-plugins.sh JiraBoard   # generate the project, run JiraBoardPluginTests, build, zip
scripts/build-plugins.sh JiraBoard          # build and zip without the tests
```

The script writes `dist/jira-board-<version>.dashplugin.zip` and regenerates `registry.json`. To
try a build in a running Dash, copy
`build/JiraBoard/Build/Products/Release/JiraBoardPlugin.dashplugin` into
`~/Library/Application Support/Dash/Plugins`.

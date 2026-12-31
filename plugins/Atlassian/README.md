# Atlassian

Connects Dash to an Atlassian Cloud site (Jira and Confluence) with one email and API
token. Features such as Jira Board and Agents reach Jira through this integration and never
see the token. Dash fetches Jira issues and Confluence pages into its database when Dashii
needs them, and Dashii reads them there. Install it if your team uses Jira or Confluence Cloud.

| | |
|---|---|
| Plugin id | `atlassian` |
| Version | 1.12.1 |
| Minimum DashKit | 2.9.0 |
| Layer | integration (provides `atlassian`) |
| Requires | nothing |

## Setup

Prerequisite: an Atlassian API token, created at
<https://id.atlassian.com/manage-profile/security/api-tokens>. The same token is used for Jira
and Confluence.

Settings › Atlassian:

- **Site**: your site URL, for example `https://your-team.atlassian.net`. It must be `https`.
- **Email**: the account email.
- **API token**: stored in the Keychain.
- **Check**: calls `/rest/api/3/myself`. The status shows the account's display name.
- **Fetched data is fresh for**: 15 minutes by default. Older data is marked stale and Dashii
  may fetch it again. The section also counts what's stored and can clear it.
- **Keep fetched**: while Dash runs, it fetches on a schedule. Each line has an on/off switch
  and an interval, shows when it last ran and what it stored, and has **Run now**. The lines
  are your open issues (`jira.my_issues`, every 10 minutes, on), Jira projects and Confluence
  spaces (daily, off). The schedule waits while the site isn't set up, and for a minute after
  Atlassian answers 429.

Sites and emails saved by earlier Dash builds under the old `jira.*` keys are picked up, and so
is the old Keychain token.

## Fetch, then read

Dashii and agents never call Jira or Confluence. They read what Dash has stored. When it's
missing or stale, they ask the integration to fetch it with `data_fetch`, then read it again.
Each fetcher calls the site (up to three tries on a dropped connection, a timeout or a server
error; the last ETag sent; a pause for a minute after a 429) and stores a compact, sanitized answer (at most 200 KB) in
Dash's database, per site and per input, then returns a receipt:
`{stored, unchanged, keys, synced_at, read_with}`.
Each reader has the old tool's name and input. It returns the stored answer with `synced_at`,
`stale` and `refresh` (the `data_fetch` call that refreshes it). If nothing is stored yet, it
returns `{"fetched": false, "hint", "refresh"}`. Search answers are kept for a day; pages,
issues and lists are kept until you clear them.

| Fetcher (`data_fetch`) | Reader (Dashii tool) | What |
|---|---|---|
| `confluence.search` | `confluence_search` | Pages matching some words (CQL `siteSearch`), optionally in one space: id, title, space, excerpt, URL |
| `confluence.page` | `confluence_get_page` | A page (or blog post) by id: title, space, version, who last changed it, labels, breadcrumb, the body as Markdown (cut at 60,000 characters). The space's name, the breadcrumb or the author is null when it can't be read |
| `confluence.children` | `confluence_page_children` | A page's child pages, up to 250 (`more` says when there are others) |
| `confluence.attachments` | `confluence_page_attachments` | A page's attachments (metadata only), up to 250 (`more` says when there are others) |
| `confluence.spaces` | `confluence_spaces` | Spaces, up to 250 (`more` says when there are others) |
| `jira.my_issues` | `jira_myself_issues` | Up to 50 open issues assigned to you, most recently updated first |
| `jira.search` | `jira_jql_search` | Issues matching a JQL query (25 by default, up to 200; it pages until it has them) |
| `jira.issue` | `jira_issue` | An issue by key: fields, description as text, links, subtasks, latest comments, parent (with its type), and since when it's in its status category |
| `jira.issue_view` | `jira_issue_view` | An issue by key as an issue view shows it: every field the site uses, in Jira's own shape, with the names of its custom fields; the description and the newest 100 comments in Atlassian Document Format; plus story points and sprint (found by field name, with the sprint's dates and goal), since when it's in its status category, and its parent with its type. People are kept as display name and account id (no emails or avatars). A very large issue drops its oldest comments, then its description's formatting, then its other custom fields, and says so in `trimmed` |
| `jira.transitions` | `jira_issue_transitions` | The workflow moves an issue has now: id, name, and the status each leads to |
| `jira.myself` | `jira_myself` | Your account id and display name (no email) |
| `jira.reactions` | `jira_comment_reactions` | The emoji reactions on some comments (up to 100 comment ids): emoji, count, and whether you reacted. Jira's reactions service isn't part of its documented API, so this fetch can fail on some sites |
| `jira.comments` | `jira_issue_comments` | An issue's comments, newest first |
| `jira.changelog` | `jira_issue_changelog` | An issue's field changes, newest first |
| `jira.projects` | `jira_projects` | Projects with their lead |
| `jira.boards` | `jira_boards` | Boards you can see, optionally by name: id, name, type, project |
| `jira.board` | `jira_board` | A board by id: its columns (with their status ids), active sprints (name, start and end dates, goal), and their issues; for a kanban board, the open issues and those resolved in the last two weeks. Each issue has its story points (the board's estimate field), its sprint id, its parent with its type, and since when it's in its status category |
| `jira.development` | `jira_issue_development` | The pull requests linked to an issue (by issue id): how many, their overall state, and each one's id, title, link, status, branch, target branch, repository, author and last update (from each code host the panel lists) |
| `confluence.pages` | knowledge search (kind `doc`), `from confluence_docs` | Pages that mention some words (a repository, a service), kept for the knowledge graph and linked to the repository. Dash asks for the pages about each of your repositories. |

`atlassian_cached` searches everything stored by text (pages, issues, searches, boards,
lists), without going online. DashQL datasets: `confluence` (pages, else search hits), `confluence_docs`
and `jira_cache` (issues, else search hits), each row with `synced_at` and `stale`.

Confluence is read through its v2 API, except searches, which v2 doesn't have. Atlassian is
removing the older page addresses, so versions before 1.12.2 can fail with error 410.

Nothing here writes to Jira or Confluence, and no tool needs approval.

## Tables

Atlassian keeps typed tables of the Jira data its fetchers stored, in a database of its own that Dash
manages (Settings shows it in the extension's Storage tab). They mirror
the fetch cache and are rebuilt from it when the database is made again.

| Table | Filled by | One row per |
|---|---|---|
| `AtlassianIssue` | `jira.my_issues`, `jira.search`, `jira.board` (its issues), `jira.issue` | Issue key, the newest copy (points and sprint when that copy came from a board) |
| `AtlassianBoard` | `jira.board` | Board: name, columns and their status ids, estimate field |
| `AtlassianSprint` | `jira.board` (its active sprints) | Sprint: board, name, state, start, end, goal |
| `AtlassianComment` | `jira.comments` | Comment: issue key, id, author and account id, date, text |

DashQL reads them as `jira_issues`, `jira_boards`, `jira_sprints` and `jira_comments` (each row
with `synced_at` and `stale`). A feature reads them directly: compile `Schema/AtlassianSchema.swift`
into it and call `host.reading("atlassian", "mirror", models: AtlassianSchema.models, versions:)`,
which gives nil at a schema version you didn't name.

## Actions

Everything Dash changes in Jira is one of Atlassian's actions, run by Dash's actions queue
(DashKit 2.5). Features `perform` them when you click (Jira Board's board and issue sheet);
Dashii, agents and Flows only `propose` them, and a proposal waits in Settings › Automation ›
Actions until you approve it. Each one reads what it changes first where that's cheap, so the
queue can offer Undo.

| Action | What it does | Undo |
|---|---|---|
| `atlassian.issue.transition` | Moves an issue by transition or target status name | Back to the previous status |
| `atlassian.issue.assign` | Assigns (account id) or unassigns | The previous assignee |
| `atlassian.issue.comment.add` | Posts a comment (text, or an ADF document for replies) | Deletes it |
| `atlassian.issue.comment.edit` | Replaces one of your comments | The previous text |
| `atlassian.issue.comment.delete` | Deletes one of your comments | Posts it again |
| `atlassian.issue.comment.react` / `.unreact` | Adds or removes your emoji reaction | The opposite |
| `atlassian.issue.priority.set` | Sets the priority by name | The previous priority |
| `atlassian.issue.label.add` / `.remove` | Adds or removes a label | The opposite |
| `atlassian.issue.field.update` | Summary, description, due date, other fields by id | The previous values |
| `atlassian.issue.link.add` / `.remove` | Links or unlinks two issues by link type | The opposite |
| `atlassian.issue.watch` / `.unwatch` | Watches the issue in Jira, or stops | The opposite |
| `atlassian.issue.sprint.move` | Moves to a sprint, or the backlog | The previous sprint |
| `atlassian.worklog.add` | Logs time ("1h 30m") | Deletes the entry |
| `atlassian.worklog.delete` | Deletes a time entry | None |

Writes that are safe to repeat (a status, a label) are retried on passing errors. A comment or a
worklog is not retried after an error that may mean it went through (a timeout, 500, 504): the
queue says to check first.

## For feature authors

The connection points at the site and sends `Authorization: Basic base64(email:token)` and
`Accept: application/json`. Exports: `site`, `email`, `accountName`. A feature that shows Jira data
reads Atlassian's tables (see Tables); one that reads Jira for Dashii reads through these readers (Jira Board's `jira_get_issue` and `jira_search` do)
rather than calling the site from a tool. A feature that syncs Jira calls the fetchers with
`host.fetch`, then reads their answer: Jira Board syncs its boards and followed tickets through
`jira.board`, `jira.search` and `jira.development`, and its issue sheet reads `jira.issue_view`,
`jira.transitions`, `jira.myself` and `jira.reactions`. `jira.issue_view` keeps Jira's shape
(`id`, `key`, `fields`, `names`), so a view that parsed the live answer parses the stored one;
its `comments` are the newest first.

Records stored by Atlassian 1.7 and earlier are dropped when it starts: they were a cache, and
the next fetch stores them again.

## Build & test

From the registry root. You need Xcode, XcodeGen, and a checkout of the [Dash repository](https://github.com/sessaidi/dash) (point `DASH_ROOT` at it; see `scripts/dash-root.sh`).

```sh
TEST=1 scripts/build-plugins.sh Atlassian   # generate the project, run AtlassianPluginTests, build, zip
scripts/build-plugins.sh Atlassian          # build and zip without the tests
```

The script writes `dist/atlassian-1.12.1.dashplugin.zip` and regenerates `registry.json`. To
try a build in a running Dash, copy
`build/Atlassian/Build/Products/Release/AtlassianPlugin.dashplugin` into
`~/Library/Application Support/Dash/Plugins`.

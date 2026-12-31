# SRE

A senior on-call SRE inside Dash. You don't talk to it directly: ask Dashii ("is prod OK?",
"why is api throwing 5xx?") and Dashii hands the question to the **On-call SRE** agent, which
answers with evidence.

- **Investigates with evidence** from the plugins you have on: Datadog monitors, events and
  logs; Kubernetes pods, events and logs; Google Cloud Logging; recent releases.
- **Reads what Dash fetched, never the services.** It uses the other plugins' datasets and
  readers (`k8s_events`, `k8s_logs`, `datadog_events`, `datadog_logs_search`…), never a tool
  that calls a service or changes something. When a source isn't in Dash yet or is stale,
  `sre_investigate` and `sre_logs` say so and return a `refresh` (the `data_fetch` call that
  brings it); the agent fetches and asks again. Until Google Cloud moves to fetch-then-read,
  `sre_logs source=gcp` still goes through its live logs tool.
- **Hands narrow jobs to smaller models** (Dashii functions): log patterns, ranking likely
  causes, severity. The lead model reads conclusions, not raw logs.
- **Wakes up on its own** when a monitor alerts or a pod crash-loops (hook presets in
  Settings › Automation › Hooks), and skips runs while everything is healthy.
- **Says "All clear" only when it's true:** every source you set up answered recently (in
  the last ten minutes, longer on a slower schedule) and nothing is wrong. When one didn't, the widget says
  "Can't tell" and why, and `sre_status` lists it in `not_checked`. A source you never set up
  is named as not watched. Datadog 1.10.2 and Kubernetes 1.18.2 say when they last answered;
  older versions are judged by their connection alone.
- **Read-only.** It proposes mitigations (roll back, scale, restart) and who should act; it
  never changes anything. An incident note is written only when you ask, after you approve.

Also: the **SRE Status** widget (is prod OK, what needs attention, the SRE's latest finding;
hover a monitor or pod for **Explain this** or **Ask the SRE to investigate** that item alone,
right-click a finding for more on it),
`from signals` in DashQL, `sre status | investigate | logs | note` statements, and the
`sre.severity` function (S1–S4, page or not) for other plugins and agents.

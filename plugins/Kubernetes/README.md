# Kubernetes

Reads your kubeconfig in-process and gives Dash features read-only access to one cluster context
at a time. Its fetchers store what the cluster answers in Dash, and Dashii reads it from there. No
`kubectl` and no credential plugins run. The bundle holds two extensions:

- the **Kubernetes** integration: the cluster connection, its fetchers and Dashii's readers;
- the **Pods** feature: a widget of the pods in your namespace, refreshed every 30 seconds,
  with an alert when a pod starts crash-looping.

| | |
|---|---|
| Plugin id | `kubernetes` |
| Version | 1.18.1 |
| Minimum DashKit | 2.9.0 |
| Layer | integration `kubernetes` + feature `kubernetes-pods` (requires `kubernetes`) |
| Requires | nothing |
| Optional | `gcp` (Google Cloud), for contexts that use `gke-gcloud-auth-plugin` |

## Setup

Prerequisite: a kubeconfig. Dash reads the first file in `$KUBECONFIG`, else `~/.kube/config`.
These authentication methods work:

- bearer tokens
- token files
- basic auth
- client certificates (RSA or ECDSA)
- `gke-gcloud-auth-plugin` contexts, which get their token from the Google Cloud integration
  (install and connect it)

Other exec plugins, such as the aws plugin or kubelogin, are not supported. TLS trusts the
cluster CA from the kubeconfig, or the system roots when there is none. If a context sets
`insecure-skip-tls-verify`, Settings shows a warning.

Settings › Kubernetes:

- **kubeconfig**: the file in use (read-only).
- **Context**: defaults to the kubeconfig's `current-context`. You can pick any other context.
- **Namespace**: overrides the context's namespace. Empty uses the context's namespace, else
  `default`.
- **Server**, **Authentication**, **Trust**: what Dash resolved for the context.
- **Reload kubeconfig** re-reads the file. **Check** calls `GET /version`.
- **Sign In to Google…**: shown when the context uses Google Cloud's token and Google wants a new
  sign-in. Google Cloud (1.11.0 or later, turned on) opens your browser; the schedule waits until it's done.
- **Keep fetched**: while Dash runs, it fetches on a schedule. Each line has an on/off switch
  and an interval, shows when it last ran and what it stored, and has **Run now**. The lines
  are the pods of the namespace (`k8s.pods`, every 5 minutes, on), its warning events (every
  15 minutes, off) and the namespaces (hourly, off). The schedule waits while the context
  can't be used or the cluster rejects the credentials.

## Widgets

| Kind | Shows | Options |
|---|---|---|
| `kubernetes.pods` (Pods) | The pods of the configured namespace, with ready containers, node, kubectl-style status and a restart count. Default size: medium. | **Only pods with problems** (`problemsOnly`, default off) hides pods that are running and ready, or completed. |

## Fetch, then read

Dashii and agents never call the cluster. They read what Dash has stored. When it's missing or
stale, they ask the integration to fetch it with `data_fetch`, then read it again. Each fetcher
calls the current context through Ingestor's client (up to three tries on a dropped connection, a
timeout or a server error; a pause for a minute after a 429) and stores a sanitized answer (at most 200 KB) in Dash's database, per
context, then returns a receipt: `{stored, unchanged, keys, synced_at, read_with}`. Each reader has
the old tool's name and input. It returns the stored answer with `synced_at`, `stale` and
`refresh` (the `data_fetch` call that refreshes it). If nothing is stored yet, it returns
`{"fetched": false, "hint", "refresh"}`. Without a namespace, the one from Settings is used (and
stored with the answer). Answers to queries are kept for a day.

| Fetcher (`data_fetch`) | Reader (Dashii tool) | What | Fresh for |
|---|---|---|---|
| `k8s.pods` | `k8s_list_pods` | Pods with phase, kubectl-style status, ready containers, restarts and node; `all` for every namespace; label and field selectors; at most 500 | 1 min |
| `k8s.namespaces` | `k8s_namespaces` | Namespaces with status and labels | 1 hour |
| `k8s.list` | `k8s_list` | Objects of a kind (kubectl get), a compact line each; Secrets show keys only | 5 min |
| `k8s.describe` | `k8s_describe` | One object with its events; Secret values removed | 5 min |
| `k8s.logs` | `k8s_logs` | A pod's logs: container, previous run, last lines or seconds | 2 min |
| `k8s.events` | `k8s_events` | Events, newest first; warnings only by default | 2 min |
| `k8s.top_pods` | `k8s_top_pods` | CPU and memory per container (needs metrics-server) | 1 min |
| `k8s.rollout_status` | `k8s_rollout_status` | Whether a deployment's rollout finished | 1 min |
| `k8s.api` | `k8s_api_read` | Any API path, GET only: refuses `exec`, `attach`, `portforward`, `proxy`, watches, `follow` and Secrets; text cut at 100,000 characters | 5 min |

`k8s_contexts` reads the kubeconfig (no request). DashQL datasets: `k8s_pods` and `k8s_namespaces`
(from the tables below), `k8s_events` and `k8s_objects` (every stored answer), each row with
`context`, `synced_at` and `stale`; `pods` is the Pods feature's.

## Tables

Kubernetes keeps typed tables of what its fetchers stored, in a database of its own that Dash
manages (Settings shows it in the extension's Storage tab), per context. They mirror the
stored answers and are rebuilt from them when the database is made again.

| Table | Filled by | One row per |
|---|---|---|
| `KubernetesPodRow` | `k8s.pods` | Pod: namespace, phase, kubectl status, ready, restarts, node |
| `KubernetesEventRow` | `k8s.events` | Event: namespace, object, type, reason, message, count, last seen |
| `KubernetesNamespaceRow` | `k8s.namespaces` | Namespace and its status |

## Actions

What changes a cluster is one of its actions, run by Dash's actions queue (DashKit 2.5) and listed
in Settings › Automation › Actions. `k8s_rollout_restart` and `k8s_scale` (you approve each call;
Dashii and agents never get them) and the pod sheet's **Delete** `perform` them; Dashii, agents
and Flows can only propose them, and a proposal waits for your approval.

Each takes a `context` and a `namespace`; without them, the ones in use when it's asked for are
written into the action. The approval card names them, and the run and Undo go there even if you've
switched to another cluster since.

| Action | What it does | Undo |
|---|---|---|
| `kubernetes.deployment.restart` | Restarts a deployment's pods (kubectl rollout restart) | None |
| `kubernetes.deployment.scale` | Sets a deployment's replicas, 0 to 50 | The previous count |
| `kubernetes.pod.delete` | Deletes a pod | None |

## Events

| Kind | When |
|---|---|
| `pod.crashloop` | A pod in the watched namespace entered CrashLoopBackOff. Each episode is reported once. |

## For feature authors

The connection points at the current context's server and uses a `session` that trusts its CA.
Auth comes from headers or `sign`. Exports: `contexts`, `currentContext`, `namespace`, `server`, and with Pods on `watch`: `set_up`, `current` (the pods of the context in use and of each widget on screen were read recently), `synced_at` and `error`. The `pods` dataset has `synced_at` and `stale` on each row.

## Build & test

From the registry root. You need Xcode, XcodeGen, and a checkout of the [Dash repository](https://github.com/sessaidi/dash) (point `DASH_ROOT` at it; see `scripts/dash-root.sh`).

```sh
TEST=1 scripts/build-plugins.sh Kubernetes   # generate the project, run KubernetesPluginTests, build, zip
scripts/build-plugins.sh Kubernetes          # build and zip without the tests
```

The script writes `dist/kubernetes-1.18.1.dashplugin.zip` and regenerates `registry.json`. To
try a build in a running Dash, copy
`build/Kubernetes/Build/Products/Release/KubernetesPlugin.dashplugin` into
`~/Library/Application Support/Dash/Plugins`.

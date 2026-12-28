import DashKit
import DashKitUI
import Ingestor
import SwiftUI

/// The Kubernetes pane in Settings/Extensions: kubeconfig, context, namespace and status.
struct KubernetesSettings: View {
    @Bindable var kubernetes: KubernetesIntegration

    var body: some View {
        Form {
            Section {
                LabeledContent("kubeconfig") {
                    Text(kubernetes.configURL.path).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                }
                if !kubernetes.contextNames.isEmpty {
                    Picker("Context", selection: $kubernetes.selectedContext) {
                        Text("current-context" + (kubernetes.config?.currentContext.map { " (\($0))" } ?? "")).tag("")
                        ForEach(kubernetes.contextNames, id: \.self) { Text($0).tag($0) }
                    }
                }
                TextField("Namespace", text: $kubernetes.namespaceSetting, prompt: Text(kubernetes.resolved?.namespace ?? "default"))
                if let resolved = kubernetes.resolved {
                    LabeledContent("Server") { Text(resolved.server.absoluteString).textSelection(.enabled) }
                    LabeledContent("Authentication", value: resolved.auth.isSupported ? authLabel(resolved) : "Unsupported")
                    LabeledContent("Trust", value: resolved.insecure ? "Not verified" : resolved.certificateAuthorities.isEmpty ? "System roots" : "Cluster CA")
                    if resolved.insecure {
                        Label("TLS verification is off for this cluster (insecure-skip-tls-verify). Anyone on the network path can impersonate it and read your credentials.",
                              systemImage: "exclamationmark.shield.fill")
                            .foregroundStyle(Tone.warning.color)
                    }
                    if kubernetes.needsGoogle, !kubernetes.googleAvailable {
                        Label("This context uses gke-gcloud-auth-plugin. Connect the Google Cloud integration and Dash will use its token instead.",
                              systemImage: "cloud")
                            .foregroundStyle(Tone.warning.color)
                    }
                }
                HStack {
                    ConnectionStatusLabel(kubernetes.connectionState)
                    Spacer()
                    Button("Reload kubeconfig") { kubernetes.reload(); Task { await kubernetes.verify() } }
                    AsyncButton("Check") { await kubernetes.verify() }
                }
                if kubernetes.googleIsTurnedOff, case .failed = kubernetes.connectionState {
                    Text("Google Cloud is turned off. Turn it on to sign in to Google from here.").font(.callout).foregroundStyle(.secondary)
                }
                if let signIn = kubernetes.googleSignIn, kubernetes.googleSignInNeeded || signIn["running"]?.bool == true { googleSignInRow(signIn) }
            } header: {
                Text("Cluster")
            } footer: {
                Text("Dash reads $KUBECONFIG (first file) or ~/.kube/config itself, and runs no kubectl or credential plugin. Supported: tokens, token files, basic auth, client certificates (RSA/ECDSA), and gke-gcloud-auth-plugin through Google Cloud. Other exec plugins (aws, kubelogin…) aren't.")
            }
            IngestScheduleSection(kubernetes.schedule, footer: "While Dash runs, it fetches these from the cluster on their cycle, so widgets, Dashii and agents find them stored. "
                                  + "Anything else is fetched when something needs it.")
        }
        .formStyle(.grouped)
    }

    private func googleSignInRow(_ signIn: JSONValue) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if signIn["running"]?.bool == true {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in your browser.")
                    Spacer()
                } else {
                    Text("This cluster uses your Google sign-in. Opens your browser.").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Sign In to Google…") { kubernetes.signInToGoogle() }.buttonStyle(.borderedProminent)
                }
            }
            if let error = signIn["error"]?.string {
                Text(error).font(.callout).foregroundStyle(Tone.danger.color).textSelection(.enabled)
            }
        }
    }

    private func authLabel(_ resolved: ResolvedContext) -> String {
        let base = resolved.auth.summary
        return resolved.clientCertificate != nil ? (resolved.auth == .none ? "client certificate" : "client certificate + \(base)") : base
    }
}

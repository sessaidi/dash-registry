import DashKit
import DashKitUI
import Ingestor
import SwiftUI
import UniformTypeIdentifiers

struct GCPSettings: View {
    @Bindable var gcp: GCPIntegration
    @State private var choosing = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Credentials", value: gcp.credentialsPath.isEmpty ? "Application Default Credentials" : gcp.credentialsFile.lastPathComponent)
                HStack {
                    ConnectionStatusLabel(gcp.connectionState)
                    Spacer()
                    Button("Service Account Key…") { choosing = true }
                    if !gcp.credentialsPath.isEmpty { Button("Use Default") { gcp.credentialsPath = "" } }
                    AsyncButton("Check") {
                        gcp.reload()
                        await gcp.verify()
                    }
                }
                if gcp.signInNeeded || gcp.signIn.isRunning { signInRow }
            } header: {
                Text("Account")
            } footer: {
                Text("Default: the file written once by `gcloud auth application-default login` (\(GoogleCredentials.defaultPath.path)). Dash refreshes tokens itself over HTTPS. The only program it runs is gcloud, to sign in, when you click Sign In to Google.")
            }
            Section {
                TextEditor(text: $gcp.projectsText).font(.body.monospaced()).frame(height: 60)
            } header: {
                Text("Watched projects")
            } footer: {
                Text("Project ids, one per line. The schedule below keeps their builds, errors and services fetched.")
            }
            IngestScheduleSection(gcp.schedule, footer: "While Dash runs, it fetches these from Google Cloud on their cycle, so widgets, Dashii and agents find them stored. "
                                  + "Anything else is fetched when something needs it. A used-up rate limit pauses fetching until it resets.")
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result { gcp.credentialsPath = url.path }
        }
    }

    private var signInRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if gcp.signIn.isRunning {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in your browser.")
                    Spacer()
                    Button("Cancel") { gcp.signIn.cancel() }
                } else {
                    Text("Opens your browser. Runs `\(GoogleSignIn.command)`, which signs gcloud in too.")
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer()
                    Button("Sign In to Google…") { gcp.signInAgain() }.buttonStyle(.borderedProminent)
                }
            }
            if let error = gcp.signIn.error {
                Text(error).font(.callout).foregroundStyle(Tone.danger.color).textSelection(.enabled)
            }
        }
    }
}

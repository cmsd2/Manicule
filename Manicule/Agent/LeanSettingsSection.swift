import SwiftUI

/// Settings › Lean: where the user's own manicule-cloud deployment is, the AWS access key that may call it, and a test
/// that starts it and says whether it answers.
struct LeanSettingsSection: View {
    @AppStorage(LeanSettings.endpointKey) private var endpoint = ""
    @AppStorage(LeanProver.modelKey) private var proverModel = ""
    @AppStorage(LeanProver.priorityKey) private var proverPriority = false
    @State private var testing = false
    @State private var outcome: String?

    var body: some View {
        SettingsSection("Lean", note: "The assistant can check maths in Lean, against Mathlib, on a server you deploy in your own AWS account with manicule-cloud. Give the deployment's EndpointUrl and the access key of an IAM user that holds only its InvokePolicyArn. The key stays in this device's keychain, and the code to check goes only to your server. The server stops when idle, so the first check after a pause takes about 20 seconds. Proofs are worked out by the prover model with your OpenAI API key, checking every step in Lean. Faster Proofs asks OpenAI for priority processing, which answers sooner and costs more per token.") {
            SettingsTextRow(title: "Service Address", prompt: "https://….lambda-url.eu-west-1.on.aws/", text: $endpoint,
                            identifier: "settings.lean.endpoint")
            if !endpoint.trimmingCharacters(in: .whitespaces).isEmpty, LeanSettings.endpoint(endpoint) == nil {
                Text("That isn't a Lambda function URL. It looks like https://<id>.lambda-url.<region>.on.aws/.")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
                    .settingsRow()
            }
            KeyRow(title: "Access Key ID", account: LeanSettings.accessKeyAccount)
            KeyRow(title: "Secret Access Key", account: LeanSettings.secretKeyAccount)
            KeyRow(title: "Session Token (Only for Temporary Keys)", account: LeanSettings.sessionTokenAccount)
            SettingsTextRow(title: "Prover Model", prompt: LeanProver.defaultModel, text: $proverModel, identifier: "settings.lean.prover.model")
            Toggle("Faster Proofs (Priority Processing)", isOn: $proverPriority)
                .accessibilityIdentifier("settings.lean.prover.priority")
                .settingsRow()
            HStack(spacing: Space.x3) {
                Text(outcome ?? String(localized: "Starts the server if it is stopped."))
                    .foregroundStyle(outcome == nil ? Color.textSecondary : Color.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("settings.lean.outcome")
                Button(testing ? "Testing…" : "Test") { Task { await test() } }
                    .buttonStyle(.manicule(.secondary, compact: true))
                    .disabled(testing)
                    .accessibilityIdentifier("settings.lean.test")
            }
            .settingsRow()
        }
    }

    private func test() async {
        guard let client = LeanSettings.client() else {
            outcome = LeanError.notConfigured.localizedDescription
            return
        }
        testing = true
        defer { testing = false }
        do {
            outcome = Self.describe(try await client.status(start: true))
        } catch {
            outcome = error.localizedDescription
        }
    }

    static func describe(_ status: LeanStatus) -> String {
        switch status.state {
        case .ready: String(localized: "Lean is ready.")
        case .starting, .stopped: String(localized: "Lean answers and is starting; checks work in about 20 seconds.")
        case .stopping: String(localized: "Lean answers and is stopping after being idle; the next check starts it again.")
        case .installing: String(localized: "Lean answers and is installing Mathlib; that takes about 15 minutes after a deployment.")
        case .failed: status.detail.map { String(localized: "Lean answers but is broken: \($0). The deployment's alerts say more.") }
            ?? String(localized: "Lean answers but is broken. The deployment's alerts say more.")
        case .unknown: String(localized: "Lean answered with a state this version doesn't know.")
        }
    }
}

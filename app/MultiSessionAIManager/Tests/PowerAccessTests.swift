import Foundation
import Testing
@testable import MultiSessionAIManager

/// A Mac gives its CPU's power draw only to root. The app can have an
/// administrator allow that one reading: it asks the host whether an approval
/// would help, and offers it in the power detail where it would.
@Suite @MainActor struct PowerAccessTests {

    private let location = #"MSAM_SOFTWARE={"path":"/Users/casey/.local/libexec/msam-host-software/test/software.py","present":true}"#
    private let command = "sudo /bin/sh -c 'set -e; echo rule'"

    private func answer(_ state: String, command: String? = nil) -> String {
        let value = command.map { "\"\($0)\"" } ?? "null"
        return #"MSAM_SOFTWARE={"power":{"state":"\#(state)","command":\#(value)}}"#
    }

    private func answers(_ lines: [String]) -> [Result<SSHCommandResult, SSHCommandExecutionError>] {
        lines.map { .success(SSHCommandResult(exitStatus: 0, stdout: Data($0.utf8), stderr: Data())) }
    }

    private func makeModel() async -> (PowerAccessModel, FakeSSHTransport) {
        let transport = FakeSSHTransport()
        let keyStore = KeyStore(backing: InMemoryKeychain())
        let keyID = (try? keyStore.generateEd25519(label: "power")) ?? "k"
        let connection = HostConnection(
            host: Host(name: "h", address: "192.0.2.41", username: "casey",
                       keyID: keyID, defaultWorkdir: ""),
            keyStore: keyStore,
            knownHosts: KnownHostsStore(defaults: UserDefaults(suiteName: "msam.power.\(UUID())")!),
            transport: transport
        )
        await connection.connect()
        return (PowerAccessModel(connection: connection), transport)
    }

    @Test func onlyAMissingApprovalWithACommandIsOffered() {
        #expect(PowerAccess(state: "missing", command: command).approvalCommand == command)
        #expect(PowerAccess(state: "missing", command: nil).approvalCommand == nil)
        #expect(PowerAccess(state: "missing", command: "").approvalCommand == nil)
        #expect(PowerAccess(state: "ready", command: nil).approvalCommand == nil)
        // A command is never run for a state that does not ask for one.
        #expect(PowerAccess(state: "ready", command: command).approvalCommand == nil)
        #expect(PowerAccess(state: "unsupported", command: nil).approvalCommand == nil)
    }

    @Test func theHostIsAskedThroughItsHelper() async {
        let (model, transport) = await makeModel()
        transport.structuredCommandResults = answers([location, answer("missing", command: command)])

        #expect(model.approvalCommand == nil, "nothing is offered before the host has answered")
        await model.refresh()

        #expect(model.approvalCommand == command)
        #expect(transport.commandsRun.contains { $0.contains("'power-access'") })
        await model.connection.disconnect()
    }

    @Test func afterTheApprovalNothingIsOfferedAnyMore() async {
        let (model, transport) = await makeModel()
        transport.structuredCommandResults = answers([
            location, answer("missing", command: command),
            location, answer("ready"),
        ])

        await model.refresh()
        #expect(model.approvalCommand == command)
        await model.refresh()

        #expect(model.approvalCommand == nil)
        #expect(model.access?.state == "ready")
        await model.connection.disconnect()
    }

    @Test func anAnswerThatCouldNotBeHadLeavesTheLastOne() async {
        let (model, transport) = await makeModel()
        transport.structuredCommandResults = answers([location, answer("missing", command: command)]) + [
            .success(SSHCommandResult(exitStatus: 0, stdout: Data(location.utf8), stderr: Data())),
            .success(SSHCommandResult(exitStatus: 1, stdout: Data(#"MSAM_SOFTWARE={"error":"no"}"#.utf8), stderr: Data())),
        ]

        await model.refresh()
        await model.refresh()

        #expect(model.approvalCommand == command)
        await model.connection.disconnect()
    }

    @Test func aHostThatIsNotConnectedIsNotAsked() async {
        let (model, transport) = await makeModel()
        await model.connection.disconnect()
        let before = transport.commandsRun.count

        await model.refresh()

        #expect(transport.commandsRun.count == before)
        #expect(model.access == nil)
    }

    // MARK: - The power detail

    @Test func theDetailOffersTheApprovalOnlyWhileTheCPUFigureIsMissing() async {
        let (model, transport) = await makeModel()
        transport.structuredCommandResults = answers([location, answer("missing", command: command)])
        await model.refresh()

        let withoutCPU = PowerMetrics(totalWatts: 4.6, cpuWatts: nil, gpuWatts: 0.04, source: "system+ioreport")
        #expect(PowerMetricsDetailView(metrics: withoutCPU, access: model).approvalCommand == command)

        // The figure is there: whatever the host said earlier, there is nothing to approve.
        let withCPU = PowerMetrics(totalWatts: 10.9, cpuWatts: 2.2, gpuWatts: 0.0, source: "system+powermetrics")
        #expect(PowerMetricsDetailView(metrics: withCPU, access: model).approvalCommand == nil)

        // No model: a preview, or a host the app holds no session for.
        #expect(PowerMetricsDetailView(metrics: withoutCPU).approvalCommand == nil)
        await model.connection.disconnect()
    }
}

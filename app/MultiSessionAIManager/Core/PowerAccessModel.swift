import Foundation
import Observation

/// Whether one host would report its CPU's power draw after an administrator's
/// approval, for the power detail.
///
/// Asked when the detail opens on a host that reports no CPU draw, and again
/// after the approval ran. An answer that could not be had leaves the last one.
@MainActor @Observable
final class PowerAccessModel {
    let connection: HostConnection
    private(set) var access: PowerAccess?
    private var checking = false

    init(connection: HostConnection) {
        self.connection = connection
    }

    /// The command that asks for the approval, when one would help.
    var approvalCommand: String? { access?.approvalCommand }

    func refresh() async {
        guard !checking, let service = connection.provisioningCommandRunner else { return }
        checking = true
        defer { checking = false }
        if let answer = try? await HostSoftwareProvisioning.powerAccess(using: service) {
            access = answer
        }
    }
}

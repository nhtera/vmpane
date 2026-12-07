import Foundation
import VMPaneControl

extension LibraryStore {
    /// Seamless mode's Mac apps (`vmpane://open?vm=…&app=…`): starts the VM in the background when it is not running
    /// (a suspended one resumes), then has it launch the app. A cold start takes a while: the launch is asked again
    /// until the guest tools answer (about three minutes at most).
    public func openGuestApp(vm id: UUID, app: String) async {
        guard let row = row(id) else {
            lastError = "That Windows app's VM is no longer in VMPane."
            return
        }
        if !row.isRunning { await perform(.start(headless: true), on: id) }
        for attempt in 1...6 {
            do {
                _ = try await links.call(id, ControlMethod.vmAppsLaunch.rawValue, params: ["id": .string(app)])
                return
            } catch let error as RPCError where error.code == ControlErrorCode.agentUnavailable.rawValue && attempt < 6 {
                continue
            } catch let error as RPCError {
                lastError = error.message
                return
            } catch {
                guard attempt < 6 else {
                    lastError = String(describing: error)
                    return
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

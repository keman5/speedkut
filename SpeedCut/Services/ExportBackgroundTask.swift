/// There is one serial export worker. Don't reassign its identifier while the OS
/// still owes a launch or rejection for a previous submission.
struct ExportTaskReservation {
    private(set) var pending: UInt64?
    private(set) var current: UInt64?

    mutating func reserve(_ token: UInt64) -> Bool {
        guard pending == nil, current == nil else { return false }
        pending = token
        current = token
        return true
    }

    mutating func launch() -> UInt64? {
        defer { pending = nil }
        return pending == current ? current : nil
    }

    mutating func reject(_ token: UInt64) {
        guard pending == token else { return }
        pending = nil
        finish(token)
    }

    mutating func finish(_ token: UInt64) {
        if current == token { current = nil }
    }
}

#if os(iOS)
import BackgroundTasks

@MainActor
final class ExportBackgroundTask {
    static let shared = ExportBackgroundTask()
    private init() {}

    private let identifier = "com.speedcut.clipflow.export.active"
    private var registered = false
    private var reservation = ExportTaskReservation()
    private var active: AnyObject?
    private var onLaunch: (() -> Void)?
    private var onExpiration: (() -> Void)?
    var isActive: Bool { active != nil }

    func begin(_ job: ExportJob, token: UInt64,
               onLaunch: @escaping () -> Void, onExpiration: @escaping () -> Void) {
        guard #available(iOS 26.0, *) else { return }
        if !registered {
            registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
                MainActor.assumeIsolated {
                    guard let self, let continued = task as? BGContinuedProcessingTask else {
                        task.setTaskCompleted(success: false)
                        return
                    }
                    self.launch(continued)
                }
            }
        }
        guard registered, reservation.reserve(token) else { return }
        self.onLaunch = onLaunch
        self.onExpiration = onExpiration
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: job.title,
                                                      subtitle: job.stageDetail ?? L10n.t("export.status.running"))
        // A queued request can outlive the job. When busy, rely on the normal checkpoint fallback.
        request.strategy = .fail
        if #available(iOS 27.0, *) {
            BGTaskScheduler.shared.submitTaskRequest(request) { [weak self] error in
                if error != nil {
                    Task { @MainActor in self?.rejected(token) }
                }
            }
        } else {
            do { try BGTaskScheduler.shared.submit(request) }
            catch { rejected(token) }
        }
    }

    private func rejected(_ token: UInt64) {
        guard reservation.pending == token else { return }
        reservation.reject(token)
        onLaunch = nil
        onExpiration = nil
    }

    @available(iOS 26.0, *)
    private func launch(_ task: BGContinuedProcessingTask) {
        guard let token = reservation.launch() else {
            task.setTaskCompleted(success: false)
            return
        }
        active = task
        task.progress.totalUnitCount = 1000
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                guard let self, self.reservation.current == token else { return }
                let expire = self.onExpiration
                self.finish(for: token, success: false)
                expire?()
            }
        }
        onLaunch?()
        onLaunch = nil
    }

    func update(for token: UInt64, title: String, subtitle: String, progress: Double) {
        guard #available(iOS 26.0, *), reservation.current == token,
              let task = active as? BGContinuedProcessingTask else { return }
        let units = Int64(min(999, max(0, progress * 1000)))
        if units > task.progress.completedUnitCount { task.progress.completedUnitCount = units }
        if task.title != title || task.subtitle != subtitle {
            task.updateTitle(title, subtitle: subtitle)
        }
    }

    func finish(for token: UInt64?, success: Bool) {
        guard #available(iOS 26.0, *), let token, reservation.current == token else { return }
        reservation.finish(token)
        onLaunch = nil
        onExpiration = nil
        if let task = active as? BGContinuedProcessingTask {
            task.expirationHandler = nil
            if success { task.progress.completedUnitCount = task.progress.totalUnitCount }
            task.setTaskCompleted(success: success)
        }
        active = nil
    }
}
#endif

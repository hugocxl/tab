import Foundation
import TabCore
import TabProtocol

/// A command an agent left running in a terminal of its own and hears the end of, so it can
/// end its turn instead of waiting: `tab session new --notify`. Tab holds the agent's own report
/// until its jobs have ended, and tells it of one a stopping server cut off.
struct AgentJob: Codable, Sendable {
    /// The terminal that runs it.
    var session: SessionId
    /// The conversation that hears how it ends.
    var agent: SessionId
    var command: String
    var startedAt: Date
    /// When Tab ends it, waiting for its queue included.
    var deadline: Date
    var timedOut = false

    /// The command on one short line.
    var title: String {
        let line = command.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > 120 ? line.prefix(119) + "…" : line
    }

    /// `command`, run once no other job of `queue` runs. The kernel drops the lock with its
    /// holder, so a crash never leaves a queue stuck.
    static func queued(_ command: String, queue: String, in folder: URL) throws -> String {
        let locks = folder.appendingPathComponent("queues", isDirectory: true)
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        return "exec /usr/bin/lockf -k \(quoted(locks.appendingPathComponent(queue + ".lock").path)) /bin/zsh -c \(quoted(command))"
    }
}

extension AgentSessions {
    var jobsFolder: URL { root.appendingPathComponent("jobs", isDirectory: true) }
    private var jobsFile: URL { jobsFolder.appendingPathComponent("jobs.json") }

    /// Records `job` before its terminal starts, so its end is never missed.
    func startJob(_ job: AgentJob) throws {
        try queue.sync {
            guard let entry = entries[job.agent], entry.snapshot.status != .closed, !stopping else {
                throw ServiceError.unknownSession(job.agent)
            }
            jobs[job.session] = job
            do { try saveJobs() } catch {
                jobs[job.session] = nil
                throw error
            }
            touch(entry)
        }
        let session = job.session
        queue.asyncAfter(deadline: .now() + max(0, job.deadline.timeIntervalSinceNow)) { [weak self] in
            guard let self, self.jobs[session] != nil else { return }
            self.jobs[session]?.timedOut = true
            self.endJobTerminal?(session)
        }
    }

    /// Forgets a job whose terminal never started.
    func cancelJob(_ session: SessionId) {
        queue.sync {
            guard let job = jobs.removeValue(forKey: session) else { return }
            jobsChanged(job.agent)
        }
    }

    /// Tells the agent how its job in `session` ended; does nothing for any other terminal.
    func finishJob(_ session: SessionId, reason: ExitReason, output: String) {
        queue.async { [self] in
            // A stopping server's jobs are told of when it starts again.
            guard reason != .serverStopped, let job = jobs[session] else { return }
            let how = switch reason {
            case .exited(0): "finished (exit 0)"
            case .exited(let code): "failed (exit \(code))"
            case .signaled(let signal): "was ended by signal \(signal)"
            default: job.timedOut ? "was stopped at its time limit" : "was stopped"
            }
            deliverJobReport(job, how, output: output)
        }
    }

    /// Reports the jobs the previous server took down with it. Call on `queue`.
    func reportJobsEndedByRestart() {
        for job in jobs.values.sorted(by: { $0.startedAt < $1.startedAt }) {
            deliverJobReport(job, "was cut off because Tab's server stopped", output: "",
                             note: "Start it again if you still need it.")
        }
    }

    /// The jobs `agent` waits on, oldest first. Call on `queue`.
    func jobs(of agent: SessionId) -> [AgentJob] {
        guard !jobs.isEmpty else { return [] }
        return jobs.values.filter { $0.agent == agent }.sorted { $0.startedAt < $1.startedAt }
    }

    func isJob(_ session: SessionId) -> Bool { queue.sync { jobs[session] != nil } }

    func hasJobs(_ agent: SessionId) -> Bool { queue.sync { !jobs(of: agent).isEmpty } }

    /// Ends the jobs of an agent that closes: no one is left to hear of them. Call on `queue`.
    func endJobs(of agent: SessionId) {
        let ending = jobs(of: agent)
        guard !ending.isEmpty else { return }
        for job in ending {
            jobs[job.session] = nil
            endJobTerminal?(job.session)
        }
        jobsChanged(agent)
    }

    /// Hands `old`'s jobs to `new`. Call on `queue`.
    func moveJobs(from old: SessionId, to new: SessionId) {
        let moving = jobs(of: old)
        guard !moving.isEmpty else { return }
        for job in moving { jobs[job.session]?.agent = new }
        jobsChanged(new)
    }

    func loadJobs() {
        guard let data = try? Data(contentsOf: jobsFile) else { return }
        do {
            let saved = try JSONDecoder().decode([AgentJob].self, from: data)
            jobs = Dictionary(saved.map { ($0.session, $0) }, uniquingKeysWith: { a, _ in a })
        } catch {
            ServerLog.error("agent jobs not read: \(error)")
        }
    }

    private func deliverJobReport(_ job: AgentJob, _ how: String, output: String, note: String? = nil) {
        jobs[job.session] = nil
        defer { jobsChanged(job.agent) }
        guard let entry = entries[job.agent], entry.snapshot.status != .closed else { return }
        let seconds = max(0, Int(Date().timeIntervalSince(job.startedAt).rounded()))
        var text = "Your command `\(job.title)` \(how) after \(seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s")."
        if let note { text += " " + note }
        let shown = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if !shown.isEmpty { text += "\n\nThe end of its output:\n\n" + AgentReportFraming.wrap(shown) }
        text += "\n\nRead more with `tab session history \(job.session) --saved`."
        deliverReport(text, on: job.session, headline: how, to: entry)
    }

    private func jobsChanged(_ agent: SessionId) {
        do { try saveJobs() } catch { ServerLog.error("agent jobs not saved: \(error)") }
        if let entry = entries[agent] { touch(entry) }
    }

    private func saveJobs() throws {
        try FileManager.default.createDirectory(at: jobsFolder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(jobs.values.sorted { $0.startedAt < $1.startedAt }).write(to: jobsFile, options: .atomic)
    }
}

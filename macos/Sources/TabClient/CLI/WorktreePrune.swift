import Foundation
import TabProtocol

/// Which worktrees `tab worktree prune` lets go.
public enum WorktreePrune {
    /// Why a worktree may go, or nil to keep it: its pull request merged, its branch
    /// has no commits its base lacks, or its last commit is older than `days`.
    public static func reason(_ summary: GitSummary?, pullRequest: GitPullRequest?, olderThanDays days: Int?,
                              now: Date = Date()) -> String? {
        if let pullRequest, pullRequest.state == "MERGED" { return "pull request #\(pullRequest.number) merged" }
        if let summary, let base = summary.base, summary.baseAhead == 0, summary.commitTimestamp != nil {
            return "no commits beyond \(base)"
        }
        if let days, let time = summary?.commitTimestamp {
            let age = now.timeIntervalSince1970 - TimeInterval(time)
            if age > TimeInterval(days) * 86_400 { return "untouched for \(Int(age / 86_400)) days" }
        }
        return nil
    }
}

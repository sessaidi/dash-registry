import DashKit
import Foundation
import Ingestor

/// What AWS keeps fetched in the background (Settings › AWS), in the profile's region.
extension AWSIntegration {
    var syncItems: [IngestSyncItem] {
        [
            IngestSyncItem(id: "lambda", title: "Lambda functions", fetcher: "aws.lambda_functions", defaultMinutes: 60),
            IngestSyncItem(id: "eks", title: "EKS clusters", fetcher: "aws.eks_clusters", defaultMinutes: 60),
            IngestSyncItem(id: "log_groups", title: "CloudWatch log groups", fetcher: "aws.log_groups", defaultMinutes: 60, defaultOn: false),
        ]
    }

    /// Why the schedule can't fetch now.
    var syncBlocked: String? {
        guard profile != nil else {
            // Until `reload` has read ~/.aws, the next round tries again.
            if profiles.isEmpty && lastError == nil { return "Reading the AWS profiles…" }
            return lastError ?? "Choose a profile first."
        }
        if let regionProblem { return regionProblem }
        if let until = IngestRateLimit.pausedUntil(service: Self.service, scope: storeScope, now: now()) {
            return "AWS's rate limit is used up until \(until.formatted(date: .omitted, time: .shortened))."
        }
        return nil
    }
}

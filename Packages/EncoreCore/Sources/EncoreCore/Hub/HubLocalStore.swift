import Foundation

extension ModelVariant {
    /// The patterns that select this variant's files in `repo` (nil = the whole repo).
    public func allowPatterns(for repo: String) -> [String]? {
        repo == self.repo ? allowPatterns : companionAllowPatterns?[repo]
    }
    /// The revision to fetch from `repo`: the pinned one for the primary repo, `main` for companions.
    public func revision(for repo: String) -> String {
        repo == self.repo ? (revision ?? "main") : "main"
    }
}

public enum HubLocalState: String, Sendable, Hashable {
    case notDownloaded, partial, downloaded
}

/// One repo of a variant, as it stands in the cache.
public struct HubRepoStatus: Sendable, Hashable {
    public var repo: String
    public var revision: String
    /// The commit `revision` resolves to locally (nil if never fully downloaded).
    public var commit: String?
    public var snapshotDirectory: URL?
    /// False when Encore doesn't know the commit's file list yet (offline, never fetched); then
    /// `isComplete` is false and the counts describe what's on disk only.
    public var isVerified: Bool
    public var isComplete: Bool
    public var requiredFiles: Int
    public var presentFiles: Int
    public var requiredBytes: Int64?
    /// Bytes of this variant's files on disk, including partial downloads.
    public var presentBytes: Int64
    /// Up to 20 missing paths, for diagnostics.
    public var missingFiles: [String]
}

public struct HubVariantStatus: Sendable, Hashable {
    public var repos: [HubRepoStatus]
    public var state: HubLocalState
    public var presentBytes: Int64 { repos.reduce(0) { $0 + $1.presentBytes } }
    public var requiredBytes: Int64? {
        repos.reduce(Int64?.some(0)) { acc, r in acc.flatMap { a in r.requiredBytes.map { a + $0 } } }
    }
    /// Repo id → snapshot directory, only when every repo is complete. Feeds `ModelLoadContext.repoDirectories`.
    public var repoDirectories: [String: URL]? {
        guard state == .downloaded else { return nil }
        return Dictionary(uniqueKeysWithValues: repos.compactMap { r in r.snapshotDirectory.map { (r.repo, $0) } })
    }
}

/// Reads and prunes the local Hugging Face cache for Encore's models.
public struct HubLocalStore: Sendable {
    public var layout: HubCacheLayout
    public var trees: HubTreeCache { HubTreeCache(layout: layout) }

    public init(layout: HubCacheLayout = HubCacheLayout()) {
        self.layout = layout
    }

    // MARK: Status

    /// Status from disk and Encore's stored file lists only (no network).
    public func status(of variant: ModelVariant) -> HubVariantStatus {
        combine(variant.allRepos.map { repoStatus($0, revision: variant.revision(for: $0), patterns: variant.allowPatterns(for: $0)) })
    }

    /// Batch status for many variants from disk only, deduplicating shared repo commits, tree JSON parses,
    /// directory enumerations, and `stat()` calls across variants and companion repos — and scanning unique
    /// repo queries concurrently across CPU cores.
    public func statuses(of variants: [ModelVariant]) -> [HubVariantStatus] {
        guard variants.count > 1 else {
            return variants.map { status(of: $0) }
        }
        // Deduplicate unique (repo, revision, patterns) queries across all variants.
        var uniqueQueries: [ScanCache.RepoQuery] = []
        var queryIndex: [ScanCache.RepoQuery: Int] = [:]
        var variantQueries: [[Int]] = []
        variantQueries.reserveCapacity(variants.count)
        for variant in variants {
            var indices: [Int] = []
            indices.reserveCapacity(variant.allRepos.count)
            for repo in variant.allRepos {
                let q = ScanCache.RepoQuery(repo: repo, revision: variant.revision(for: repo), patterns: variant.allowPatterns(for: repo))
                if let idx = queryIndex[q] {
                    indices.append(idx)
                } else {
                    let idx = uniqueQueries.count
                    queryIndex[q] = idx
                    uniqueQueries.append(q)
                    indices.append(idx)
                }
            }
            variantQueries.append(indices)
        }

        // Preload unique (repo, revision) commits and tree files in parallel, then evaluate each unique query in parallel.
        var uniqueRepoRevs: [ScanCache.RepoRev] = []
        var repoRevSet = Set<ScanCache.RepoRev>()
        for q in uniqueQueries {
            let rr = ScanCache.RepoRev(repo: q.repo, revision: q.revision)
            if repoRevSet.insert(rr).inserted { uniqueRepoRevs.append(rr) }
        }

        struct PreloadedRepo: Sendable {
            var commit: String?
            var treeFiles: [HubRepoFile]?
            var blobBytes: Int64?
            var snapshotFiles: [(path: String, size: Int64)]?
        }
        let preloaded = UnsafeMutableBufferPointer<PreloadedRepo?>.allocate(capacity: uniqueRepoRevs.count)
        preloaded.initialize(repeating: nil)
        defer { preloaded.deinitialize(); preloaded.deallocate() }

        let storeCopy = self
        DispatchQueue.concurrentPerform(iterations: uniqueRepoRevs.count) { i in
            let rr = uniqueRepoRevs[i]
            if let commit = storeCopy.layout.localCommit(rr.repo, revision: rr.revision) {
                if let files = storeCopy.trees.files(repo: rr.repo, commit: commit) {
                    preloaded[i] = PreloadedRepo(commit: commit, treeFiles: files)
                } else {
                    let listed = storeCopy.snapshotFiles(storeCopy.layout.snapshotDirectory(rr.repo, commit: commit))
                    preloaded[i] = PreloadedRepo(commit: commit, snapshotFiles: listed)
                }
            } else {
                preloaded[i] = PreloadedRepo(commit: nil, blobBytes: storeCopy.blobBytes(rr.repo))
            }
        }
        var preloadedByRev: [ScanCache.RepoRev: PreloadedRepo] = [:]
        preloadedByRev.reserveCapacity(uniqueRepoRevs.count)
        for i in 0..<uniqueRepoRevs.count {
            if let p = preloaded[i] { preloadedByRev[uniqueRepoRevs[i]] = p }
        }

        let results = UnsafeMutableBufferPointer<HubRepoStatus?>.allocate(capacity: uniqueQueries.count)
        results.initialize(repeating: nil)
        defer { results.deinitialize(); results.deallocate() }
        let preloadedMap = preloadedByRev

        DispatchQueue.concurrentPerform(iterations: uniqueQueries.count) { i in
            let q = uniqueQueries[i]
            let rr = ScanCache.RepoRev(repo: q.repo, revision: q.revision)
            let pre = preloadedMap[rr]
            guard let commit = pre?.commit else {
                results[i] = HubRepoStatus(repo: q.repo, revision: q.revision, commit: nil, snapshotDirectory: nil,
                                           isVerified: false, isComplete: false, requiredFiles: 0, presentFiles: 0,
                                           requiredBytes: nil, presentBytes: pre?.blobBytes ?? 0, missingFiles: [])
                return
            }
            let snapshot = storeCopy.layout.snapshotDirectory(q.repo, commit: commit)
            guard let all = pre?.treeFiles else {
                let present = (pre?.snapshotFiles ?? []).filter { HubGlob.matches($0.path, allow: q.patterns) }
                results[i] = HubRepoStatus(repo: q.repo, revision: q.revision, commit: commit, snapshotDirectory: snapshot,
                                           isVerified: false, isComplete: false, requiredFiles: 0, presentFiles: present.count,
                                           requiredBytes: nil, presentBytes: present.reduce(0) { $0 + $1.size }, missingFiles: [])
                return
            }
            let required = all.filter { HubGlob.matches($0.path, allow: q.patterns) }
            var presentFiles = 0
            var presentBytes: Int64 = 0
            var missing: [String] = []
            for file in required {
                switch storeCopy.fileState(q.repo, commit: commit, file: file) {
                case .linked: presentFiles += 1; presentBytes += file.size
                case .blobOnly: presentBytes += file.size; missing.append(file.path)
                case .partial(let n): presentBytes += n; missing.append(file.path)
                case .missing: missing.append(file.path)
                }
            }
            results[i] = HubRepoStatus(repo: q.repo, revision: q.revision, commit: commit, snapshotDirectory: snapshot,
                                       isVerified: true, isComplete: missing.isEmpty, requiredFiles: required.count,
                                       presentFiles: presentFiles, requiredBytes: required.reduce(0) { $0 + $1.size },
                                       presentBytes: presentBytes, missingFiles: Array(missing.prefix(20)))
        }

        return variantQueries.map { indices in
            combine(indices.compactMap { results[$0] })
        }
    }

    /// Batch status with optional online tree fetching for unverified snapshots: fetches missing trees
    /// concurrently per unique `(repo, commit)` before computing statuses with a shared scan cache.
    public func statuses(of variants: [ModelVariant], service: HubService) async -> [HubVariantStatus] {
        // Collect unique (repo, commit) pairs that have a snapshot on disk but no cached tree yet.
        struct RepoCommit: Hashable, Sendable { var repo: String; var commit: String }
        var toFetch = Set<RepoCommit>()
        var localCommits: [String: String?] = [:]
        for variant in variants {
            for repo in variant.allRepos {
                let rev = variant.revision(for: repo)
                let key = "\(repo)#\(rev)"
                let commit: String?
                if let cached = localCommits[key] {
                    commit = cached
                } else {
                    let c = layout.localCommit(repo, revision: rev)
                    localCommits[key] = c
                    commit = c
                }
                if let commit, trees.files(repo: repo, commit: commit) == nil,
                   FileManager.default.fileExists(atPath: layout.snapshotDirectory(repo, commit: commit).path) {
                    toFetch.insert(RepoCommit(repo: repo, commit: commit))
                }
            }
        }
        if !toFetch.isEmpty {
            let treesCache = self.trees
            await withTaskGroup(of: Void.self) { group in
                for item in toFetch {
                    group.addTask {
                        if let files = try? await service.listFiles(repo: item.repo, commit: item.commit) {
                            treesCache.save(files, repo: item.repo, commit: item.commit)
                        }
                    }
                }
            }
        }
        return statuses(of: variants)
    }

    /// Status, fetching any file list not yet recorded in the cache's `trees/` (e.g. models
    /// downloaded by older huggingface_hub versions). Network failures leave that repo unverified.
    public func status(of variant: ModelVariant, service: HubService) async -> HubVariantStatus {
        var repos: [HubRepoStatus] = []
        for repo in variant.allRepos {
            let revision = variant.revision(for: repo)
            if let commit = layout.localCommit(repo, revision: revision), trees.files(repo: repo, commit: commit) == nil,
               FileManager.default.fileExists(atPath: layout.snapshotDirectory(repo, commit: commit).path),
               let files = try? await service.listFiles(repo: repo, commit: commit) {
                trees.save(files, repo: repo, commit: commit)
            }
            repos.append(repoStatus(repo, revision: revision, patterns: variant.allowPatterns(for: repo)))
        }
        return combine(repos)
    }

    /// Per-batch scan cache so shared repos and companion repos aren't re-parsed or re-stat'd for every variant.
    private struct ScanCache {
        struct RepoRev: Hashable { var repo: String; var revision: String }
        struct RepoCommit: Hashable { var repo: String; var commit: String }
        struct FileKey: Hashable { var repo: String; var commit: String; var path: String }
        struct RepoQuery: Hashable { var repo: String; var revision: String; var patterns: [String]? }

        var commits: [RepoRev: String?] = [:]
        var blobSizes: [String: Int64] = [:]
        var treeFiles: [RepoCommit: [HubRepoFile]?] = [:]
        var snapshotListing: [RepoCommit: [(path: String, size: Int64)]] = [:]
        var fileStates: [FileKey: FileState] = [:]
        var repoStatuses: [RepoQuery: HubRepoStatus] = [:]
    }

    func combine(_ repos: [HubRepoStatus]) -> HubVariantStatus {
        let state: HubLocalState
        if repos.allSatisfy(\.isComplete) { state = .downloaded }
        // The first repo is the variant's own. Companion repos are shared with other models, so one of
        // them being on disk doesn't make this variant partly downloaded.
        else if let own = repos.first, own.presentBytes > 0 || own.presentFiles > 0 { state = .partial }
        else { state = .notDownloaded }
        return HubVariantStatus(repos: repos, state: state)
    }

    public func repoStatus(_ repo: String, revision: String, patterns: [String]?) -> HubRepoStatus {
        var cache = ScanCache()
        return repoStatus(repo, revision: revision, patterns: patterns, cache: &cache)
    }

    private func repoStatus(_ repo: String, revision: String, patterns: [String]?, cache: inout ScanCache) -> HubRepoStatus {
        let queryKey = ScanCache.RepoQuery(repo: repo, revision: revision, patterns: patterns)
        if let hit = cache.repoStatuses[queryKey] { return hit }

        let revKey = ScanCache.RepoRev(repo: repo, revision: revision)
        let commit: String?
        if let cached = cache.commits[revKey] {
            commit = cached
        } else {
            let c = layout.localCommit(repo, revision: revision)
            cache.commits[revKey] = c
            commit = c
        }
        guard let commit else {
            // Never completed: only partial blobs can be here.
            let bytes = cache.blobSizes[repo] ?? {
                let b = blobBytes(repo)
                cache.blobSizes[repo] = b
                return b
            }()
            let result = HubRepoStatus(repo: repo, revision: revision, commit: nil, snapshotDirectory: nil, isVerified: false,
                                       isComplete: false, requiredFiles: 0, presentFiles: 0, requiredBytes: nil,
                                       presentBytes: bytes, missingFiles: [])
            cache.repoStatuses[queryKey] = result
            return result
        }
        let snapshot = layout.snapshotDirectory(repo, commit: commit)
        let commitKey = ScanCache.RepoCommit(repo: repo, commit: commit)
        let all: [HubRepoFile]?
        if let cached = cache.treeFiles[commitKey] {
            all = cached
        } else {
            let loaded = trees.files(repo: repo, commit: commit)
            cache.treeFiles[commitKey] = loaded
            all = loaded
        }
        guard let all else {
            let listed = cache.snapshotListing[commitKey] ?? {
                let l = snapshotFiles(snapshot)
                cache.snapshotListing[commitKey] = l
                return l
            }()
            let present = listed.filter { HubGlob.matches($0.path, allow: patterns) }
            let result = HubRepoStatus(repo: repo, revision: revision, commit: commit, snapshotDirectory: snapshot, isVerified: false,
                                       isComplete: false, requiredFiles: 0, presentFiles: present.count, requiredBytes: nil,
                                       presentBytes: present.reduce(0) { $0 + $1.size }, missingFiles: [])
            cache.repoStatuses[queryKey] = result
            return result
        }
        let required = all.filter { HubGlob.matches($0.path, allow: patterns) }
        var presentFiles = 0
        var presentBytes: Int64 = 0
        var missing: [String] = []
        for file in required {
            let fKey = ScanCache.FileKey(repo: repo, commit: commit, path: file.path)
            let state: FileState
            if let cached = cache.fileStates[fKey] {
                state = cached
            } else {
                state = fileState(repo, commit: commit, file: file)
                cache.fileStates[fKey] = state
            }
            switch state {
            case .linked: presentFiles += 1; presentBytes += file.size
            case .blobOnly: presentBytes += file.size; missing.append(file.path)
            case .partial(let n): presentBytes += n; missing.append(file.path)
            case .missing: missing.append(file.path)
            }
        }
        let result = HubRepoStatus(repo: repo, revision: revision, commit: commit, snapshotDirectory: snapshot, isVerified: true,
                                   isComplete: missing.isEmpty, requiredFiles: required.count, presentFiles: presentFiles,
                                   requiredBytes: required.reduce(0) { $0 + $1.size }, presentBytes: presentBytes,
                                   missingFiles: Array(missing.prefix(20)))
        cache.repoStatuses[queryKey] = result
        return result
    }

    enum FileState: Equatable { case linked, blobOnly, partial(Int64), missing }

    /// A file counts as present only when its snapshot entry resolves to a blob of the published size.
    func fileState(_ repo: String, commit: String, file: HubRepoFile) -> FileState {
        let link = layout.snapshotFile(repo, commit: commit, path: file.path)
        if Self.regularFileSize(link) == file.size { return .linked }
        if Self.regularFileSize(layout.blob(repo, etag: file.etag)) == file.size { return .blobOnly }
        if let partial = Self.regularFileSize(layout.incompleteBlob(repo, etag: file.etag)) { return .partial(min(partial, file.size)) }
        return .missing
    }

    /// Size of the regular file at `url`, following symlinks; nil if absent or not a regular file.
    static func regularFileSize(_ url: URL) -> Int64? {
        var st = stat()
        guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int64(st.st_size)
    }

    private func snapshotFiles(_ dir: URL) -> [(path: String, size: Int64)] {
        guard let e = FileManager.default.enumerator(atPath: dir.path) else { return [] }
        var out: [(String, Int64)] = []
        for case let rel as String in e {
            if let size = Self.regularFileSize(dir.appendingPathComponent(rel)) { out.append((rel, size)) }
        }
        return out
    }

    // MARK: Sizes

    /// Bytes in a repo's `blobs/` (shared-store payloads counted through their links, partials included).
    public func blobBytes(_ repo: String) -> Int64 {
        let dir = layout.blobsDirectory(repo)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return 0 }
        return names.reduce(0) { $0 + (Self.regularFileSize(dir.appendingPathComponent($1)) ?? 0) }
    }

    /// What deleting these repos would free, give or take shared-store payloads other repos still use.
    public func diskUsage(repos: some Sequence<String>) -> Int64 {
        Set(repos).reduce(0) { $0 + blobBytes($1) }
    }

    // MARK: Deletion

    /// Deletes whole repos from the cache: blobs, snapshots, refs and lock files, plus any
    /// shared-store payload (huggingface_hub ≥ 2.4's `<hub>/blobs/`) no other repo references.
    /// Never touches other repos. Returns bytes freed.
    @discardableResult
    public func delete(repos: some Sequence<String>) throws -> Int64 {
        var freed: Int64 = 0
        let fm = FileManager.default
        for repo in Set(repos) {
            let dir = layout.repoDirectory(repo)
            guard fm.fileExists(atPath: dir.path) else { continue }
            let shared = sharedStoreTargets(repo)
            let size = blobBytes(repo)
            do { try fm.removeItem(at: dir) } catch { throw HubError.fileSystem("Couldn't delete \(repo): \(error.localizedDescription)") }
            try? fm.removeItem(at: layout.locksDirectory(repo))
            var sharedSize: Int64 = 0
            for target in shared {
                sharedSize += Self.regularFileSize(target) ?? 0
                freed += sweepSharedBlob(target)
            }
            freed += size - sharedSize
        }
        return freed
    }

    /// Payloads in the shared store that this repo's blobs link to.
    func sharedStoreTargets(_ repo: String) -> [URL] {
        let blobs = layout.blobsDirectory(repo)
        let store = layout.root.appendingPathComponent("blobs").standardizedFileURL.path + "/"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: blobs.path) else { return [] }
        return names.compactMap { name in
            let link = blobs.appendingPathComponent(name)
            guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else { return nil }
            let target = URL(fileURLWithPath: dest, relativeTo: blobs).standardizedFileURL
            return target.path.hasPrefix(store) ? target : nil
        }
    }

    /// huggingface_hub's `sweep_shared_blob`: under the payload's lock, keep the payload while any
    /// manifest reference still links to it; a missing manifest is never grounds for deletion.
    func sweepSharedBlob(_ payload: URL) -> Int64 {
        let hash = payload.lastPathComponent
        guard hash.count == 64, hash.allSatisfy(\.isHexDigit) else { return 0 }
        let manifest = payload.deletingLastPathComponent().appendingPathComponent(hash + ".refs")
        let lock = payload.deletingLastPathComponent().appendingPathComponent(hash + ".lock")
        let root = layout.root.standardizedFileURL
        return (try? HubFileLock.withLock(lock) { () -> Int64 in
            guard let text = try? String(contentsOf: manifest, encoding: .utf8) else { return 0 }
            var remaining: [String] = []
            for line in text.split(separator: "\n").map(String.init) where !line.hasPrefix("/") && !line.contains("..") {
                let candidate = root.appendingPathComponent(line)
                guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path) else { continue }
                let target = URL(fileURLWithPath: dest, relativeTo: candidate.deletingLastPathComponent()).standardizedFileURL
                if target.path == payload.standardizedFileURL.path { remaining.append(line) }
            }
            if !remaining.isEmpty {
                let content = Set(remaining).sorted().map { $0 + "\n" }.joined()
                try? content.write(to: manifest, atomically: true, encoding: .utf8)
                return 0
            }
            let size = Self.regularFileSize(payload) ?? 0
            try? FileManager.default.removeItem(at: payload)
            try? FileManager.default.removeItem(at: manifest)
            return size
        }) ?? 0
    }
}

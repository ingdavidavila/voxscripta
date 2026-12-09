import Foundation
import VoxScriptaCore

/// The on-disk layout of a `.voxscripta` project.
///
/// A package directory rather than a database file, so it is user-inspectable,
/// Time Machine friendly, and recoverable by hand if the app ever fails.
public struct ProjectPackage: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public static let fileExtension = "voxscripta"

    public var manifestURL: URL { root.appending(path: "manifest.json") }
    public var jobStoreURL: URL { root.appending(path: "job.sqlite") }
    /// What the last run cost, where it was measured. See ``RunMeasurements``
    /// for why this is a file of its own rather than a manifest field: absent
    /// on a project built before anything was measured, which is the honest
    /// reading of a project nobody timed.
    public var measurementsURL: URL { root.appending(path: "measurements.json") }

    /// The imported original. Never opened for writing, anywhere in the codebase.
    public var originalDirectory: URL { root.appending(path: "Original") }

    /// Derived audio and analysis. Safe to delete; regenerable from the original.
    public var derivedDirectory: URL { root.appending(path: "Derived") }
    public var canonicalAudioURL: URL {
        derivedDirectory.appending(path: "canonical.\(CanonicalFormat.fileExtension)")
    }
    public var framesURL: URL { derivedDirectory.appending(path: "frames.bin") }
    public var peaksURL: URL { derivedDirectory.appending(path: "peaks.bin") }
    public var silenceMapURL: URL { derivedDirectory.appending(path: "silence_map.json") }
    public var chunkPlanURL: URL { derivedDirectory.appending(path: "chunk_plan.json") }

    /// Per-chunk results, written atomically. Safe to delete after merge.
    public var chunksDirectory: URL {
        root.appending(path: "Transcription").appending(path: "chunks")
    }
    public func chunkResultURL(sequence: Int) -> URL {
        chunksDirectory.appending(path: String(format: "%04d.json", sequence))
    }

    /// Final outputs. Never touched by automated cleanup.
    public var outputDirectory: URL { root.appending(path: "Output") }
    public var transcriptURL: URL { outputDirectory.appending(path: "transcript.json") }
    public var cleanTranscriptURL: URL { outputDirectory.appending(path: "clean.json") }
    /// Where a rendered variant is written as plain text.
    public func textURL(for variant: TranscriptVariant) -> URL {
        outputDirectory.appending(path: "\(variant.rawValue).txt")
    }
    /// The audit trail for the CLEAN pass.
    public var cleanEditsURL: URL { outputDirectory.appending(path: "clean_edits.json") }
    public var polishedTranscriptURL: URL { outputDirectory.appending(path: "polished.json") }
    /// Per-sentence provenance for POLISHED: what changed, and what the validator said.
    public var polishReportURL: URL { outputDirectory.appending(path: "polish_report.json") }
    /// The optional silence-removed copy of the recording, and its time map.
    ///
    /// Lives in `Output/` rather than `Derived/` because a user asked for it and
    /// cleanup must not reclaim it.
    public var silenceRemovedAudioURL: URL {
        outputDirectory.appending(path: "silence-removed.wav")
    }
    public var silenceRemovalMapURL: URL {
        outputDirectory.appending(path: "silence-removed.json")
    }

    /// Why polish did not run, when it did not.
    ///
    /// Written so a missing polished transcript always has a stated reason on
    /// disk. A silently absent output is indistinguishable from a bug.
    public var polishSkippedURL: URL { outputDirectory.appending(path: "polish_skipped.txt") }

    /// Directories cleanup may remove once a job completes (§5).
    ///
    /// `Original`, `manifest.json` and `Output` are absent from this list on
    /// purpose, and no other code path deletes them.
    public var reclaimableDirectories: [URL] {
        [derivedDirectory, root.appending(path: "Transcription")]
    }
}

/// What a project records about itself, and the hashes resume validates against.
public struct ProjectManifest: Sendable, Codable {
    public let schemaVersion: Int
    public let projectID: ProjectID
    public let source: AudioSource
    public var silenceParameters: SilenceParameters
    public var chunkParameters: ChunkParameters
    public var engineID: EngineID
    /// Transcription locale, stored so reopening uses what the project was built with.
    public var locale: String
    /// The locale the language probe settled on, once it has run.
    ///
    /// Separate from `locale`, which records what was asked for. Keeping both
    /// means a reopened project does not re-detect — the locale is part of the
    /// content hash, and a second detection that disagreed would invalidate
    /// finished work — and it leaves a record of the app having overridden the
    /// request, which the interface shows.
    public var detectedLocale: String?
    /// Chunks transcribed at once when this project was built.
    ///
    /// Stored for the same reason as the silence and chunk parameters: it is part
    /// of the transcription stage's input hash, so a project reopened at a
    /// different value would re-transcribe. Engine output is not reproducible
    /// across concurrency settings, so that invalidation is correct — which makes
    /// remembering the original value the only way to avoid it.
    public var concurrency: Int
    public var createdAt: Date
    public var modifiedAt: Date

    public init(
        schemaVersion: Int = VoxScripta.projectSchemaVersion,
        projectID: ProjectID = ProjectID(),
        source: AudioSource,
        silenceParameters: SilenceParameters = .default,
        chunkParameters: ChunkParameters = .default,
        engineID: EngineID = .appleSpeech,
        locale: String = TranscriptLanguage.defaultLocaleIdentifier,
        detectedLocale: String? = nil,
        concurrency: Int = 4,
        createdAt: Date = Date(),
        modifiedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.projectID = projectID
        self.source = source
        self.silenceParameters = silenceParameters
        self.chunkParameters = chunkParameters
        self.engineID = engineID
        self.locale = locale
        self.detectedLocale = detectedLocale
        self.concurrency = concurrency
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
    }

    /// Decodes leniently, so a project written by an earlier version still opens.
    ///
    /// Learned the hard way: adding `locale` and `concurrency` as non-optional
    /// `Codable` properties made every existing manifest fail to decode, and
    /// because the library skips projects it cannot read, they silently vanished
    /// from the sidebar. Nothing was lost on disk, but from the user's side their
    /// work had disappeared — which is indistinguishable from data loss.
    ///
    /// Any field added after the first release is therefore decoded with
    /// `decodeIfPresent` and a default. Removing or repurposing a field still
    /// needs a schema-version bump; this only covers additions, which are the
    /// common case.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        projectID = try container.decode(ProjectID.self, forKey: .projectID)
        source = try container.decode(AudioSource.self, forKey: .source)
        silenceParameters = try container.decodeIfPresent(
            SilenceParameters.self, forKey: .silenceParameters) ?? .default
        chunkParameters = try container.decodeIfPresent(
            ChunkParameters.self, forKey: .chunkParameters) ?? .default
        engineID = try container.decodeIfPresent(EngineID.self, forKey: .engineID) ?? .appleSpeech
        // Deliberately the literal and not `defaultLocaleIdentifier`. This is
        // what a manifest written before the field existed *meant*, which is a
        // fact about those files and does not change when the app's default
        // does. Tying it to the constant would silently reinterpret the
        // provenance of finished work the next time that default moves.
        locale = try container.decodeIfPresent(String.self, forKey: .locale) ?? "en-US"
        concurrency = try container.decodeIfPresent(Int.self, forKey: .concurrency) ?? 4
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        modifiedAt = try container.decodeIfPresent(Date.self, forKey: .modifiedAt) ?? Date()
    }
}

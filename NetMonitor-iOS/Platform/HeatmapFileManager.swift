import Foundation
import NetMonitorCore

// MARK: - SavedSurveyInfo

/// Metadata for a .netmonsurvey file discovered in the Documents directory.
/// Used by `HeatmapProjectsView` to render the saved-projects list.
struct SavedSurveyInfo: Identifiable {
    let name: String
    let url: URL
    let modifiedDate: Date
    let fileSize: Int

    var id: URL { url }

    var formattedSize: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(fileSize))
    }
}

// MARK: - HeatmapFileManager

/// File-system facade for heatmap survey persistence. Wraps
/// ``ProjectSaveLoadManager`` for the binary `.netmonsurvey` format and falls
/// back to JSON encoding for any other extension. Owns the Documents-directory
/// enumeration used by the saved-projects list and the autosave URL convention.
///
/// Extracted from ``HeatmapSurveyViewModel`` as part of #197 Phase 2 so the VM
/// no longer mixes survey state with file I/O.
struct HeatmapFileManager {
    private let projectManager: ProjectSaveLoadManager
    /// Where surveys are saved: Documents, except in tests.
    private let directory: URL?
    /// Puts a finished draft in a survey's place; a test stands in a failing one.
    private let swap: (URL, URL) throws -> Void

    init(
        projectManager: ProjectSaveLoadManager = ProjectSaveLoadManager(),
        directory: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
        swap: @escaping (URL, URL) throws -> Void = { _ = try FileManager.default.replaceItemAt($0, withItemAt: $1) }
    ) {
        self.swap = swap
        self.projectManager = projectManager
        self.directory = directory
    }

    // MARK: - Save / Load

    func save(project: SurveyProject, to url: URL) throws {
        if url.pathExtension == "netmonsurvey" {
            try projectManager.save(project: project, to: url)
        } else {
            let data = try JSONEncoder().encode(project)
            try data.write(to: url, options: .atomic)
        }
    }

    func load(from url: URL) throws -> SurveyProject {
        if url.pathExtension == "netmonsurvey" {
            return try projectManager.load(from: url)
        } else {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(SurveyProject.self, from: data)
        }
    }

    /// Auto-save destination for a project of the given name.
    /// Returns `nil` if the Documents directory is unavailable.
    func autoSaveURL(for projectName: String) -> URL? {
        directory?.appendingPathComponent("\(projectName.replacingOccurrences(of: "/", with: "-")).netmonsurvey")
    }

    /// Whether this is a survey directly in the folder, by whatever path it was reached.
    func holds(_ url: URL) -> Bool {
        url.pathExtension == "netmonsurvey"
            && url.deletingLastPathComponent().resolvingSymlinksInPath().path == directory?.resolvingSymlinksInPath().path
    }

    /// What a survey on disk holds, to tell whether it is still the one this screen knows.
    func surveyBytes(at url: URL) -> Data? {
        guard let survey = try? Data(contentsOf: url.appendingPathComponent("survey.json")),
              let floorPlan = try? Data(contentsOf: url.appendingPathComponent("floorplan.png"))
        else { return nil }
        return survey + floorPlan
    }

    /// Writes aside, so a failed save leaves the old survey and the list never shows half of one. Then
    /// replaces `file` only if it still holds the `known` bytes, or moves to a name nothing has.
    func publish(_ project: SurveyProject, to file: URL?, replacing known: Data?) throws -> (url: URL, bytes: Data?) {
        guard var target = file ?? autoSaveURL(for: project.name) else { throw HeatmapError.saveFailed }
        let scratch = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: target.deletingLastPathComponent(), create: true
        )
        var keepsScratch = false
        defer {
            if !keepsScratch {
                try? FileManager.default.removeItem(at: scratch)
            }
        }
        let draft = scratch.appendingPathComponent(target.lastPathComponent)
        try projectManager.save(project: project, to: draft)
        let written = surveyBytes(at: draft)
        if let file, let known, surveyBytes(at: file) == known {
            do {
                try swap(file, draft)
            } catch {
                // Apple: a failed replace can leave the original somewhere else. The draft goes
                // only if the original is put back, or the path still holds the bytes we knew.
                let moved = (error as NSError).userInfo["NSFileOriginalItemLocationKey"] as? URL
                keepsScratch = moved.map { (try? FileManager.default.moveItem(at: $0, to: file)) == nil }
                    ?? (surveyBytes(at: file) != known)
                throw error
            }
            return (file, written)
        }
        for number in 2 ... 101 {
            do {
                // Unlike a replace, a move fails when the name is taken.
                try FileManager.default.moveItem(at: draft, to: target)
                return (target, written)
            } catch CocoaError.fileWriteFileExists {
                guard let next = autoSaveURL(for: "\(project.name) \(number)") else { throw HeatmapError.saveFailed }
                target = next
            }
        }
        throw HeatmapError.saveFailed
    }

    // MARK: - Enumeration

    /// Lists every `.netmonsurvey` file in the Documents directory, sorted by
    /// modification date (newest first).
    static func listSavedProjects() -> [SavedSurveyInfo] {
        guard let documentsURL = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)
            .first
        else { return [] }

        let fileManager = FileManager.default
        guard let contents = try? fileManager.contentsOfDirectory(
            at: documentsURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: .skipsHiddenFiles
        ) else { return [] }

        return contents
            .filter { $0.pathExtension == "netmonsurvey" }
            .compactMap { url -> SavedSurveyInfo? in
                let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let name = url.deletingPathExtension().lastPathComponent
                return SavedSurveyInfo(
                    name: name,
                    url: url,
                    modifiedDate: attrs?.contentModificationDate ?? Date.distantPast,
                    fileSize: attrs?.fileSize ?? 0
                )
            }
            .sorted { $0.modifiedDate > $1.modifiedDate }
    }

    /// Deletes a saved project file at the given URL.
    static func deleteSavedProject(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }
}

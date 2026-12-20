import Foundation

/// The protocol limits that the Swift engine and the C# client both state in code, read from the shared
/// `engine-limits.json`. Tests assert that each side's constants equal these values.
public struct EngineLimitsFixture: Sendable {
    public let clientOrdinaryPending: Int
    public let clientOutgoingBytes: Int
    public let engineMaxAdmittedRequests: Int
    public let engineReservedControlRequests: Int
    public let sessionListMaxLimit: Int
    public let transcriptReadMaxLimit: Int
    public let stateQueueMaxEntries: Int
    public let enginePauseSeconds: Int
    public let shellCloseWaitSeconds: Int
    public let maxThreads: Int
    public let windowsDataFolderName: String
    public let maxLineBytes: Int
    public let maxRowBytes: Int

    public static func load() throws -> EngineLimitsFixture {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("MacAmbientJevEngineProtocolTests/Fixtures/engine-limits.json")
        guard let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw EngineLimitsFixtureError.invalid("root is not an object")
        }
        func section(_ name: String) throws -> [String: Any] {
            guard let value = root[name] as? [String: Any] else {
                throw EngineLimitsFixtureError.invalid("missing object \(name)")
            }
            return value
        }
        func int(_ values: [String: Any], _ key: String) throws -> Int {
            guard let value = values[key] as? Int else {
                throw EngineLimitsFixtureError.invalid("missing integer \(key)")
            }
            return value
        }
        let admission = try section("admission")
        let paging = try section("paging")
        let shutdown = try section("shutdown")
        let threads = try section("threads")
        let wire = try section("wire")
        guard let folder = root["windows_data_folder_name"] as? String else {
            throw EngineLimitsFixtureError.invalid("missing string windows_data_folder_name")
        }
        return EngineLimitsFixture(
            clientOrdinaryPending: try int(admission, "client_ordinary_pending"),
            clientOutgoingBytes: try int(admission, "client_outgoing_bytes"),
            engineMaxAdmittedRequests: try int(admission, "engine_max_admitted_requests"),
            engineReservedControlRequests: try int(admission, "engine_reserved_control_requests"),
            sessionListMaxLimit: try int(paging, "session_list_max_limit"),
            transcriptReadMaxLimit: try int(paging, "transcript_read_max_limit"),
            stateQueueMaxEntries: try int(paging, "state_queue_max_entries"),
            enginePauseSeconds: try int(shutdown, "engine_pause_seconds"),
            shellCloseWaitSeconds: try int(shutdown, "shell_close_wait_seconds"),
            maxThreads: try int(threads, "max_threads"),
            windowsDataFolderName: folder,
            maxLineBytes: try int(wire, "max_line_bytes"),
            maxRowBytes: try int(wire, "max_row_bytes")
        )
    }
}

public enum EngineLimitsFixtureError: Error {
    case invalid(String)
}

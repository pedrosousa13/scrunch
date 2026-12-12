import Foundation
import ScrunchDecoderProtocol

/// The app's answer when the MCP server asks for its settings (#146): the settings that apply to
/// a file an agent sends, or why the app does not give them. Read only: nothing changes a setting
/// over the local interface.
public struct SettingsResponse: Codable, Equatable, Sendable {
    /// The settings that apply to a file sent over the local interface. Settings' output format
    /// and output folder do not: each file keeps its format, and goes where the caller says.
    public struct Settings: Codable, Equatable, Sendable {
        /// The preset a request with none shrinks at.
        public var preset: QualityPreset
        /// Maximum size (#119): the longest side of each image, in pixels; nil for Off.
        public var maximumSize: Int?
        public var removeLocation: Bool
        public var keepOtherMetadata: Bool
        public var shrinkHDRImages: Bool

        public init(preset: QualityPreset, maximumSize: Int?, removeLocation: Bool, keepOtherMetadata: Bool, shrinkHDRImages: Bool) {
            self.preset = preset
            self.maximumSize = maximumSize
            self.removeLocation = removeLocation
            self.keepOtherMetadata = keepOtherMetadata
            self.shrinkHDRImages = shrinkHDRImages
        }
    }

    public var settings: Settings?
    public var error: String?

    public init(settings: Settings? = nil, error: String? = nil) {
        self.settings = settings
        self.error = error
    }

    /// The response as it travels to the caller.
    public func wire() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public init(wire: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: wire)
    }
}

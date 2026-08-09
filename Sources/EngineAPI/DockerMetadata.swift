/// The Docker Engine API identity advertised by this daemon.
///
/// These payloads intentionally model the public JSON contract instead of
/// constructing string-keyed dictionaries in route handlers. New fields can be
/// added here as a client requires them without changing route behavior.
public struct DockerVersionResponse: Codable, Equatable, Sendable {
    public let apiVersion: String
    public let minimumAPIVersion: String
    public let version: String
    public let os: String
    public let architecture: String

    public init(
        apiVersion: String,
        minimumAPIVersion: String,
        version: String,
        os: String,
        architecture: String
    ) {
        self.apiVersion = apiVersion
        self.minimumAPIVersion = minimumAPIVersion
        self.version = version
        self.os = os
        self.architecture = architecture
    }

    enum CodingKeys: String, CodingKey {
        case apiVersion = "ApiVersion"
        case minimumAPIVersion = "MinAPIVersion"
        case version = "Version"
        case os = "Os"
        case architecture = "Arch"
    }
}

public struct DockerInfoResponse: Codable, Equatable, Sendable {
    public let architecture: String
    public let osType: String
    public let operatingSystem: String
    public let serverVersion: String

    public init(
        architecture: String,
        osType: String,
        operatingSystem: String,
        serverVersion: String
    ) {
        self.architecture = architecture
        self.osType = osType
        self.operatingSystem = operatingSystem
        self.serverVersion = serverVersion
    }

    enum CodingKeys: String, CodingKey {
        case architecture = "Architecture"
        case osType = "OSType"
        case operatingSystem = "OperatingSystem"
        case serverVersion = "ServerVersion"
    }
}

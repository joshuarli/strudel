import EngineModel

public actor VolumeManager {
    private var volumes: [VolumeName: VolumeRecord] = [:]

    public init() {}

    public func volume(named name: VolumeName) -> VolumeRecord? {
        volumes[name]
    }

    public func insert(_ volume: VolumeRecord) {
        volumes[volume.name] = volume
    }
}

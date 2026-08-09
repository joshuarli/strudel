import EngineModel

public actor ImageStore {
    private var images: [ImageReference: ImageRecord] = [:]

    public init() {}

    public func image(for reference: ImageReference) -> ImageRecord? {
        images[reference]
    }

    public func insert(_ image: ImageRecord) {
        images[image.reference] = image
    }
}

import Build
import EngineAPI
import EngineModel
import Foundation
import Images
import Networking
import Runtime
import State
import Volumes

/// The M2 Docker semantic layer. It translates typed Engine API DTOs to the
/// lifecycle and image services; no route handler reaches into native runtime
/// objects directly.
public actor DockerEngine {
    private let images: EngineImageStore
    private let containers: EngineContainerManager
    private let networks: NetworkManager
    private let volumes: VolumeManager
    private let buildKit: BuildKitManager?
    private let stateStore: StateStore?
    private let portForwarder: PortForwarder
    private let events: EngineEventBus
    private var publishedPortRequests: [ContainerID: [PublishedPort]] = [:]
    private var activePublishedPorts: [ContainerID: [PublishedPort]] = [:]
    private var healthChecks: [ContainerID: DockerHealthcheck] = [:]
    private var healthStates: [ContainerID: ContainerHealthState] = [:]
    private var healthTasks: [ContainerID: Task<Void, Never>] = [:]
    private var exitEventTasks: [ContainerID: Task<Void, Never>] = [:]
    private var previousStatistics: [ContainerID: RuntimeStatistics] = [:]

    public init(
        images: EngineImageStore,
        runtime: any Runtime,
        networks: NetworkManager = NetworkManager(),
        volumes: VolumeManager = VolumeManager(),
        buildKit: BuildKitManager? = nil,
        stateStore: StateStore? = nil,
        portForwarder: PortForwarder = PortForwarder(),
        events: EngineEventBus = EngineEventBus()
    ) {
        self.images = images
        self.containers = EngineContainerManager(runtime: runtime)
        self.networks = networks
        self.volumes = volumes
        self.buildKit = buildKit
        self.stateStore = stateStore
        self.portForwarder = portForwarder
        self.events = events
    }

    /// Loads durable Engine metadata before the HTTP socket is exposed. Native
    /// guests are intentionally not fabricated from state files: containers
    /// whose process/VM disappeared are restored as inspectable stopped
    /// records and must be recreated by a future start path.
    public func recover() async throws {
        guard let stateStore else { return }
        for network in try await stateStore.list(NetworkRecord.self) {
            try? await networks.restore(network)
        }
        for container in try await stateStore.list(ContainerRecord.self) {
            try? await containers.restore(container)
        }
    }

    public func createNetwork(_ request: DockerNetworkCreateRequest) async throws -> DockerNetworkCreateResponse {
        let configuration = try networkConfiguration(from: request)
        let record = try await networks.create(
            name: configuration.name,
            subnet: configuration.subnet,
            allocationSubnet: configuration.allocationSubnet,
            reservedAddresses: configuration.reservedAddresses,
            auxiliaryAddresses: configuration.auxiliaryAddresses,
            labels: configuration.labels
        )
        try? await stateStore?.save(record)
        return DockerNetworkCreateResponse(id: record.id.rawValue)
    }

    public func listNetworks() async -> [DockerNetworkSummary] {
        (await networks.allNetworks()).map(networkSummary(from:))
    }

    public func inspectNetwork(_ identifier: String) async throws -> DockerNetworkInspection {
        let network = try await networks.resolve(identifier)
        let containers = Dictionary(
            uniqueKeysWithValues: network.attachments.values.map { attachment in
                (
                    attachment.containerID.rawValue,
                    DockerNetworkContainer(
                        name: attachment.containerName.rawValue,
                        endpointID: attachment.containerID.rawValue,
                        ipv4Address: "\(attachment.ipv4Address)/\(network.subnet.prefixLength)"
                    )
                )
            }
        )
        return DockerNetworkInspection(summary: networkSummary(from: network), containers: containers)
    }

    public func removeNetwork(_ identifier: String) async throws {
        let network = try await networks.resolve(identifier)
        try await networks.remove(network.id)
        if let stateStore {
            try? await stateStore.delete(NetworkRecord.self, for: network.id)
        }
    }

    public func listVolumes() async throws -> DockerVolumeListResponse {
        let records = try await volumes.allVolumes()
        return DockerVolumeListResponse(volumes: records.map(DockerVolumeResource.init))
    }

    public func createVolume(_ request: DockerVolumeCreateRequest) async throws -> DockerVolumeResource {
        let name: LocalVolumeName
        if let requestedName = request.name {
            name = requestedName
        } else {
            name = try LocalVolumeName("strudel-" + UUID().uuidString.lowercased())
        }
        let record = try await volumes.create(name: name, driver: request.driver, labels: request.labels)
        try? await stateStore?.save(VolumeRecord(name: record.name.engineName, mountPath: record.mountPath.path, createdAt: record.createdAt))
        return DockerVolumeResource(record: record)
    }

    public func inspectVolume(_ rawName: String) async throws -> DockerVolumeResource {
        let name = try LocalVolumeName(rawName)
        guard let record = try await volumes.localVolume(named: name) else {
            throw VolumeManagerError.notFound(name)
        }
        return DockerVolumeResource(record: record)
    }

    public func removeVolume(_ rawName: String) async throws {
        let name = try LocalVolumeName(rawName)
        try await volumes.remove(name)
        if let stateStore {
            try? await stateStore.delete(VolumeRecord.self, for: name.engineName)
        }
    }

    public func connectNetwork(_ identifier: String, request: DockerNetworkConnectRequest) async throws {
        let network = try await networks.resolve(identifier)
        let containerSelector = try await containers.selector(matching: request.container)
        let record = try await containers.inspect(containerSelector)
        let aliases = try (request.endpoint?.aliases ?? []).map(NetworkName.init)
        let requestedAddress: IPv4Address? = if let rawAddress = request.endpoint?.ipam?.ipv4Address {
            try IPv4Address(rawAddress)
        } else {
            nil
        }
        try await networks.attach(
            containerID: record.id,
            containerName: record.name,
            aliases: aliases,
            requestedAddress: requestedAddress,
            to: network.id
        )
        if let updated = await networks.network(for: network.id) {
            try? await stateStore?.save(updated)
        }
    }

    public func disconnectNetwork(_ identifier: String, request: DockerNetworkDisconnectRequest) async throws {
        let network = try await networks.resolve(identifier)
        let selector = try await containers.selector(matching: request.container)
        let record = try await containers.inspect(selector)
        try await networks.detach(containerID: record.id, from: network.id)
        if let updated = await networks.network(for: network.id) {
            try? await stateStore?.save(updated)
        }
    }

    public func pull(image rawReference: String, tag: String?) async throws -> DockerImagePullProgress {
        let requested = ImageReference(Self.apply(tag: tag, to: rawReference))
        let image = try await images.pull(requested)
        return DockerImagePullProgress(status: "Pull complete", id: image.reference.rawValue)
    }

    public func pull(_ request: DockerImageCreateRequest) async throws -> DockerImagePullProgress {
        try request.validateForCurrentRuntime()
        guard let reference = request.fromImage else {
            throw DockerImageAPIError.missingImageReference
        }
        return try await pull(image: reference.rawValue, tag: request.tag?.rawValue)
    }

    public func build(_ request: DockerBuildRequest, archive: URL) async throws -> DockerBuildProgress {
        try request.validateForCurrentRuntime()
        guard let buildKit else {
            throw DockerEngineError.buildKitUnavailable
        }
        guard archive.isFileURL, archive.host == nil, archive.path.hasPrefix("/") else {
            throw DockerBuildAPIError.contextArchiveRequiresBuildKit
        }

        let context = FileManager.default.temporaryDirectory
            .appendingPathComponent("strudel-build-context-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: context, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: context) }

        let rejected = try BuildContextArchive.extract(archive, to: context)
        guard rejected.isEmpty else {
            throw DockerEngineError.invalidBuildContext(rejected)
        }

        try await buildKit.startIfNeeded()
        let result = try await buildKit.build(
            try BuildKitBuildRequest(
                contextDirectory: context,
                image: request.tag,
                dockerfile: request.dockerfile,
                buildArguments: request.buildArguments,
                target: request.target,
                noCache: request.noCache,
                cacheImports: request.cacheFrom,
                cacheExports: request.cacheTo
            )
        )
        do {
            let loaded = try await images.importDockerArchive(at: result.imageArchive)
            let image: ImageRecord
            if let matching = loaded.first(where: { $0.reference == request.tag.canonicalDockerReference() }) {
                image = matching
            } else if let first = loaded.first {
                image = try await images.tag(existing: first.reference, as: request.tag)
            } else {
                throw EngineImageStoreError.archiveContainsNoImage
            }
            try? await buildKit.discard(result)
            return DockerBuildProgress(
                stream: "Successfully built " + (image.digest ?? image.reference.rawValue) + "\n"
            )
        } catch {
            try? await buildKit.discard(result)
            throw error
        }
    }

    public func pruneBuildCache(
        _ request: BuildKitCachePruneRequest
    ) async throws -> DockerBuildPruneResponse {
        guard let buildKit else {
            throw DockerEngineError.buildKitUnavailable
        }
        try await buildKit.startIfNeeded()
        let result = try await buildKit.pruneCache(request)
        return DockerBuildPruneResponse(
            cachesDeleted: result.deletedCacheIDs.isEmpty ? nil : result.deletedCacheIDs,
            spaceReclaimed: result.spaceReclaimedBytes
        )
    }

    public func streamImageLoad(
        archive: URL,
        quiet: Bool,
        connection: HTTPConnection
    ) async throws -> HTTPResponse? {
        let loaded = try await images.importDockerArchive(at: archive)
        do {
            try connection.write(
                Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".utf8)
            )
            if !quiet {
                for image in loaded {
                    var body = try JSONEncoder().encode(
                        DockerImageLoadProgress(stream: "Loaded image: " + image.reference.rawValue + "\n")
                    )
                    body.append(0x0a)
                    try connection.write(Self.chunk(body))
                }
            }
            try connection.write(Data("0\r\n\r\n".utf8))
        } catch {
            // The archive is parsed before the response is written. Once the
            // streaming headers are out, a client disconnect is the only
            // expected write failure and no second HTTP response is valid.
        }
        return nil
    }

    public func listImages(_ request: DockerImageListRequest = DockerImageListRequest()) async throws -> [DockerImageSummary] {
        try request.validateForCurrentRuntime()
        return try await images.metadataList().map { metadata in
            let id = try imageDigest(for: metadata)
            let reference = try DockerImageReference(metadata.record.reference.rawValue)
            return DockerImageSummary(
                id: id,
                repoTags: [reference],
                created: Int64(metadata.record.createdAt.timeIntervalSince1970),
                size: metadata.descriptorSize,
                virtualSize: metadata.descriptorSize
            )
        }
    }

    public func inspectImage(_ rawReference: String) async throws -> DockerImageInspection {
        let reference = try DockerImageReference(rawReference)
        let metadata = try await imageMetadata(for: reference)
        let id = try imageDigest(for: metadata)
        let repoTag = try DockerImageReference(metadata.record.reference.rawValue)
        let layers = try metadata.layerDigests.map(DockerImageDigest.init)
        return DockerImageInspection(
            id: id,
            created: Self.format(metadata.record.createdAt),
            architecture: metadata.record.architecture.rawValue,
            os: "linux",
            repoTags: [repoTag],
            size: metadata.descriptorSize,
            virtualSize: metadata.descriptorSize,
            rootFS: DockerImageRootFS(layers: layers)
        )
    }

    public func tagImage(_ rawReference: String, request: DockerImageTagRequest) async throws {
        try request.validateForCurrentRuntime()
        let source = try DockerImageReference(rawReference)
        let destination = try DockerImageReference("\(request.repository.rawValue):\(request.tag.rawValue)")
        _ = try await images.tag(
            existing: ImageReference(source.rawValue),
            as: ImageReference(destination.rawValue)
        )
    }

    public func deleteImage(_ rawReference: String, force: Bool, noPrune: Bool) async throws -> DockerImageDeleteResponse {
        let reference = try DockerImageReference(rawReference)
        let request = DockerImageDeleteRequest(
            reference: reference,
            force: force,
            noPrune: noPrune
        )
        try request.validateForCurrentRuntime()
        _ = try await imageMetadata(for: reference)
        try await images.delete(ImageReference(reference.rawValue))
        return DockerImageDeleteResponse(deleted: reference)
    }

    private func imageMetadata(for reference: DockerImageReference) async throws -> EngineImageMetadata {
        let imageReference = ImageReference(reference.rawValue)
        guard let image = try await images.image(for: imageReference) else {
            throw DockerEngineError.imageNotFound(imageReference.canonicalDockerReference())
        }
        return try await images.metadata(for: image.reference)
    }

    private func imageDigest(for metadata: EngineImageMetadata) throws -> DockerImageDigest {
        guard let rawDigest = metadata.record.digest else {
            throw DockerEngineError.imageMetadataUnavailable(metadata.record.reference)
        }
        return try DockerImageDigest(rawDigest)
    }

    public func create(_ request: DockerContainerCreateRequest, requestedName: String?) async throws -> DockerContainerCreateResponse {
        try request.validateForCurrentRuntime()
        guard request.networkingConfig.count <= 1 else {
            throw DockerEngineError.multipleNetworkAttachmentsUnsupported
        }
        if let mode = request.networkMode, mode == "host" {
            throw DockerEngineError.unsupportedNetworkMode(mode)
        }

        // DO NOT REMOVE: this is the original native-vmnet gate. Uncomment it
        // only when the runtime below is backed by an authorized native
        // network, or replace it with the entitlement-free backend's contract.
        // guard request.publishedPorts.isEmpty else {
        //     throw DockerEngineError.publishedPortsRequireNetworkRuntime
        // }
        // guard request.networkMode == nil || request.networkMode?.isEmpty == true || request.networkMode == "default" || request.networkMode == "none" else {
        //     throw DockerEngineError.networkAttachmentRequiresNetworkRuntime
        // }

        let image = ImageReference(request.image).canonicalDockerReference()
        guard try await images.image(for: image) != nil else {
            throw DockerEngineError.imageNotFound(image)
        }
        let nativeImage = try await images.runtimeReference(for: image)
        let imageConfiguration = try await images.configuration(for: image)
        let command = (request.entrypoint ?? imageConfiguration.entrypoint) +
            (request.command ?? imageConfiguration.command)
        guard !command.isEmpty else {
            throw DockerEngineError.commandRequired(image)
        }
        let id = ContainerID(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        let name = try ContainerName(requestedName ?? "strudel-\(id.rawValue.prefix(12))")
        let mounts = try await runtimeMounts(for: request, containerID: id)
        let network: NetworkRecord?
        if request.networkMode == "none" {
            network = nil
        } else if let mode = request.networkMode, !mode.isEmpty, mode != "default", mode != "bridge" {
            network = try await networks.resolve(mode)
        } else if let configuredName = request.networkingConfig.keys.first,
                  let configuredNetwork = try? await networks.resolve(configuredName) {
            network = configuredNetwork
        } else {
            network = try await networks.ensureDefaultNetwork()
        }
        if let network {
            let endpoint = request.networkingConfig[network.name.rawValue] ?? request.networkingConfig.values.first
            let aliases = try endpoint?.aliases.map(NetworkName.init) ?? []
            let requestedAddress: IPv4Address? = if let rawAddress = endpoint?.ipv4Address, !rawAddress.isEmpty {
                try IPv4Address(rawAddress)
            } else {
                nil
            }
            try await networks.attach(
                containerID: id,
                containerName: name,
                aliases: aliases,
                requestedAddress: requestedAddress,
                to: network.id
            )
            if let updated = await networks.network(for: network.id) {
                try? await stateStore?.save(updated)
            }
        }
        let networkHostEntries: [RuntimeHostEntry] = if let network {
            await runtimeHostEntries(for: network)
        } else {
            []
        }
        let hostEntries = networkHostEntries + (try extraHostEntries(from: request.hostConfiguration.extraHosts))
        let resources = ContainerResourceConfiguration(
            memoryInBytes: request.hostConfiguration.memoryBytes.flatMap { $0 > 0 ? UInt64($0) : nil },
            cpus: request.hostConfiguration.nanoCPUs.flatMap { $0 > 0 ? max(1, Int($0 / 1_000_000_000)) : nil },
            nanoCPUs: request.hostConfiguration.nanoCPUs.flatMap { $0 > 0 ? $0 : nil }
        )
        let noNewPrivileges = request.hostConfiguration.securityOptions.contains { option in
            let normalized = option.lowercased().replacingOccurrences(of: "_", with: "-")
            return normalized == "no-new-privileges" || normalized == "no-new-privileges=true"
        }
        let record: ContainerRecord
        do {
            record = try await containers.create(
                id: id,
                name: name,
                image: image,
                labels: request.labels,
                command: command,
                io: ContainerIOConfiguration(terminal: request.tty, openStdin: request.openStdin),
                networking: network != nil,
                publishedPorts: request.publishedPorts,
                nativeImage: nativeImage,
                hostEntries: hostEntries,
                environment: request.environment,
                workingDirectory: request.workingDirectory,
                user: request.user,
                hostname: request.hostname,
                mounts: mounts,
                resources: resources,
                rootfsReadOnly: request.hostConfiguration.readOnlyRootfs,
                shmSizeInBytes: request.hostConfiguration.customSharedMemorySizeInBytes,
                sysctls: request.hostConfiguration.sysctls,
                capAdd: request.hostConfiguration.capAdd,
                capDrop: request.hostConfiguration.capDrop,
                noNewPrivileges: noNewPrivileges,
                initProcess: request.hostConfiguration.initProcess,
                dnsServers: request.hostConfiguration.dnsServers,
                dnsSearchDomains: request.hostConfiguration.dnsSearchDomains,
                dnsOptions: request.hostConfiguration.dnsOptions,
                logDriver: try request.hostConfiguration.logConfiguration.driver(),
                restartPolicy: try request.hostConfiguration.restartPolicy.configuration()
            )
        } catch {
            if let network { try? await networks.detach(containerID: id, from: network.id) }
            throw error
        }
        publishedPortRequests[id] = request.publishedPorts
        do {
            try await activatePublishedPorts(for: id)
        } catch {
            publishedPortRequests.removeValue(forKey: id)
            try? await containers.remove(.id(id), force: true)
            if let network { try? await networks.detach(containerID: id, from: network.id) }
            throw error
        }
        await events.publish(event(action: .create, record: record))
        try? await stateStore?.save(record)
        if let healthcheck = request.healthcheck, !healthcheck.isDisabled {
            healthChecks[id] = healthcheck
            healthStates[id] = ContainerHealthState(status: "starting")
        }
        return DockerContainerCreateResponse(id: record.id.rawValue)
    }

    public func start(_ identifier: String) async throws {
        let selector = try await selector(for: identifier)
        let record = try await containers.start(selector)
        do {
            try await activatePublishedPorts(for: record.id)
        } catch {
            _ = try? await containers.stop(selector)
            throw error
        }
        beginHealthcheck(for: record.id)
        try? await stateStore?.save(record)
        await events.publish(event(action: .start, record: record))
        observeContainerExit(for: record.id)
    }

    public func stop(_ identifier: String) async throws {
        let selector = try await selector(for: identifier)
        let record = try await containers.stop(selector)
        exitEventTasks.removeValue(forKey: record.id)?.cancel()
        await deactivatePublishedPorts(for: record.id)
        healthTasks.removeValue(forKey: record.id)?.cancel()
        healthStates[record.id] = ContainerHealthState(status: "none")
        try? await stateStore?.save(record)
        await events.publish(event(action: .stop, record: record))
    }

    public func restart(_ identifier: String) async throws {
        let selector = try await selector(for: identifier)
        let existing = try await containers.inspect(selector)
        exitEventTasks.removeValue(forKey: existing.id)?.cancel()
        await deactivatePublishedPorts(for: existing.id)
        healthTasks.removeValue(forKey: existing.id)?.cancel()
        let record = try await containers.restart(selector)
        do {
            try await activatePublishedPorts(for: record.id)
        } catch {
            _ = try? await containers.stop(selector)
            throw error
        }
        beginHealthcheck(for: record.id)
        try? await stateStore?.save(record)
        await events.publish(event(action: .stop, record: record))
        await events.publish(event(action: .start, record: record))
        observeContainerExit(for: record.id)
    }

    public func update(
        _ identifier: String,
        request: DockerContainerUpdateRequest
    ) async throws -> DockerContainerUpdateResponse {
        let fixedResources = Self.requestedFixedResources(request)
        guard request.restartPolicy != nil || !fixedResources.isEmpty else {
            throw DockerEngineError.nothingToUpdate
        }
        if request.restartPolicy == nil, !fixedResources.isEmpty {
            throw DockerEngineError.fixedResources(fixedResources)
        }

        var warnings: [String] = []
        if let restartPolicy = request.restartPolicy {
            let record = try await containers.updateRestartPolicy(
                try restartPolicy.configuration(),
                for: try await selector(for: identifier)
            )
            try? await stateStore?.save(record)
            await events.publish(event(action: .update, record: record))
        }
        if !fixedResources.isEmpty {
            warnings.append(
                "Ignored \(fixedResources.joined(separator: ", ")): VM resources are fixed at create time"
            )
        }
        return DockerContainerUpdateResponse(warnings: warnings)
    }

    public func kill(_ identifier: String, signal: DockerSignal) async throws {
        try await containers.signal(signal.rawValue, to: try await selector(for: identifier))
    }

    public func resize(_ identifier: String, size: RuntimeTerminalSize) async throws {
        try await containers.resize(size, for: try await selector(for: identifier))
    }

    public func resizeExec(_ id: String, size: RuntimeTerminalSize) async throws {
        try await containers.resizeExec(ExecID(id), to: size)
    }

    public func remove(_ identifier: String, force: Bool) async throws {
        let selector = try await selector(for: identifier)
        let record = try await containers.inspect(selector)
        exitEventTasks.removeValue(forKey: record.id)?.cancel()
        await deactivatePublishedPorts(for: record.id)
        healthTasks.removeValue(forKey: record.id)?.cancel()
        healthChecks.removeValue(forKey: record.id)
        healthStates.removeValue(forKey: record.id)
        previousStatistics.removeValue(forKey: record.id)
        try await containers.remove(selector, force: force)
        if let stateStore {
            try? await stateStore.delete(ContainerRecord.self, for: record.id)
        }
        publishedPortRequests.removeValue(forKey: record.id)
        for network in await networks.allNetworks() where network.attachments[record.id] != nil {
            try? await networks.detach(containerID: record.id, from: network.id)
            if let updated = await networks.network(for: network.id) {
                try? await stateStore?.save(updated)
            }
        }
        await events.publish(event(action: .destroy, record: record))
    }

    public func eventStream() async -> AsyncStream<EngineEvent> {
        await events.subscribe()
    }

    /// Runtime exit is asynchronous relative to Docker's `/start` response.
    /// Publishing `die` here gives Compose the lifecycle signal it uses for
    /// `up --abort-on-container-exit`, while explicit `/stop` remains a
    /// distinct Docker `stop` transition.
    private func observeContainerExit(for id: ContainerID) {
        exitEventTasks.removeValue(forKey: id)?.cancel()
        let containers = containers
        exitEventTasks[id] = Task { [weak self] in
            do {
                _ = try await containers.output(for: .id(id))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.recordContainerExit(id)
        }
    }

    private func recordContainerExit(_ id: ContainerID) async {
        exitEventTasks.removeValue(forKey: id)
        guard let record = try? await containers.inspect(.id(id)) else { return }
        await deactivatePublishedPorts(for: id)
        healthTasks.removeValue(forKey: id)?.cancel()
        healthStates[id] = ContainerHealthState(status: "none")
        try? await stateStore?.save(record)
        await events.publish(event(action: .die, record: record))
    }

    private func event(action: EngineEventAction, record: ContainerRecord) -> EngineEvent {
        var attributes = record.labels
        attributes["name"] = record.name.rawValue
        attributes["image"] = record.image.rawValue
        return EngineEvent(action: action, containerID: record.id, attributes: attributes)
    }

    public func streamEvents(on connection: HTTPConnection) async -> HTTPResponse? {
        let stream = await eventStream()
        do {
            try connection.write(Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".utf8))
            for await event in stream {
                var body = try JSONEncoder().encode(event)
                body.append(0x0a)
                try connection.write(Self.chunk(body))
            }
            try connection.write(Data("0\r\n\r\n".utf8))
        } catch {
            // The client closing a streaming events connection is normal.
        }
        return nil
    }

    public func createExec(_ identifier: String, request: DockerExecCreateRequest) async throws -> DockerExecCreateResponse {
        guard !request.command.isEmpty else {
            throw DockerEngineError.invalidRequest
        }
        let id = ExecID(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        try await containers.createExec(
            id: id,
            in: try await selector(for: identifier),
            command: request.command,
            io: ContainerIOConfiguration(terminal: request.tty, openStdin: request.attachStdin)
        )
        return DockerExecCreateResponse(id: id.rawValue)
    }

    public func startExec(_ id: String, connection: HTTPConnection) async -> HTTPResponse? {
        let execID = ExecID(id)
        let io: ContainerIOConfiguration
        do {
            io = try await containers.execIOConfiguration(for: execID)
            try await containers.startExec(execID)
        } catch {
            return dockerResponse(for: error)
        }
        do {
            try connection.write(Data(Self.attachUpgrade.utf8))
            let inputTask: Task<Void, Never>? = if io.openStdin {
                Self.forwardExecStdin(connection: connection, id: execID, containers: containers)
            } else { nil }
            defer { inputTask?.cancel() }
            let output = try await containers.execOutputStream(for: execID)
            for await chunk in output {
                try connection.write(io.terminal ? chunk.data : DockerLogFrame(stream: chunk.dockerStream, payload: chunk.data).encoded())
            }
        } catch {}
        return nil
    }

    public func inspectExec(_ id: String) async throws -> DockerExecInspection {
        let exec = try await containers.inspectExec(ExecID(id))
        return DockerExecInspection(
            id: exec.id.rawValue,
            running: exec.running,
            exitCode: exec.exitCode ?? 0,
            processConfig: DockerExecProcessConfig(
                entrypoint: exec.command.first ?? "",
                arguments: Array(exec.command.dropFirst()),
                tty: exec.io.terminal
            )
        )
    }

    /// Implements Docker's non-TTY attach stream over an already upgraded
    /// connection. M2 uses it for `docker run`; M3 extends the same session
    /// with incremental output, stdin, TTY, and resize support.
    public func attach(_ identifier: String, connection: HTTPConnection) async -> HTTPResponse? {
        let selector: ContainerSelector
        let io: ContainerIOConfiguration
        do {
            selector = try await self.selector(for: identifier)
            io = try await containers.ioConfiguration(for: selector)
        } catch {
            return dockerResponse(for: error)
        }

        do {
            try connection.write(Data(Self.attachUpgrade.utf8))
            let stdinTask: Task<Void, Never>? = if io.openStdin {
                Self.forwardAttachStdin(
                    connection: connection,
                    selector: selector,
                    containers: containers
                )
            } else {
                nil
            }
            defer { stdinTask?.cancel() }
            let output = try await containers.outputStream(for: selector)
            for await chunk in output {
                let data = io.terminal ? chunk.data : DockerLogFrame(stream: chunk.dockerStream, payload: chunk.data).encoded()
                try connection.write(data)
            }
        } catch {
            // Once the HTTP upgrade is acknowledged, a Docker client expects
            // a raw stream. Closing it is the only valid failure signal; a
            // second HTTP response would corrupt that stream.
        }
        return nil
    }

    public func wait(_ identifier: String) async throws -> DockerContainerWaitResponse {
        let selector = try await selector(for: identifier)
        let output = try await containers.output(for: selector)
        return DockerContainerWaitResponse(statusCode: output.exitCode)
    }

    /// Acknowledge Docker's `/wait` request before the container exits. The
    /// Docker client deliberately waits for these headers before it calls
    /// `/start`, which prevents a create → wait → start deadlock.
    public func streamWait(_ identifier: String, connection: HTTPConnection) async -> HTTPResponse? {
        let selector: ContainerSelector
        do {
            selector = try await self.selector(for: identifier)
        } catch {
            return dockerResponse(for: error)
        }

        do {
            try connection.write(Data(Self.waitResponseHeader.utf8))
            let output = try await containers.output(for: selector)
            let body = try JSONEncoder().encode(DockerContainerWaitResponse(statusCode: output.exitCode))
            try connection.write(Self.chunk(body))
            try connection.write(Data("0\r\n\r\n".utf8))
        } catch {
            // `/wait` has already acknowledged its headers. As with an
            // upgraded attach stream, terminate the connection instead of
            // appending an invalid second HTTP envelope.
        }
        return nil
    }

    /// Streams Docker's multiplexed log frames over a chunked HTTP body. A
    /// non-following client receives the captured history; a following client
    /// remains subscribed until the native process exits.
    public func streamLogs(
        _ identifier: String,
        request: DockerLogsRequest,
        connection: HTTPConnection
    ) async -> HTTPResponse? {
        let selector: ContainerSelector
        let io: ContainerIOConfiguration
        do {
            selector = try await self.selector(for: identifier)
            io = try await containers.ioConfiguration(for: selector)
        } catch {
            return dockerResponse(for: error)
        }

        do {
            try connection.write(Data(Self.logsResponseHeader.utf8))
            let snapshot = try await containers.outputSnapshot(for: selector)
            let backlog = Self.filteredLogs(snapshot, request: request)
            if request.follow {
                for chunk in backlog {
                    try connection.write(Self.chunk(Self.encodedLogChunk(chunk, io: io, timestamps: request.timestamps)))
                }
                let output = try await containers.outputStream(for: selector)
                var skippedHistory = 0
                for await chunk in output {
                    if skippedHistory < snapshot.count {
                        skippedHistory += 1
                        continue
                    }
                    guard Self.includeLogChunk(chunk, request: request) else { continue }
                    let bytes = Self.encodedLogChunk(chunk, io: io, timestamps: request.timestamps)
                    try connection.write(Self.chunk(bytes))
                }
            } else {
                for chunk in backlog {
                    let bytes = Self.encodedLogChunk(chunk, io: io, timestamps: request.timestamps)
                    try connection.write(Self.chunk(bytes))
                }
            }
            try connection.write(Data("0\r\n\r\n".utf8))
        } catch {
            // The response headers already identify this as a Docker stream;
            // terminate on transport/runtime failure rather than corrupt it.
        }
        return nil
    }

    static func includeLogChunk(_ chunk: ProcessOutputChunk, request: DockerLogsRequest) -> Bool {
        switch chunk.stream {
        case .stdout where !request.stdout, .stderr where !request.stderr:
            return false
        default: break
        }
        if let since = request.since, chunk.timestamp < since { return false }
        if let until = request.until, chunk.timestamp > until { return false }
        return true
    }

    static func filteredLogs(
        _ chunks: [ProcessOutputChunk],
        request: DockerLogsRequest
    ) -> [ProcessOutputChunk] {
        let filtered = chunks.filter { includeLogChunk($0, request: request) }
        guard let tail = request.tail else { return filtered }
        guard tail > 0 else { return [] }
        var lines: [(ProcessOutputChunk, Data)] = []
        for chunk in filtered {
            let pieces = chunk.data.split(separator: 10, omittingEmptySubsequences: false)
            for (index, piece) in pieces.enumerated() {
                if piece.isEmpty && index == pieces.count - 1 { continue }
                var data = Data(piece)
                if index < pieces.count - 1 { data.append(10) }
                lines.append((chunk, data))
            }
        }
        return lines.suffix(tail).map { ProcessOutputChunk(stream: $0.0.stream, data: $0.1, timestamp: $0.0.timestamp) }
    }

    static func encodedLogChunk(
        _ chunk: ProcessOutputChunk,
        io: ContainerIOConfiguration,
        timestamps: Bool
    ) -> Data {
        var data = chunk.data
        if timestamps {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let prefix = Data((formatter.string(from: chunk.timestamp) + " ").utf8)
            data = prefix + data
        }
        if io.terminal { return data }
        return DockerLogFrame(stream: chunk.dockerStream, payload: data).encoded()
    }

    public func inspect(_ identifier: String) async throws -> DockerContainerInspection {
        let selector = try await selector(for: identifier)
        let record = try await containers.inspect(selector)
        return inspection(
            from: record,
            health: healthStates[record.id],
            networkSettings: await networkSettings(for: record.id)
        )
    }

    public func statistics(_ identifier: String) async throws -> DockerContainerStats {
        let selector = try await selector(for: identifier)
        let record = try await containers.inspect(selector)
        let current = try await containers.statistics(for: selector)
        let previous = previousStatistics[record.id]
        previousStatistics[record.id] = current
        return Self.dockerStatistics(current: current, previous: previous)
    }

    public func streamStatistics(
        _ identifier: String,
        stream: Bool,
        connection: HTTPConnection
    ) async -> HTTPResponse? {
        guard stream else {
            do {
                return .json(value: try await statistics(identifier))
            } catch {
                return dockerResponse(for: error)
            }
        }

        do {
            try connection.write(Data(Self.statsResponseHeader.utf8))
            while !Task.isCancelled {
                let body = try JSONEncoder().encode(try await statistics(identifier))
                try connection.write(Self.chunk(body))
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        } catch is CancellationError {
            // The client closed a long-lived stats stream.
        } catch {
            // The streaming response has already been acknowledged.
        }
        return nil
    }

    public func list(includeStopped: Bool) async -> [DockerContainerSummary] {
        var summaries: [DockerContainerSummary] = []
        for record in await containers.list(includeStopped: includeStopped) {
            summaries.append(
                summary(
                    from: record,
                    networkSettings: await networkSettings(for: record.id)
                )
            )
        }
        return summaries
    }

    private func selector(for identifier: String) async throws -> ContainerSelector {
        try await containers.selector(matching: identifier)
    }

    private static func requestedFixedResources(_ request: DockerContainerUpdateRequest) -> [String] {
        var fields: [String] = []
        if request.memoryBytes != nil { fields.append("Memory") }
        if request.memorySwapBytes != nil { fields.append("MemorySwap") }
        if request.memoryReservationBytes != nil { fields.append("MemoryReservation") }
        if request.nanoCPUs != nil { fields.append("NanoCpus") }
        if request.cpuShares != nil { fields.append("CpuShares") }
        if request.cpuPeriod != nil { fields.append("CpuPeriod") }
        if request.cpuQuota != nil { fields.append("CpuQuota") }
        if request.cpusetCPUs != nil { fields.append("CpusetCpus") }
        if request.pidsLimit != nil { fields.append("PidsLimit") }
        if request.blkioWeight != nil { fields.append("BlkioWeight") }
        return fields
    }

    private func beginHealthcheck(for id: ContainerID) {
        guard let check = healthChecks[id], !check.command.isEmpty else { return }
        healthTasks[id]?.cancel()
        healthTasks[id] = Task { [weak self] in
            do {
                if check.startPeriodNanoseconds > 0 {
                    try await Task.sleep(nanoseconds: check.startPeriodNanoseconds)
                }
                while !Task.isCancelled {
                    let exitCode = try await self?.containers.runHealthcheck(check.command, for: .id(id))
                    await self?.recordHealthResult(for: id, exitCode: exitCode ?? 1)
                    try await Task.sleep(nanoseconds: check.intervalNanoseconds)
                }
            } catch is CancellationError {
                return
            } catch {
                await self?.recordHealthResult(for: id, exitCode: 1)
            }
        }
    }

    private func recordHealthResult(for id: ContainerID, exitCode: Int32) {
        var state = healthStates[id] ?? ContainerHealthState(status: "starting")
        if exitCode == 0 {
            state.status = "healthy"
            state.failingStreak = 0
        } else {
            state.failingStreak += 1
            state.status = "unhealthy"
        }
        healthStates[id] = state
    }

    private func runtimeMounts(
        for request: DockerContainerCreateRequest,
        containerID: ContainerID
    ) async throws -> [RuntimeMount] {
        var mounts: [RuntimeMount] = []
        var destinations = Set<String>()

        func append(_ mount: RuntimeMount) throws {
            guard destinations.insert(mount.destination).inserted else {
                throw DockerEngineError.invalidMount(mount.destination)
            }
            mounts.append(mount)
        }

        for rawBind in request.binds {
            let components = rawBind.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard components.count == 2 || components.count == 3 else {
                throw DockerEngineError.invalidMount(rawBind)
            }
            let source = String(components[0])
            let destination = try ContainerPath(String(components[1]))
            let options = components.count == 3 ? String(components[2]).split(separator: ",").map(String.init) : []
            guard options.allSatisfy({ $0 == "ro" || $0 == "rw" }) else {
                throw DockerEngineError.invalidMount(rawBind)
            }
            let readOnly = options.contains("ro")
            if source.hasPrefix("/") {
                let bind = try await volumes.bindMount(
                    source: HostPath(path: source),
                    destination: destination,
                    readOnly: readOnly
                )
                try bind.validateSource()
                try append(RuntimeMount(source: bind.source.url, destination: bind.destination.rawValue, readOnly: bind.readOnly))
            } else {
                let name = try LocalVolumeName(source)
                let volume = try await volumes.ensure(name: name)
                try append(RuntimeMount(source: volume.mountPath.url, destination: destination.rawValue, readOnly: readOnly))
            }
        }

        for mount in request.mounts {
            let destination = try ContainerPath(mount.target)
            switch mount.type {
            case .tmpfs:
                var options: [String] = []
                if let size = mount.tmpfsSizeBytes, size > 0 {
                    options.append("size=\((size + 1023) / 1024)k")
                }
                if let mode = mount.tmpfsMode {
                    options.append("mode=\(String(mode, radix: 8))")
                }
                try append(.tmpfs(destination: destination.rawValue, options: options))
            case .bind:
                guard mount.source.hasPrefix("/") else {
                    throw DockerEngineError.invalidMount(mount.source)
                }
                let bind = try await volumes.bindMount(
                    source: HostPath(path: mount.source),
                    destination: destination,
                    readOnly: mount.readOnly
                )
                try bind.validateSource()
                try append(RuntimeMount(source: bind.source.url, destination: bind.destination.rawValue, readOnly: bind.readOnly))
            case .volume:
                let name: LocalVolumeName
                if mount.source.isEmpty {
                    name = try LocalVolumeName(
                        "anonymous-" + String(containerID.rawValue.prefix(12)) + "-" + UUID().uuidString.prefix(8).lowercased()
                    )
                } else {
                    name = try LocalVolumeName(mount.source)
                }
                let volume = try await volumes.ensure(name: name)
                try append(RuntimeMount(source: volume.mountPath.url, destination: destination.rawValue, readOnly: mount.readOnly))
            }
        }
        for (rawDestination, rawOptions) in request.hostConfiguration.tmpfs.sorted(by: { $0.key < $1.key }) {
            let destination = try ContainerPath(rawDestination)
            let options = rawOptions.split(separator: ",", omittingEmptySubsequences: true).map(String.init)
            try append(.tmpfs(destination: destination.rawValue, options: options))
        }
        return mounts
    }

    private func extraHostEntries(from rawEntries: [String]) throws -> [RuntimeHostEntry] {
        try rawEntries.map { rawEntry in
            let components = rawEntry.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard components.count == 2,
                  !components[0].isEmpty,
                  let address = try? IPv4Address(String(components[1])) else {
                throw DockerEngineError.invalidExtraHost(rawEntry)
            }
            return RuntimeHostEntry(address: address, hostnames: [String(components[0])])
        }
    }

    private func activatePublishedPorts(for id: ContainerID) async throws {
        guard let requests = publishedPortRequests[id], !requests.isEmpty else { return }
        if await containers.publishesPortsNatively() {
            activePublishedPorts[id] = requests
            return
        }
        guard let endpoint = try await containers.networkEndpoint(for: .id(id)) else {
            throw DockerEngineError.publishedPortsRequireNetworkingDataPlane
        }
        var active: [PublishedPort] = []
        do {
            for request in requests {
                active.append(try await portForwarder.publish(request, to: endpoint.address))
            }
        } catch {
            for port in active { await portForwarder.unpublish(port) }
            throw error
        }
        activePublishedPorts[id] = active
    }

    private func runtimeHostEntries(for network: NetworkRecord) async -> [RuntimeHostEntry] {
        var entries: [RuntimeHostEntry] = []
        for attachment in network.attachments.values {
            guard let endpoint = try? await containers.networkEndpoint(for: .id(attachment.containerID)) else { continue }
            entries.append(
                RuntimeHostEntry(
                    address: endpoint.address,
                    hostnames: [attachment.containerName.rawValue] + attachment.aliases.map(\.rawValue)
                )
            )
        }
        return entries
    }

    private func deactivatePublishedPorts(for id: ContainerID) async {
        for port in activePublishedPorts.removeValue(forKey: id) ?? [] {
            await portForwarder.unpublish(port)
        }
    }

    private func networkSummary(from record: NetworkRecord) -> DockerNetworkSummary {
        DockerNetworkSummary(
            name: record.name.rawValue,
            id: record.id.rawValue,
            created: Self.format(record.createdAt),
            ipam: DockerNetworkIPAMResponse(
                configurations: [
                    DockerNetworkIPAMConfigurationResponse(
                        subnet: record.subnet.description,
                        gateway: record.subnet.gateway.description,
                        ipRange: record.allocationSubnet?.description,
                        auxiliaryAddresses: record.auxiliaryAddresses.mapValues(\.description).merging(
                            Dictionary(uniqueKeysWithValues: record.reservedAddresses.map {
                                ("reserved-\($0.description)", $0.description)
                            })
                        ) { existing, _ in existing }
                    )
                ]
            ),
            labels: record.labels.values
        )
    }

    private func networkConfiguration(from request: DockerNetworkCreateRequest) throws -> NetworkConfiguration {
        guard request.driver == nil || request.driver?.isEmpty == true || request.driver == "bridge" else {
            throw DockerEngineError.unsupportedNetworkDriver(request.driver ?? "")
        }
        guard request.enableIPv4 else {
            throw DockerEngineError.unsupportedNetworkFeature(.ipv4Disabled)
        }
        guard !request.enableIPv6 else {
            throw DockerEngineError.unsupportedNetworkFeature(.ipv6)
        }
        guard !request.internalNetwork else {
            throw DockerEngineError.unsupportedNetworkFeature(.internalNetwork)
        }
        guard !request.attachable else {
            throw DockerEngineError.unsupportedNetworkFeature(.attachable)
        }
        guard !request.ingress else {
            throw DockerEngineError.unsupportedNetworkFeature(.ingress)
        }
        guard !request.configOnly else {
            throw DockerEngineError.unsupportedNetworkFeature(.configOnly)
        }
        guard request.options.isEmpty else {
            throw DockerEngineError.unsupportedNetworkFeature(.driverOptions)
        }

        let subnet: IPv4Subnet?
        if let ipam = request.ipam {
            guard ipam.driver == nil || ipam.driver?.isEmpty == true || ipam.driver == "default" else {
                throw DockerEngineError.unsupportedNetworkIPAMDriver(ipam.driver ?? "")
            }
            guard ipam.configurations.count <= 1 else {
                throw DockerEngineError.invalidNetworkConfiguration
            }
            if let configuration = ipam.configurations.first {
                guard let cidr = configuration.subnet else {
                    throw DockerEngineError.invalidNetworkConfiguration
                }
                let parsedSubnet = try IPv4Subnet(cidr: cidr)
                let allocationSubnet = try configuration.ipRange.map(IPv4Subnet.init(cidr:))
                let auxiliaryAddresses = try configuration.auxiliaryAddresses.mapValues(IPv4Address.init)
                if let rawGateway = configuration.gateway {
                    guard try IPv4Address(rawGateway) == parsedSubnet.gateway else {
                        throw DockerEngineError.invalidNetworkConfiguration
                    }
                }
                return NetworkConfiguration(
                    name: try NetworkName(request.name),
                    subnet: parsedSubnet,
                    allocationSubnet: allocationSubnet,
                    reservedAddresses: [],
                    auxiliaryAddresses: auxiliaryAddresses,
                    labels: NetworkLabels(request.labels)
                )
            } else {
                subnet = nil
            }
        } else {
            subnet = nil
        }

        return NetworkConfiguration(
            name: try NetworkName(request.name),
            subnet: subnet,
            allocationSubnet: nil,
            reservedAddresses: [],
            auxiliaryAddresses: [:],
            labels: NetworkLabels(request.labels)
        )
    }

    private func summary(
        from record: ContainerRecord,
        networkSettings: DockerContainerNetworkSettings
    ) -> DockerContainerSummary {
        DockerContainerSummary(
            id: record.id.rawValue,
            names: ["/\(record.name.rawValue)"],
            image: record.image.rawValue,
            command: record.command.joined(separator: " "),
            created: Int64(record.createdAt.timeIntervalSince1970),
            state: record.state.rawValue,
            status: status(for: record),
            labels: record.labels,
            networkSettings: networkSettings
        )
    }

    private func inspection(
        from record: ContainerRecord,
        health: ContainerHealthState?,
        networkSettings: DockerContainerNetworkSettings
    ) -> DockerContainerInspection {
        DockerContainerInspection(
            id: record.id.rawValue,
            name: "/\(record.name.rawValue)",
            created: Self.format(record.createdAt),
            path: record.command[0],
            arguments: Array(record.command.dropFirst()),
            image: record.image.rawValue,
            state: DockerContainerState(
                status: record.state.rawValue,
                running: record.state == .running,
                paused: record.state == .paused,
                restarting: record.state == .restarting,
                dead: record.state == .dead,
                exitCode: record.exitCode ?? 0,
                startedAt: record.startedAt.map(Self.format) ?? Self.zeroTimestamp,
                finishedAt: record.finishedAt.map(Self.format) ?? Self.zeroTimestamp,
                health: health.map { DockerContainerHealth(status: $0.status, failingStreak: $0.failingStreak) }
            ),
            config: DockerContainerConfig(
                image: record.image.rawValue,
                command: record.command,
                entrypoint: [],
                tty: record.io.terminal,
                openStdin: record.io.openStdin,
                labels: record.labels
            ),
            hostConfiguration: DockerContainerHostConfiguration(
                memory: Int64(record.runtimeConfiguration.resources.memoryInBytes ?? 0),
                nanoCPUs: record.runtimeConfiguration.resources.nanoCPUs ?? 0,
                shmSize: Int64(record.runtimeConfiguration.shmSizeInBytes ?? 64 * 1024 * 1024),
                readOnlyRootfs: record.runtimeConfiguration.rootfsReadOnly,
                sysctls: record.runtimeConfiguration.sysctls,
                capAdd: record.runtimeConfiguration.capAdd,
                capDrop: record.runtimeConfiguration.capDrop,
                securityOptions: record.runtimeConfiguration.noNewPrivileges ? ["no-new-privileges"] : [],
                initProcess: record.runtimeConfiguration.initProcess,
                tmpfs: Dictionary(uniqueKeysWithValues: record.runtimeConfiguration.mounts.compactMap { mount in
                    guard mount.kind == .tmpfs, mount.destinationPath != "/dev/shm" else { return nil }
                    return (mount.destinationPath, mount.options.joined(separator: ","))
                }),
                logConfiguration: DockerLogConfiguration(
                    type: record.runtimeConfiguration.logDriver == .none ? "none" : "json-file"
                ),
                restartPolicy: DockerRestartPolicy(
                    name: record.runtimeConfiguration.restartPolicy.name.dockerName,
                    maximumRetryCount: record.runtimeConfiguration.restartPolicy.maximumRetryCount
                )
            ),
            networkSettings: networkSettings
        )
    }

    private func networkSettings(for containerID: ContainerID) async -> DockerContainerNetworkSettings {
        var endpoints: [String: DockerContainerNetworkEndpoint] = [:]
        for network in await networks.allNetworks() {
            guard let attachment = network.attachments[containerID] else { continue }
            endpoints[network.name.rawValue] = DockerContainerNetworkEndpoint(
                networkID: network.id.rawValue,
                endpointID: containerID.rawValue,
                gateway: network.subnet.gateway.description,
                ipAddress: attachment.ipv4Address.description,
                ipPrefixLength: Int(network.subnet.prefixLength),
                aliases: attachment.aliases.map(\.rawValue)
            )
        }
        return DockerContainerNetworkSettings(networks: endpoints)
    }

    private func status(for record: ContainerRecord) -> String {
        switch record.state {
        case .created: "Created"
        case .running: "Up"
        case .paused: "Up (Paused)"
        case .restarting: "Restarting"
        case .exited: "Exited (\(record.exitCode ?? 0))"
        case .dead: "Dead"
        }
    }

    private static func dockerStatistics(
        current: RuntimeStatistics,
        previous: RuntimeStatistics?
    ) -> DockerContainerStats {
        let now = format(Date())
        let memory = current.memory.map {
            DockerMemoryStats(
                usage: $0.usageBytes,
                maxUsage: $0.usageBytes,
                limit: $0.limitBytes,
                stats: DockerMemoryCounters(cache: $0.cacheBytes)
            )
        } ?? DockerMemoryStats(
            usage: 0,
            maxUsage: 0,
            limit: 0,
            stats: DockerMemoryCounters(cache: 0)
        )
        let blockIO = current.blockIO.map {
            DockerBlockIOStats(
                readBytes: $0.readBytes,
                writeBytes: $0.writeBytes,
                readOperations: $0.readOperations,
                writeOperations: $0.writeOperations
            )
        } ?? DockerBlockIOStats(readBytes: 0, writeBytes: 0, readOperations: 0, writeOperations: 0)
        let networks = Dictionary(uniqueKeysWithValues: current.networks.map {
            (
                $0.interface,
                DockerNetworkStats(
                    receivedBytes: $0.receivedBytes,
                    receivedPackets: $0.receivedPackets,
                    receivedErrors: $0.receivedErrors,
                    transmittedBytes: $0.transmittedBytes,
                    transmittedPackets: $0.transmittedPackets,
                    transmittedErrors: $0.transmittedErrors
                )
            )
        })
        let pids = current.process.map {
            DockerPidsStats(current: $0.current, limit: $0.limit)
        } ?? DockerPidsStats(current: 0, limit: 0)
        return DockerContainerStats(
            read: now,
            preread: now,
            pidsStats: pids,
            blockIOStats: blockIO,
            cpuStats: cpuStatistics(current.cpu),
            preCPUStats: cpuStatistics(previous?.cpu),
            memoryStats: memory,
            networks: networks
        )
    }

    private static func cpuStatistics(_ cpu: RuntimeCPUStatistics?) -> DockerCPUStats {
        guard let cpu else {
            return DockerCPUStats(
                usage: DockerCPUUsage(totalUsage: 0, userUsage: 0, systemUsage: 0),
                systemCPUUsage: 0,
                onlineCPUs: 1,
                throttling: DockerCPUThrottling(periods: 0, throttledPeriods: 0, throttledTime: 0)
            )
        }
        return DockerCPUStats(
            usage: DockerCPUUsage(
                totalUsage: cpu.usageUsec.multipliedReportingOverflow(by: 1_000).partialValue,
                userUsage: cpu.userUsec.multipliedReportingOverflow(by: 1_000).partialValue,
                systemUsage: cpu.systemUsec.multipliedReportingOverflow(by: 1_000).partialValue
            ),
            systemCPUUsage: 0,
            onlineCPUs: 1,
            throttling: DockerCPUThrottling(
                periods: cpu.throttlingPeriods,
                throttledPeriods: cpu.throttledPeriods,
                throttledTime: cpu.throttledTimeUsec.multipliedReportingOverflow(by: 1_000).partialValue
            )
        )
    }

    private static func apply(tag: String?, to reference: String) -> String {
        guard let tag, !tag.isEmpty, !reference.contains("@"), !reference.lastPathComponentContainsTag else {
            return reference
        }
        return "\(reference):\(tag)"
    }

    private static let zeroTimestamp = "0001-01-01T00:00:00Z"
    private static let attachUpgrade = "HTTP/1.1 101 UPGRADED\r\n" +
        "Content-Type: application/vnd.docker.multiplexed-stream\r\n" +
        "Connection: Upgrade\r\n" +
        "Upgrade: tcp\r\n\r\n"
    private static let waitResponseHeader = "HTTP/1.1 200 OK\r\n" +
        "Content-Type: application/json\r\n" +
        "Transfer-Encoding: chunked\r\n" +
        "Connection: close\r\n\r\n"
    private static let logsResponseHeader = "HTTP/1.1 200 OK\r\n" +
        "Content-Type: application/vnd.docker.multiplexed-stream\r\n" +
        "Transfer-Encoding: chunked\r\n" +
        "Connection: close\r\n\r\n"
    private static let statsResponseHeader = "HTTP/1.1 200 OK\r\n" +
        "Content-Type: application/json\r\n" +
        "Transfer-Encoding: chunked\r\n" +
        "Connection: close\r\n\r\n"

    private static func chunk(_ body: Data) -> Data {
        var result = Data(String(body.count, radix: 16).utf8)
        result.append(contentsOf: Data("\r\n".utf8))
        result.append(body)
        result.append(contentsOf: Data("\r\n".utf8))
        return result
    }

    private static func forwardAttachStdin(
        connection: HTTPConnection,
        selector: ContainerSelector,
        containers: EngineContainerManager
    ) -> Task<Void, Never> {
        Task.detached {
            do {
                while let data = try connection.read() {
                    if !data.isEmpty {
                        // Docker's attach protocol multiplexes output only;
                        // stdin is always forwarded as raw bytes, whether or
                        // not the container has a TTY.
                        try await containers.writeStdin(data, to: selector)
                    }
                }
                try await containers.closeStdin(for: selector)
            } catch {
                // The attach peer owns the socket lifetime. A disconnect is a
                // normal stdin close and must not turn into a second HTTP
                // response after the connection was upgraded.
                try? await containers.closeStdin(for: selector)
            }
        }
    }

    private static func forwardExecStdin(
        connection: HTTPConnection,
        id: ExecID,
        containers: EngineContainerManager
    ) -> Task<Void, Never> {
        Task.detached {
            do {
                while let data = try connection.read() {
                    if !data.isEmpty { try await containers.writeExecStdin(data, to: id) }
                }
                try await containers.closeExecStdin(for: id)
            } catch {
                try? await containers.closeExecStdin(for: id)
            }
        }
    }

    private static func format(_ date: Date) -> String {
        date.ISO8601Format()
    }
}

private extension ProcessOutputChunk {
    var dockerStream: DockerLogFrame.Stream {
        switch stream {
        case .stdout: .stdout
        case .stderr: .stderr
        }
    }
}

private struct NetworkConfiguration: Sendable {
    let name: NetworkName
    let subnet: IPv4Subnet?
    let allocationSubnet: IPv4Subnet?
    let reservedAddresses: Set<IPv4Address>
    let auxiliaryAddresses: [String: IPv4Address]
    let labels: NetworkLabels
}

private struct ContainerHealthState: Sendable {
    var status: String
    var failingStreak: Int

    init(status: String, failingStreak: Int = 0) {
        self.status = status
        self.failingStreak = failingStreak
    }
}

public enum DockerEngineError: Error, Sendable {
    case imageNotFound(ImageReference)
    case imageMetadataUnavailable(ImageReference)
    case commandRequired(ImageReference)
    case buildKitUnavailable
    case invalidBuildContext([String])
    case invalidRequest
    case unsupportedNetworkDriver(String)
    case unsupportedNetworkIPAMDriver(String)
    case unsupportedNetworkFeature(DockerNetworkFeature)
    case invalidNetworkConfiguration
    case unsupportedNetworkMode(String)
    case multipleNetworkAttachmentsUnsupported
    case publishedPortsRequireNetworkingDataPlane
    case invalidMount(String)
    case unsupportedMountType(DockerMountType)
    case invalidExtraHost(String)
    case fixedResources([String])
    case nothingToUpdate

    // DO NOT REMOVE: retained names for the original native-vmnet gate.
    // case publishedPortsRequireNetworkRuntime
    // case networkAttachmentRequiresNetworkRuntime
}

public enum DockerNetworkFeature: Sendable, Equatable {
    case ipv4Disabled
    case ipv6
    case internalNetwork
    case attachable
    case ingress
    case configOnly
    case driverOptions
    case ipRangeOrAuxiliaryAddress
}

public enum DockerSignal: Sendable, Equatable {
    case hangup
    case interrupt
    case quit
    case kill
    case terminate

    init(_ value: String?) throws {
        switch value?.uppercased() ?? "KILL" {
        case "SIGHUP", "HUP", "1": self = .hangup
        case "SIGINT", "INT", "2": self = .interrupt
        case "SIGQUIT", "QUIT", "3": self = .quit
        case "SIGKILL", "KILL", "9": self = .kill
        case "SIGTERM", "TERM", "15": self = .terminate
        default: throw DockerEngineError.invalidRequest
        }
    }

    var rawValue: Int32 {
        switch self {
        case .hangup: 1
        case .interrupt: 2
        case .quit: 3
        case .kill: 9
        case .terminate: 15
        }
    }
}

public enum DockerEngineRoutes {
    public static func register(on router: Router, engine: DockerEngine) async {
        await router.register(method: .post, path: "/networks/create") { request in
            do {
                let create = try JSONDecoder().decode(DockerNetworkCreateRequest.self, from: request.body)
                return .json(status: 201, value: try await engine.createNetwork(create))
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .get, path: "/networks") { _ in
            .json(value: await engine.listNetworks())
        }
        await router.register(method: .get, path: "/networks/{id}") { request in
            do {
                return .json(value: try await engine.inspectNetwork(request.pathParameters["id"]!))
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .delete, path: "/networks/{id}") { request in
            do {
                try await engine.removeNetwork(request.pathParameters["id"]!)
                return HTTPResponse(statusCode: 204)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/networks/{id}/connect") { request in
            do {
                let connect = try JSONDecoder().decode(DockerNetworkConnectRequest.self, from: request.body)
                try await engine.connectNetwork(request.pathParameters["id"]!, request: connect)
                return HTTPResponse(statusCode: 200)
            } catch { return dockerResponse(for: error) }
        }
        await router.register(method: .post, path: "/networks/{id}/disconnect") { request in
            do {
                let disconnect = try JSONDecoder().decode(DockerNetworkDisconnectRequest.self, from: request.body)
                try await engine.disconnectNetwork(request.pathParameters["id"]!, request: disconnect)
                return HTTPResponse(statusCode: 200)
            } catch { return dockerResponse(for: error) }
        }
        await router.register(method: .get, path: "/volumes") { _ in
            do {
                return .json(value: try await engine.listVolumes())
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/volumes/create") { request in
            do {
                let create = try JSONDecoder().decode(DockerVolumeCreateRequest.self, from: request.body)
                return .json(status: 201, value: try await engine.createVolume(create))
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .get, path: "/volumes/{name...}") { request in
            do {
                return .json(value: try await engine.inspectVolume(request.pathParameters["name"]!))
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .delete, path: "/volumes/{name...}") { request in
            do {
                try await engine.removeVolume(request.pathParameters["name"]!)
                return HTTPResponse(statusCode: 204)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/build") { request in
            do {
                guard request.bodyFile != nil || !request.body.isEmpty else {
                    throw DockerBuildAPIError.contextArchiveRequiresBuildKit
                }
                let rawTag = request.queryValue(named: "t")
                guard let rawTag, !rawTag.isEmpty else {
                    throw DockerBuildAPIError.missingTag
                }
                guard let tag = try? DockerImageReference(rawTag) else {
                    throw DockerBuildAPIError.invalidTag(rawTag)
                }
                let archive: URL
                var temporaryArchive: URL?
                if let bodyFile = request.bodyFile {
                    archive = bodyFile
                } else {
                    archive = FileManager.default.temporaryDirectory
                        .appendingPathComponent("strudel-build-archive-" + UUID().uuidString + ".tar")
                    try request.body.write(to: archive, options: .atomic)
                    temporaryArchive = archive
                }
                defer {
                    if let temporaryArchive {
                        try? FileManager.default.removeItem(at: temporaryArchive)
                    }
                }
                return .json(
                    value: try await engine.build(
                        try request.buildRequest(tag: ImageReference(tag.rawValue)),
                        archive: archive
                    )
                )
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/build/prune") { request in
            do {
                return .json(value: try await engine.pruneBuildCache(request.buildPruneRequest()))
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/images/create") { request in
            do {
                let create = try request.imageCreateRequest()
                let progress = try await engine.pull(create)
                return .json(value: progress)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .get, path: "/images/json") { request in
            do {
                return .json(value: try await engine.listImages(request.imageListRequest()))
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .get, path: "/images/{name...}/json") { request in
            do {
                return .json(value: try await engine.inspectImage(request.pathParameters["name"]!))
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/images/{name...}/tag") { request in
            do {
                let source = try DockerImageReference(request.pathParameters["name"]!)
                let repository = try DockerImageRepository(request.queryValue(named: "repo") ?? "")
                let tag = try DockerImageTag(request.queryValue(named: "tag") ?? "latest")
                try await engine.tagImage(
                    source.rawValue,
                    request: DockerImageTagRequest(
                        source: source,
                        repository: repository,
                        tag: tag,
                        force: request.boolQueryValue(named: "force")
                    )
                )
                return HTTPResponse(statusCode: 201)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .delete, path: "/images/{name...}") { request in
            do {
                let response = try await engine.deleteImage(
                    request.pathParameters["name"]!,
                    force: request.boolQueryValue(named: "force"),
                    noPrune: request.boolQueryValue(named: "noprune")
                )
                return .json(value: [response])
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/images/get") { request in
            do {
                let references = try request.queryValue(named: "names").map { raw in
                    try raw.split(separator: ",").map { try DockerImageReference(String($0)) }
                } ?? []
                let archive = try request.queryValue(named: "mediaType").map(DockerImageMediaType.init)
                    .map(DockerImageArchiveFormat.init(mediaType:)) ?? .dockerSaveTar
                try DockerImageGetRequest(references: references, archiveFormat: archive).validateForCurrentRuntime()
                return .json(value: DockerError("image export is not available"))
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.registerStreaming(method: .post, path: "/images/load") { request, connection in
            do {
                guard request.bodyFile != nil || !request.body.isEmpty else {
                    throw DockerImageAPIError.invalidArchiveContentType
                }
                guard let rawMediaType = request.headers["content-type"] else {
                    throw DockerImageAPIError.invalidArchiveContentType
                }
                let archive = DockerImageArchiveFormat(mediaType: try DockerImageMediaType(rawMediaType.split(separator: ";", maxSplits: 1).first.map(String.init) ?? rawMediaType))
                try DockerImageLoadRequest(archiveFormat: archive).validateForCurrentRuntime()
                let archiveURL: URL
                var temporaryArchive: URL?
                if let bodyFile = request.bodyFile {
                    archiveURL = bodyFile
                } else {
                    archiveURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("strudel-image-load-" + UUID().uuidString + ".tar")
                    try request.body.write(to: archiveURL, options: .atomic)
                    temporaryArchive = archiveURL
                }
                defer {
                    if let temporaryArchive {
                        try? FileManager.default.removeItem(at: temporaryArchive)
                    }
                }
                return try await engine.streamImageLoad(
                    archive: archiveURL,
                    quiet: request.boolQueryValue(named: "quiet"),
                    connection: connection
                )
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/containers/create") { request in
            do {
                let create = try JSONDecoder().decode(DockerContainerCreateRequest.self, from: request.body)
                let response = try await engine.create(create, requestedName: request.queryValue(named: "name"))
                return .json(status: 201, value: response)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/containers/{id}/start") { request in
            do {
                try await engine.start(request.pathParameters["id"]!)
                return HTTPResponse(statusCode: 204)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.registerStreaming(method: .post, path: "/containers/{id}/attach") { request, connection in
            await engine.attach(request.pathParameters["id"]!, connection: connection)
        }
        await router.register(method: .post, path: "/containers/{id}/exec") { request in
            do {
                let exec = try JSONDecoder().decode(DockerExecCreateRequest.self, from: request.body)
                return .json(status: 201, value: try await engine.createExec(request.pathParameters["id"]!, request: exec))
            } catch { return dockerResponse(for: error) }
        }
        await router.registerStreaming(method: .post, path: "/exec/{id}/start") { request, connection in
            await engine.startExec(request.pathParameters["id"]!, connection: connection)
        }
        await router.register(method: .get, path: "/exec/{id}/json") { request in
            do { return .json(value: try await engine.inspectExec(request.pathParameters["id"]!)) }
            catch { return dockerResponse(for: error) }
        }
        await router.register(method: .post, path: "/exec/{id}/resize") { request in
            do {
                try await engine.resizeExec(request.pathParameters["id"]!, size: try request.terminalSize())
                return HTTPResponse(statusCode: 201)
            } catch { return dockerResponse(for: error) }
        }
        await router.register(method: .post, path: "/containers/{id}/stop") { request in
            do {
                try await engine.stop(request.pathParameters["id"]!)
                return HTTPResponse(statusCode: 204)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/containers/{id}/restart") { request in
            do {
                try await engine.restart(request.pathParameters["id"]!)
                return HTTPResponse(statusCode: 204)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/containers/{id}/update") { request in
            do {
                let update = try JSONDecoder().decode(DockerContainerUpdateRequest.self, from: request.body)
                return .json(value: try await engine.update(request.pathParameters["id"]!, request: update))
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/containers/{id}/kill") { request in
            do {
                try await engine.kill(
                    request.pathParameters["id"]!,
                    signal: try DockerSignal(request.queryValue(named: "signal"))
                )
                return HTTPResponse(statusCode: 204)
            } catch { return dockerResponse(for: error) }
        }
        await router.register(method: .post, path: "/containers/{id}/resize") { request in
            do {
                try await engine.resize(request.pathParameters["id"]!, size: try request.terminalSize())
                return HTTPResponse(statusCode: 201)
            } catch { return dockerResponse(for: error) }
        }
        await router.registerStreaming(method: .post, path: "/containers/{id}/wait") { request, connection in
            await engine.streamWait(request.pathParameters["id"]!, connection: connection)
        }
        await router.registerStreaming(method: .get, path: "/containers/{id}/logs") { request, connection in
            do {
                let logs = try DockerLogsRequest(queryItems: request.queryItems)
                return await engine.streamLogs(
                    request.pathParameters["id"]!,
                    request: logs,
                    connection: connection
                )
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .delete, path: "/containers/{id}") { request in
            do {
                try await engine.remove(request.pathParameters["id"]!, force: request.boolQueryValue(named: "force"))
                return HTTPResponse(statusCode: 204)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .get, path: "/containers/{id}/json") { request in
            do {
                return .json(value: try await engine.inspect(request.pathParameters["id"]!))
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.registerStreaming(method: .get, path: "/containers/{id}/stats") { request, connection in
            await engine.streamStatistics(
                request.pathParameters["id"]!,
                stream: request.queryValue(named: "stream").map {
                    $0 == "1" || $0.caseInsensitiveCompare("true") == .orderedSame
                } ?? true,
                connection: connection
            )
        }
        await router.register(method: .get, path: "/containers/json") { request in
            .json(value: await engine.list(includeStopped: request.boolQueryValue(named: "all")))
        }
        await router.registerStreaming(method: .get, path: "/events") { _, connection in
            await engine.streamEvents(on: connection)
        }
    }

}

private extension HTTPRequest {
    func buildRequest(tag: ImageReference) throws -> DockerBuildRequest {
        let dockerfile: BuildKitDockerfilePath
        do {
            dockerfile = try BuildKitDockerfilePath(queryValue(named: "dockerfile") ?? "Dockerfile")
        } catch {
            throw DockerBuildAPIError.invalidDockerfile(queryValue(named: "dockerfile") ?? "")
        }

        var buildArguments: [String: String] = [:]
        if let rawBuildArguments = queryValue(named: "buildargs"), !rawBuildArguments.isEmpty {
            guard let data = rawBuildArguments.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String: String?].self, from: data) else {
                throw DockerBuildAPIError.invalidBuildArguments
            }
            for (name, value) in decoded {
                if let value {
                    buildArguments[name] = value
                }
            }
        }

        let request = DockerBuildRequest(
            tag: tag,
            dockerfile: dockerfile,
            buildArguments: buildArguments,
            target: queryValue(named: "target").flatMap { $0.isEmpty ? nil : $0 },
            noCache: boolQueryValue(named: "nocache"),
            cacheFrom: try cacheReferences(named: "cachefrom"),
            cacheTo: try cacheReferences(named: "cacheto")
        )
        try request.validateForCurrentRuntime()
        return request
    }

    func queryValue(named name: String) -> String? {
        queryItems.first(where: { $0.name == name })?.value
    }

    func boolQueryValue(named name: String) -> Bool {
        guard let value = queryValue(named: name) else { return false }
        return value == "1" || value.caseInsensitiveCompare("true") == .orderedSame
    }

    func cacheReferences(named name: String) throws -> [String] {
        guard let rawValue = queryValue(named: name), !rawValue.isEmpty, rawValue != "null" else {
            return []
        }
        guard let data = rawValue.data(using: .utf8),
              let references = try? JSONDecoder().decode([String].self, from: data) else {
            throw DockerBuildAPIError.invalidCacheReference
        }
        // Compose serializes an empty cache entry when no cache exporter is
        // configured. It has no Docker/BuildKit meaning, so remove only that
        // sentinel; malformed and NUL-bearing references remain explicit
        // request errors at `DockerBuildRequest` validation.
        return references.filter { !$0.isEmpty }
    }

    func buildPruneRequest() throws -> BuildKitCachePruneRequest {
        let rawFilters = queryValue(named: "filters")
        let filters: [String: [String]]
        if let rawFilters, !rawFilters.isEmpty {
            guard let data = rawFilters.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) else {
                throw DockerBuildAPIError.invalidBuildPruneRequest
            }
            filters = decoded
        } else {
            filters = [:]
        }
        do {
            return try BuildKitCachePruneRequest(
                all: boolQueryValue(named: "all"),
                keepStorageBytes: try byteQueryValue(named: "keep-storage"),
                reservedSpaceBytes: try byteQueryValue(named: "reserved-space"),
                maxUsedSpaceBytes: try byteQueryValue(named: "max-used-space"),
                minFreeSpaceBytes: try byteQueryValue(named: "min-free-space"),
                filters: filters
            )
        } catch {
            throw DockerBuildAPIError.invalidBuildPruneRequest
        }
    }

    private func byteQueryValue(named name: String) throws -> Int64? {
        guard let rawValue = queryValue(named: name), !rawValue.isEmpty else {
            return nil
        }
        if let bytes = Int64(rawValue) {
            return bytes
        }
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let suffixes: [(String, Double)] = [
            ("tib", 1_099_511_627_776), ("gib", 1_073_741_824),
            ("mib", 1_048_576), ("kib", 1_024),
            ("tb", 1_000_000_000_000), ("gb", 1_000_000_000),
            ("mb", 1_000_000), ("kb", 1_000),
            ("t", 1_000_000_000_000), ("g", 1_000_000_000),
            ("m", 1_000_000), ("k", 1_000)
        ]
        for (suffix, multiplier) in suffixes where normalized.hasSuffix(suffix) {
            let number = String(normalized.dropLast(suffix.count))
            guard let value = Double(number), value >= 0,
                  value * multiplier <= Double(Int64.max) else {
                throw DockerBuildAPIError.invalidBuildPruneRequest
            }
            return Int64(value * multiplier)
        }
        throw DockerBuildAPIError.invalidBuildPruneRequest
    }

    func terminalSize() throws -> RuntimeTerminalSize {
        guard let columns = queryValue(named: "w").flatMap(UInt16.init),
              let rows = queryValue(named: "h").flatMap(UInt16.init) else {
            throw DockerEngineError.invalidRequest
        }
        return RuntimeTerminalSize(columns: columns, rows: rows)
    }

    func imageCreateRequest() throws -> DockerImageCreateRequest {
        let fromImage = try queryValue(named: "fromImage").map(DockerImageReference.init)
        let tag = try queryValue(named: "tag").map(DockerImageTag.init)
        let platform = try queryValue(named: "platform").map(DockerImagePlatform.init)
        let source: DockerImageCreateSource
        switch queryValue(named: "fromSrc") {
        case nil, "":
            source = .registry
        case "-":
            source = .clientArchive
        case let rawValue?:
            guard let url = URL(string: rawValue),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                throw DockerImageAPIError.invalidCreateSource(rawValue)
            }
            source = .remoteURL(url)
        }

        let registryAuth: DockerRegistryAuth? = if let rawAuth = headers["x-registry-auth"] {
            try DockerRegistryAuth(rawAuth)
        } else {
            nil
        }
        return DockerImageCreateRequest(
            fromImage: fromImage,
            tag: tag,
            platform: platform,
            source: source,
            registryAuth: registryAuth
        )
    }

    func imageListRequest() throws -> DockerImageListRequest {
        let filters: DockerImageListFilters
        if let rawFilters = queryValue(named: "filters"), !rawFilters.isEmpty {
            guard let data = rawFilters.data(using: .utf8) else {
                throw DockerEngineError.invalidRequest
            }
            filters = try JSONDecoder().decode(DockerImageListFilters.self, from: data)
        } else {
            filters = DockerImageListFilters()
        }
        return DockerImageListRequest(
            all: boolQueryValue(named: "all"),
            filters: filters,
            sharedSize: boolQueryValue(named: "shared-size"),
            digests: boolQueryValue(named: "digests")
        )
    }
}

private func dockerResponse(for error: Error) -> HTTPResponse {
    switch error {
    case let error as DockerBuildAPIError:
        let status = error == .contextArchiveRequiresBuildKit ? 501 : 400
        return .json(status: status, value: DockerError(error.message))
    case let error as DockerImageAPIError:
        return .json(status: 400, value: DockerError(error.message))
    case DockerEngineError.buildKitUnavailable:
        return .json(status: 501, value: DockerError("Dockerfile builds require a running BuildKit backend"))
    case DockerEngineError.invalidBuildContext(let paths):
        return .json(
            status: 400,
            value: DockerError("build context contains rejected paths: " + paths.joined(separator: ", "))
        )
    case let error as BuildKitError:
        switch error {
        case .buildUnavailable:
            return .json(status: 501, value: DockerError("Dockerfile builds require a running BuildKit backend"))
        case .runtimeUnavailable:
            return .json(status: 503, value: DockerError("BuildKit guest runtime is unavailable"))
        case .transportUnavailable:
            return .json(status: 503, value: DockerError("BuildKit transport is unavailable"))
        default:
            return .json(status: 500, value: DockerError("BuildKit build failed"))
        }
    case EngineImageStoreError.invalidArchiveURL, EngineImageStoreError.archiveContainsNoImage:
        return .json(status: 500, value: DockerError("BuildKit produced an invalid OCI image archive"))
    case EngineImageStoreError.archiveContainsRejectedPaths(let paths):
        return .json(
            status: 400,
            value: DockerError("BuildKit produced an unsafe OCI image archive: " + paths.joined(separator: ", "))
        )
    case EngineImageStoreError.archiveUnsupportedPlatform:
        return .json(status: 400, value: DockerError("image archive is not linux/arm64"))
    case EngineImageStoreError.nativeSDKUnavailable:
        return .json(status: 503, value: DockerError("smolvm native image runtime is unavailable"))
    case DockerEngineError.imageNotFound(let image):
        return .json(status: 404, value: DockerError("No such image: \(image.rawValue)"))
    case DockerEngineError.imageMetadataUnavailable(let image):
        return .json(status: 500, value: DockerError("image metadata is unavailable for \(image.rawValue)"))
    case DockerEngineError.commandRequired(let image):
        return .json(status: 400, value: DockerError("No command specified for image \(image.rawValue)"))
    case EngineContainerManagerError.notFound:
        return .json(status: 404, value: DockerError("No such container"))
    case EngineContainerManagerError.runningContainerCannotBeRemoved:
        return .json(status: 409, value: DockerError("cannot remove a running container"))
    case EngineContainerManagerError.notRunning:
        return .json(status: 304, value: DockerError("container is not running"))
    case NetworkManagerError.notFound:
        return .json(status: 404, value: DockerError("network not found"))
    case NetworkManagerError.nameInUse:
        return .json(status: 409, value: DockerError("network name is already in use"))
    case NetworkManagerError.subnetOverlaps:
        return .json(status: 409, value: DockerError("network subnet overlaps an existing network"))
    case NetworkManagerError.hasAttachments:
        return .json(status: 403, value: DockerError("network has active endpoints"))
    case NetworkManagerError.ambiguousIDPrefix:
        return .json(status: 400, value: DockerError("network identifier is ambiguous"))
    case NetworkManagerError.identifierInUse:
        return .json(status: 409, value: DockerError("network identifier is already in use"))
    case NetworkAttachmentError.alreadyAttached, NetworkAttachmentError.addressInUse,
         NetworkAttachmentError.addressOutsideSubnet, NetworkAttachmentError.duplicateAlias:
        return .json(status: 409, value: DockerError("network endpoint conflicts with an existing attachment"))
    case NetworkAttachmentError.notAttached:
        return .json(status: 404, value: DockerError("network endpoint is not attached"))
    case DockerEngineError.unsupportedNetworkDriver(let driver):
        return .json(status: 400, value: DockerError("network driver \(driver) is not supported"))
    case DockerEngineError.unsupportedNetworkIPAMDriver(let driver):
        return .json(status: 400, value: DockerError("IPAM driver \(driver) is not supported"))
    case DockerEngineError.unsupportedNetworkFeature(let feature):
        return .json(status: 400, value: DockerError("network feature \(feature.message) is not supported"))
    case DockerEngineError.invalidNetworkConfiguration, NetworkNameError.invalid, IPv4AddressError.invalid, IPv4SubnetError.invalid, IPv4SubnetError.hostBitsSet:
        return .json(status: 400, value: DockerError("invalid network configuration"))
    case NetworkRecordError.allocationRangeOutsideSubnet,
         NetworkRecordError.reservedAddressOutsideSubnet:
        return .json(status: 400, value: DockerError("invalid network IPAM configuration"))
    case DockerEngineError.unsupportedNetworkMode(let mode):
        return .json(status: 400, value: DockerError("network mode " + mode + " is not supported"))
    case DockerEngineError.multipleNetworkAttachmentsUnsupported:
        return .json(status: 400, value: DockerError("multiple network attachments are not supported for one container"))
    case DockerEngineError.publishedPortsRequireNetworkingDataPlane:
        return .json(status: 400, value: DockerError("published ports require a runtime networking data plane"))
    case DockerEngineError.invalidMount(let mount):
        return .json(status: 400, value: DockerError("invalid mount: " + mount))
    case DockerEngineError.unsupportedMountType(let type):
        return .json(status: 400, value: DockerError("mount type " + type.rawValue + " is not supported"))
    case DockerEngineError.invalidExtraHost(let host):
        return .json(status: 400, value: DockerError("invalid extra host: " + host))
    case DockerEngineError.fixedResources(let fields):
        return .json(
            status: 400,
            value: DockerError("Cannot update \(fields.joined(separator: ", ")): VM resources are fixed at create time")
        )
    case DockerEngineError.nothingToUpdate:
        return .json(status: 400, value: DockerError("Nothing to update"))
    case let error as DockerVolumeAPIError:
        switch error {
        case .unsupportedDriver(let driver):
            return .json(status: 400, value: DockerError("volume driver " + driver + " is not supported"))
        }
    case VolumeManagerError.notFound:
        return .json(status: 404, value: DockerError("volume not found"))
    case VolumeManagerError.nameInUse:
        return .json(status: 409, value: DockerError("volume name is already in use"))
    case VolumeManagerError.driverMismatch:
        return .json(status: 409, value: DockerError("volume driver does not match existing volume"))
    case LocalVolumeNameError.empty, LocalVolumeNameError.invalid, LocalVolumeNameError.tooLong,
         HostPathError.notAFileURL, HostPathError.notAbsolute, HostPathError.containsNUL,
         ContainerPathError.empty, ContainerPathError.notAbsolute, ContainerPathError.containsNUL,
         ContainerPathError.escapesRoot, BindMountError.sourceNotFound:
        return .json(status: 400, value: DockerError("invalid volume or mount path"))
    case PortForwarderError.unsupportedTransport(let transport):
        return .json(status: 400, value: DockerError("published transport " + transport.rawValue + " is not supported"))
    case PortForwarderError.hostPortInUse(let port):
        return .json(status: 409, value: DockerError("port " + String(port) + " is already allocated"))
    case PortForwarderError.invalidContainerPort, PortForwarderError.listenerDidNotBind:
        return .json(status: 400, value: DockerError("invalid published port"))
    case let error as DockerContainerAPIError:
        return .json(status: 400, value: DockerError(error.message))
    case let error as SmolVMRuntimeError:
        // Runtime option validation is a client-visible contract failure, not
        // an Engine fault. Preserve its precise capability name so Docker
        // clients (notably Compose) can report an actionable create error.
        return .json(status: 400, value: DockerError(error.localizedDescription))
    case let error as SmolVMNativeError:
        switch error {
        case .unavailable:
            return .json(status: 503, value: DockerError(error.localizedDescription))
        case .unsupported:
            return .json(status: 400, value: DockerError(error.localizedDescription))
        case .failed:
            return .json(status: 500, value: DockerError(error.localizedDescription))
        }
    default:
        return .json(status: 500, value: DockerError("internal engine error"))
    }
}

private extension DockerNetworkFeature {
    var message: String {
        switch self {
        case .ipv4Disabled: "disabled IPv4"
        case .ipv6: "IPv6"
        case .internalNetwork: "internal network"
        case .attachable: "attachable network"
        case .ingress: "ingress network"
        case .configOnly: "config-only network"
        case .driverOptions: "driver options"
        case .ipRangeOrAuxiliaryAddress: "IP range or auxiliary addresses"
        }
    }
}

private extension String {
    var lastPathComponentContainsTag: Bool {
        let lastComponent = split(separator: "/", omittingEmptySubsequences: false).last ?? ""
        return lastComponent.contains(":")
    }
}

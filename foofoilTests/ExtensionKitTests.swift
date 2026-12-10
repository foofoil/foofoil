//  ExtensionKitTests.swift
//  foofoilTests
//
//  Created by tolg on 2026/8/25.

import AppKit
import AVFAudio
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import foofoil
import FoofoilExtensionKit

@MainActor
@Suite(.sharedApplicationState, .serialized)
struct ExtensionKitTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("foofoil-extension-kit-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func validatesManifestFixtureAndNegotiatesHighestCommonAPI() throws {
        let url = try #require(ExtensionKitResources.fixture(named: "TestExtensionManifest"))
        let manifest = try ExtensionManifestValidator.decodeAndValidate(Data(contentsOf: url))

        #expect(manifest.id == LocalTestExtension.identifier)
        #expect(manifest.providers.map(\.id) == ["test.content", "test.audio-enhancer"])
        #expect(manifest.providers.last?.contentFamily == .audio)
        #expect(manifest.capabilities.map(\.id).contains(ExtensionCapabilityIdentifier.navigator))
        #expect(ExtensionAPI.negotiate(with: manifest.extensionAPI) == 1)

        let incompatibleURL = try #require(ExtensionKitResources.fixture(named: "IncompatibleExtensionManifest"))
        #expect(throws: ExtensionManifestError.incompatibleAPI) {
            try ExtensionManifestValidator.decodeAndValidate(Data(contentsOf: incompatibleURL))
        }
    }

    @Test func extensionAudioFormatsJoinTheBuiltInAudioList() throws {
        let provider = ExtensionAudioListTestProvider()
        ExtensionHost.shared.resolver.register(provider)
        defer { ExtensionHost.shared.resolver.unregister(providerID: provider.descriptor.id) }

        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pcm = directory.appendingPathComponent("one.mp3")
        let dsd = directory.appendingPathComponent("two.dsf")
        let dff = directory.appendingPathComponent("three.dff")
        try Data().write(to: pcm)
        try Data().write(to: dsd)
        try Data().write(to: dff)

        #expect(FileListGrouper.classify(url: pcm) == .listable(.audio))
        #expect(FileListGrouper.classify(url: dsd) == .listable(.audio))
        #expect(FileListGrouper.classify(url: dff) == .listable(.audio))
        let group = try #require(FileListGrouper.groups(from: [pcm, dsd, dff]).first)
        #expect(group.kind == .listable(.audio))
        #expect(group.urls == [pcm, dsd, dff])

        let state = AppState()
        let current = state.makeFileListItem(url: pcm)
        state.fileList = FileListState(kind: .audio, items: [current], currentID: current.id)
        #expect(state.appendToFileList(urls: [dsd, dff]).isEmpty)
        #expect(state.fileList?.items.map(\.url) == [pcm, dsd, dff])
        #expect(state.navigatorContributions.first?.id == AppState.fileListNavigatorID)
    }

    @Test func appendingToSingleHiFiFileKeepsThePlayingFileFirst() throws {
        let provider = ExtensionAudioListTestProvider()
        ExtensionHost.shared.resolver.register(provider)
        defer { ExtensionHost.shared.resolver.unregister(providerID: provider.descriptor.id) }

        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let current = directory.appendingPathComponent("playing.dsf")
        let incoming = directory.appendingPathComponent("next.dff")
        try Data().write(to: current)
        try Data().write(to: incoming)

        let state = AppState()
        state.extensionSession = ContentSession(
            extensionID: nil,
            providerID: provider.descriptor.id,
            request: .singleFile(.init(url: current)),
            presentation: .text(titleKey: "Hi-Fi", body: current.lastPathComponent),
            capabilities: [.init(declaration: .init(id: ExtensionCapabilityIdentifier.mediaTransport, scope: .session), state: .active)],
            mediaPlayback: .init(state: .playing, position: 1, duration: 10, isSeekable: true)
        )
        state.originalImageName = current.lastPathComponent
        state.sourceFingerprint = AppState.localSourceFingerprint(for: current)

        #expect(state.appendToFileList(urls: [incoming]).isEmpty)
        #expect(state.fileList?.items.map(\.url) == [current, incoming])
        #expect(state.fileList?.currentItem?.url == current)
    }

    @Test func mediaTrackActivationPreservesUserPlaybackIntent() {
        let state = AppState()
        #expect(state.resumesMediaPlaybackOnActivation)

        let session = ContentSession(
            extensionID: nil,
            providerID: "audio.hifi",
            request: .singleFile(.init(url: URL(fileURLWithPath: "/tmp/one.dsf"))),
            presentation: .text(titleKey: "Hi-Fi", body: "one.dsf"),
            mediaPlayback: .init(state: .paused, position: 0, duration: 10, isSeekable: true)
        )
        let controller = ExtensionAudioPlaybackController(appState: state, session: session)

        controller.pause()
        #expect(state.resumesMediaPlaybackOnActivation == false)
        state.isMediaPlaying = false
        controller.stopOutput()
        #expect(state.resumesMediaPlaybackOnActivation == false)

        controller.play()
        #expect(state.resumesMediaPlaybackOnActivation)
        state.isMediaPlaying = false
        controller.stopOutput()
        #expect(state.resumesMediaPlaybackOnActivation)
    }

    @Test func builtInAudioListActionsWinWhileAnExtensionTrackIsActive() {
        let state = AppState()
        let contribution = NavigatorContribution(
            id: AppState.fileListNavigatorID,
            titleLocalizationKey: "Audio List",
            style: .flat,
            items: [NavigatorItem(id: "one", title: "One", isCurrent: true)],
            selectedItemIDs: ["one"],
            allowedActions: [.activate]
        )
        state.builtInNavigatorContributions = [contribution]
        var handled = false
        state.builtInNavigatorActionHandler = { _ in handled = true }
        state.extensionSession = ContentSession(
            extensionID: nil,
            providerID: "audio.hifi",
            request: .singleFile(.init(url: URL(fileURLWithPath: "/tmp/one.dsf"))),
            presentation: .text(titleKey: "Hi-Fi", body: "one.dsf")
        )

        state.performNavigatorAction(NavigatorAction(
            contributionID: AppState.fileListNavigatorID,
            kind: .activate,
            itemIDs: ["one"]
        ))
        #expect(handled)
    }

    @Test func clearingExtensionSessionProvidesACompletedReleaseBarrier() async throws {
        let provider = DelayedCloseTestProvider()
        ExtensionHost.shared.resolver.register(provider)
        defer { ExtensionHost.shared.resolver.unregister(providerID: provider.descriptor.id) }

        let state = AppState()
        state.extensionSession = ContentSession(
            extensionID: provider.descriptor.extensionID,
            providerID: provider.descriptor.id,
            request: .singleFile(.init(url: URL(fileURLWithPath: "/tmp/release.dsf"))),
            presentation: .text(titleKey: "Test", body: "DSD")
        )

        state.extensionSession = nil
        #expect(provider.didClose == false)
        _ = await state.extensionSessionCloseTask?.value
        #expect(provider.didClose)
    }

    @Test func abiV1HeaderAndLoaderKeepVersionedBoundary() throws {
        #expect(FOOFOIL_EXTENSION_API_V1 == ExtensionAPI.v1)
        #expect(MemoryLayout<FoofoilExtensionInterfaceV1>.size > MemoryLayout<UInt32>.size)

        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundleURL = directory.appendingPathComponent("Test.foofoilextension", isDirectory: true)
        let resourcesURL = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": LocalTestExtension.identifier,
            "CFBundleName": "Test Extension",
            "CFBundlePackageType": "BNDL",
            "CFBundleVersion": "1",
            "FoofoilExtensionExecutionModel": "xpcService"
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: bundleURL.appendingPathComponent("Contents/Info.plist"))
        try JSONEncoder().encode(LocalTestExtension.manifest)
            .write(to: resourcesURL.appendingPathComponent("ExtensionManifest.json"))

        let loader = ExtensionLoader(requireSignature: false)
        let loaded = try loader.loadBundle(at: bundleURL)
        #expect(loaded.manifest.id == LocalTestExtension.identifier)
        #expect(loaded.negotiatedAPI == ExtensionAPI.v1)
        #expect(loaded.executionModel == .xpcService)
        #expect(loader.discover(in: directory).count == 1)
    }

    @Test func rejectsOverrideWithoutFallbackAndDuplicateCapability() {
        let invalidOverride = ExtensionManifest(
            id: "app.foofoil.extension.invalid",
            name: "Invalid",
            version: "1.0.0",
            extensionAPI: .init(min: 1, max: 1),
            system: .init(minMacOS: "15.0", architectures: [LocalTestExtension.currentArchitecture]),
            providers: [
                .init(
                    id: "invalid.override",
                    role: .override,
                    contentTypes: [.init(extensions: ["mp3"], strategy: .fileExtension)]
                )
            ],
            capabilities: []
        )
        #expect(throws: ExtensionManifestError.invalidProvider("invalid.override")) {
            try ExtensionManifestValidator.validate(invalidOverride)
        }

        let duplicateCapability = ExtensionManifest(
            id: "app.foofoil.extension.invalid",
            name: "Invalid",
            version: "1.0.0",
            extensionAPI: .init(min: 1, max: 1),
            system: .init(minMacOS: "15.0", architectures: [LocalTestExtension.currentArchitecture]),
            providers: [],
            capabilities: [
                .init(id: "ui.commands", scope: .presentation),
                .init(id: "ui.commands", scope: .presentation)
            ]
        )
        #expect(throws: ExtensionManifestError.duplicateCapability("ui.commands")) {
            try ExtensionManifestValidator.validate(duplicateCapability)
        }
    }

    @Test func contentRequestRoundTripsAllV1KindsAndBookmarks() throws {
        let bookmark = Data([1, 2, 3, 4])
        let first = ExtensionResource(url: URL(fileURLWithPath: "/tmp/one.foo"), securityScopedBookmark: bookmark)
        let second = ExtensionResource(url: URL(fileURLWithPath: "/tmp/two.foo"))
        let requests: [ContentRequest] = [
            .singleFile(first),
            .fileCollection([first, second]),
            .restoredSession(extensionID: LocalTestExtension.identifier, stateReference: "state-1")
        ]

        for request in requests {
            let encoded = try JSONEncoder().encode(request)
            #expect(try JSONDecoder().decode(ContentRequest.self, from: encoded) == request)
        }
    }

    @Test func capabilityNegotiationChecksContractScopeVersionAndDependencies() {
        let declarations: [ExtensionCapabilityDeclaration] = [
            .init(id: ExtensionCapabilityIdentifier.commandProvider, scope: .presentation),
            .init(id: ExtensionCapabilityIdentifier.navigator, scope: .presentation),
            .init(
                id: ExtensionCapabilityIdentifier.visualization,
                scope: .session,
                dependencies: [ExtensionCapabilityIdentifier.commandProvider]
            ),
            .init(id: ExtensionCapabilityIdentifier.audioEffects, contractVersion: 2, scope: .session),
            .init(id: "future.unknown", scope: .session)
        ]
        let result = CapabilityNegotiator.negotiate(declarations)

        #expect(result.accepted.map(\.declaration.id) == [
            ExtensionCapabilityIdentifier.commandProvider,
            ExtensionCapabilityIdentifier.navigator,
            ExtensionCapabilityIdentifier.visualization
        ])
        #expect(result.rejected.map(\.reason).contains(.unsupportedContractVersion))
        #expect(result.rejected.map(\.reason).contains(.unsupportedIdentifier))
    }

    @Test func testFileCreatesSessionAndRunsHostCommand() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("Test.foo")
        try Data("Phase 0 presentation".utf8).write(to: fileURL)

        let resolver = ProviderResolver()
        _ = LocalTestExtension.register(in: resolver)
        let outcome = try await resolver.makeSession(
            for: .singleFile(.init(url: fileURL))
        )

        #expect(outcome.session.providerID == "test.content")
        #expect(outcome.session.commands.map(\.id) == ["test.append-marker"])
        #expect(outcome.session.navigatorContributions.map(\.style) == [.flat, .outline])
        guard case .text(_, let body) = outcome.session.presentation else {
            Issue.record("Expected a host text presentation")
            return
        }
        #expect(body == "Phase 0 presentation")

        let provider = try #require(resolver.provider(id: outcome.session.providerID))
        let updated = try await provider.perform(commandID: "test.append-marker", session: outcome.session)
        guard case .text(_, let updatedBody) = updated.presentation else {
            Issue.record("Expected an updated host text presentation")
            return
        }
        #expect(updatedBody.hasSuffix("✓ Extension command"))

        let action = NavigatorAction(
            contributionID: "test.outline",
            kind: .activate,
            itemIDs: ["section-b"]
        )
        let navigated = try await provider.perform(navigatorAction: action, session: outcome.session)
        #expect(navigated.navigatorContributions[1].selectedItemIDs == ["section-b"])
        #expect(navigated.navigatorContributions[1].revision == 1)
    }

    @Test func navigatorContractRoundTripsAndRejectsInvalidHierarchyAndActions() throws {
        let contribution = NavigatorContribution(
            id: "document.outline",
            titleLocalizationKey: "Outline",
            style: .outline,
            items: [
                NavigatorItem(id: "chapter", title: "Chapter"),
                NavigatorItem(id: "section", parentID: "chapter", title: "Section")
            ],
            selectedItemIDs: ["section"],
            allowedActions: [.activate, .move],
            revision: 4
        )
        try NavigatorContributionValidator.validate(contribution)
        let decoded = try JSONDecoder().decode(
            NavigatorContribution.self,
            from: JSONEncoder().encode(contribution)
        )
        #expect(decoded == contribution)

        let action = NavigatorAction(
            contributionID: contribution.id,
            kind: .move,
            itemIDs: ["section"],
            movePosition: .end
        )
        try NavigatorContributionValidator.validate(action, in: contribution)
        #expect(try JSONDecoder().decode(NavigatorAction.self, from: JSONEncoder().encode(action)) == action)

        let missingParent = NavigatorContribution(
            id: "missing-parent",
            titleLocalizationKey: "Outline",
            style: .outline,
            items: [NavigatorItem(id: "child", parentID: "missing", title: "Child")]
        )
        #expect(throws: NavigatorContributionError.missingParent(itemID: "child", parentID: "missing")) {
            try NavigatorContributionValidator.validate(missingParent)
        }

        let cycle = NavigatorContribution(
            id: "cycle",
            titleLocalizationKey: "Outline",
            style: .outline,
            items: [
                NavigatorItem(id: "a", parentID: "b", title: "A"),
                NavigatorItem(id: "b", parentID: "a", title: "B")
            ]
        )
        #expect(throws: NavigatorContributionError.hierarchyCycle("a")) {
            try NavigatorContributionValidator.validate(cycle)
        }
    }

    @Test func contentSessionDecodesPreNavigatorPhaseZeroState() throws {
        let session = ContentSession(
            extensionID: LocalTestExtension.identifier,
            providerID: "test.content",
            request: .singleFile(.init(url: URL(fileURLWithPath: "/tmp/Test.foo"))),
            presentation: .text(titleKey: "Test Extension", body: "legacy")
        )
        let encoded = try JSONEncoder().encode(session)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "navigatorContributions")
        let legacyData = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(ContentSession.self, from: legacyData)
        #expect(decoded.navigatorContributions.isEmpty)
        #expect(decoded.mediaPlayback == nil)
        #expect(decoded.playbackQueue == nil)
        #expect(decoded.audioDeviceSelection == nil)
        #expect(decoded.providerID == session.providerID)
    }

    @Test func mediaAndDeviceContractsRoundTripAndValidateCapabilities() throws {
        let capabilities = [
            NegotiatedCapability(
                declaration: .init(id: ExtensionCapabilityIdentifier.seekable, scope: .session),
                state: .active
            ),
            NegotiatedCapability(
                declaration: .init(id: ExtensionCapabilityIdentifier.mediaPlaybackQueue, scope: .session),
                state: .active
            ),
            NegotiatedCapability(
                declaration: .init(id: ExtensionCapabilityIdentifier.deviceSelector, scope: .application),
                state: .active
            )
        ]
        let session = ContentSession(
            extensionID: "app.foofoil.extension.hifi",
            providerID: "audio.hifi",
            request: .singleFile(.init(url: URL(fileURLWithPath: "/tmp/album.dsf"))),
            presentation: .text(titleKey: "Hi-Fi", body: "album.dsf"),
            capabilities: capabilities,
            mediaPlayback: .init(state: .paused, position: 12, duration: 120, isSeekable: true),
            playbackQueue: .init(
                items: [.init(id: "track-1", title: "Track 1", duration: 120)],
                currentItemID: "track-1"
            ),
            audioDeviceSelection: .init(
                devices: [
                    .init(
                        id: "device-uid",
                        displayName: "USB DAC",
                        supportedDoPRates: [2_822_400, 5_644_800]
                    )
                ],
                selectedDeviceID: "device-uid",
                activeTransport: .dop,
                statusDescription: "DSD64 · DoP · USB DAC"
            )
        )

        try MediaSessionContractValidator.validate(session)
        let decoded = try JSONDecoder().decode(ContentSession.self, from: JSONEncoder().encode(session))
        #expect(decoded.playbackQueue?.currentItemID == "track-1")
        #expect(decoded.audioDeviceSelection?.selectedDeviceID == "device-uid")
        #expect(decoded.audioDeviceSelection?.activeTransport == .dop)

        var missingCapability = session
        missingCapability.capabilities = []
        #expect(throws: MediaSessionContractError.missingCapability(ExtensionCapabilityIdentifier.seekable)) {
            try MediaSessionContractValidator.validate(missingCapability)
        }
    }

    @Test func hiFiSessionUsesCurrentQueueResourceForAudioPresentation() throws {
        let first = URL(fileURLWithPath: "/tmp/first.dsf")
        let second = URL(fileURLWithPath: "/tmp/second.dsf")
        let state = AppState()
        defer {
            state.extensionSession = nil
            HistoryManager.shared.removeFromHistory(state.toConfig())
        }
        let list = FileListState(
            kind: .audio,
            items: [
                FileListItem(id: "host:0", path: first.path, displayName: "first.dsf", extensionItemID: "item-a"),
                FileListItem(id: "host:1", path: second.path, displayName: "second.dsf", extensionItemID: "item-b")
            ],
            currentID: "host:1"
        )
        state.fileList = list
        state.extensionSession = ContentSession(
            extensionID: nil,
            providerID: "audio.hifi",
            request: .fileCollection([
                .init(url: first),
                .init(url: second)
            ]),
            presentation: .text(titleKey: "Hi-Fi", body: "second.dsf"),
            mediaPlayback: .init(state: .playing, position: 1, duration: 10, isSeekable: true),
            playbackQueue: .init(
                items: [
                    .init(id: "item-a", title: "first"),
                    .init(id: "item-b", title: "second")
                ],
                currentItemID: "item-b"
            )
        )

        #expect(state.isAudioDocument)
        #expect(state.isExternalMediaDocument)
        #expect(state.currentAudioPresentationURL == second)
        #expect(ExtensionPlaybackSupport.authorizedResource(in: try #require(state.extensionSession), fileList: list)?.url == second)

        var reordered = try #require(state.extensionSession)
        reordered.playbackQueue?.items.swapAt(0, 1)
        state.extensionSession = reordered
        #expect(state.currentAudioPresentationURL == second)
        #expect(ExtensionPlaybackSupport.authorizedResource(in: reordered, fileList: list)?.url == second)
    }

    @Test func hiFiGaplessSequenceFollowsHostOrderAndPlaybackMode() throws {
        let state = AppState()
        let items = ["a.dsf", "b.dsf", "c.dsf"].enumerated().map {
            FileListItem(id: "host:\($0.offset)", path: "/tmp/\($0.element)", bookmark: nil, displayName: $0.element)
        }
        state.fileList = FileListState(kind: .audio, items: items, currentID: items[0].id)
        state.mediaPlaybackMode = .sequential
        let session = ContentSession(
            extensionID: nil, providerID: "audio.hifi",
            request: .fileCollection(items.map { .init(url: $0.url) }),
            presentation: .text(titleKey: "Hi-Fi", body: ""),
            playbackQueue: .init(items: items.indices.map { .init(id: "file:\($0)", title: "track") }, currentItemID: "file:0")
        )
        #expect(state.sessionByApplyingHostPlaybackSequence(session).playbackQueue?.items.map(\.id) == ["file:0", "file:1", "file:2"])
        state.fileList?.items = [items[0], items[2], items[1]]
        #expect(state.sessionByApplyingHostPlaybackSequence(session).playbackQueue?.items.map(\.id) == ["file:0", "file:2", "file:1"])
        state.mediaPlaybackMode = .shuffle
        #expect(state.sessionByApplyingHostPlaybackSequence(session).playbackQueue?.items.map(\.id) == ["file:0"])
        state.mediaPlaybackMode = .singleLoop
        #expect(state.sessionByApplyingHostPlaybackSequence(session).playbackQueue?.items.map(\.id) == ["file:0"])
        state.mediaPlaybackMode = .sequential
        let pcm = FileListItem(id: "pcm", path: "/tmp/new.wav", bookmark: nil, displayName: "new")
        state.fileList?.items = [items[0], pcm, items[1]]
        #expect(state.sessionByApplyingHostPlaybackSequence(session).playbackQueue?.items.map(\.id) == ["file:0"])
        var advanced = session
        advanced.playbackQueue?.currentItemID = "file:1"
        state.synchronizeFileListWithExtensionQueue(advanced)
        #expect(state.fileList?.currentID == items[1].id)
        // 普通文件集合不能被错误展开为 SACD 容器列表。
        state.installExtensionContainerListIfNeeded(url: items[0].url, session: session, preferredItemID: nil)
        #expect(state.fileList?.items.map(\.id) == [items[0].id, pcm.id, items[1].id])
    }

    @Test func hierarchicalCommandsAcceptDynamicDeviceNamesAndRejectCycles() throws {
        let session = ContentSession(
            extensionID: "app.foofoil.extension.hifi",
            providerID: "audio.hifi",
            request: .singleFile(.init(url: URL(fileURLWithPath: "/tmp/album.dsf"))),
            presentation: .text(titleKey: "Hi-Fi", body: "album.dsf"),
            capabilities: [
                NegotiatedCapability(
                    declaration: .init(id: ExtensionCapabilityIdentifier.commandProvider, scope: .presentation),
                    state: .active
                )
            ],
            commands: [
                .init(id: "output", titleLocalizationKey: "Output Device"),
                .init(
                    id: "output.usb-dac",
                    titleLocalizationKey: "",
                    displayTitle: "USB DAC",
                    parentID: "output",
                    isChecked: true
                )
            ]
        )
        try CommandContributionValidator.validate(session)

        var cycle = session
        cycle.commands[0].parentID = "output.usb-dac"
        #expect(throws: CommandContributionError.hierarchyCycle("output")) {
            try CommandContributionValidator.validate(cycle)
        }

        var legacyObject = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any]
        )
        var legacyCommands = try #require(legacyObject["commands"] as? [[String: Any]])
        legacyCommands[0].removeValue(forKey: "displayTitle")
        legacyCommands[0].removeValue(forKey: "parentID")
        legacyObject["commands"] = legacyCommands
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let decoded = try JSONDecoder().decode(ContentSession.self, from: legacyData)
        #expect(decoded.commands[0].displayTitle == nil)
        #expect(decoded.commands[0].parentID == nil)
    }

    @Test func navigatorWidthDragFollowsOuterEdge() {
        let start = 260.0
        #expect(NavigatorPanelMetrics.width(afterDrag: start, translation: -40, draggingLeftEdge: true) == 300)
        #expect(NavigatorPanelMetrics.width(afterDrag: start, translation: 40, draggingLeftEdge: true) == 220)
        #expect(NavigatorPanelMetrics.width(afterDrag: start, translation: 40, draggingLeftEdge: false) == 300)
        #expect(NavigatorPanelMetrics.width(afterDrag: start, translation: -40, draggingLeftEdge: false) == 220)
    }

    @Test func navigatorWidthScrollGrowsOnPositiveDelta() {
        let start = 260.0
        #expect(NavigatorPanelMetrics.width(afterScroll: start, delta: 1, precise: false) > start)
        #expect(NavigatorPanelMetrics.width(afterScroll: start, delta: -1, precise: false) < start)
        #expect(NavigatorPanelMetrics.width(afterScroll: start, delta: 1000, precise: false) == NavigatorPanelMetrics.maximumWidth)
        #expect(NavigatorPanelMetrics.width(afterScroll: start, delta: -1000, precise: false) == NavigatorPanelMetrics.minimumWidth)
        let precise = NavigatorPanelMetrics.width(afterScroll: start, delta: 10, precise: true)
        let coarse = NavigatorPanelMetrics.width(afterScroll: start, delta: 10, precise: false)
        #expect(precise < coarse)
    }

    @Test func navigatorWidthResizeHandleSitsOnOuterEdge() {
        let width: CGFloat = 260
        #expect(NavigatorPanelMetrics.containsWidthResizeHandle(x: 2, width: width, draggingLeftEdge: true))
        #expect(!NavigatorPanelMetrics.containsWidthResizeHandle(x: 40, width: width, draggingLeftEdge: true))
        #expect(NavigatorPanelMetrics.containsWidthResizeHandle(x: 258, width: width, draggingLeftEdge: false))
        #expect(!NavigatorPanelMetrics.containsWidthResizeHandle(x: 40, width: width, draggingLeftEdge: false))
    }

    @Test func navigatorCompanionWindowKeepsCanHideEnabled() {
        let panel = NavigatorPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.canHide = true
        #expect(panel.canHide)
        panel.animationBehavior = .utilityWindow
        #expect(panel.canHide)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        #expect(panel.canHide)
        let parent = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        parent.addChildWindow(panel, ordered: .above)
        #expect(panel.canHide)
        #expect(parent.canHide)
    }

    @Test func navigatorPanelUsesCompanionWindowWithoutChangingFoilFrame() throws {
        let state = AppState()
        state.builtInNavigatorContributions = [
            NavigatorContribution(
                id: "builtin.test",
                titleLocalizationKey: "Navigator",
                style: .flat,
                items: [NavigatorItem(id: "one", title: "One")]
            )
        ]
        state.navigatorPanelVisibilityMode = .always
        state.navigatorPanelSide = .right
        state.navigatorPanelWidth = 300

        let controller = FloatingWindowController(appState: state)
        controller.showWindow(nil)
        controller.restoreAfterApplicationUnhide()
        let foilWindow = try #require(controller.window)
        let originalFrame = foilWindow.frame
        let panel = try #require(foilWindow.childWindows?.first)

        #expect(controller.isNavigatorPanelVisible)
        #expect(controller.owns(panel))
        #expect(panel.canHide)
        #expect(abs(panel.frame.width - 300) < 0.5)
        #expect(abs(panel.frame.minX - foilWindow.frame.maxX - NavigatorPanelMetrics.attachmentGap) < 0.5)
        #expect(foilWindow.frame == originalFrame)

        controller.close()
    }

    @Test(arguments: [false, true])
    func navigatorAutoSwapUsesFinalThreeFingerDragPosition(releaseAtEdge: Bool) throws {
        let savedSide = SettingsStore.shared.navigatorPanelSide
        let savedCursor = CGEvent(source: nil)?.location
        let state = AppState()
        state.builtInNavigatorContributions = [
            NavigatorContribution(id: "builtin.drag-test", titleLocalizationKey: "Navigator", style: .flat,
                                  items: [NavigatorItem(id: "one", title: "One")])
        ]
        state.navigatorPanelVisibilityMode = .always
        state.navigatorPanelSide = .right
        state.navigatorPanelWidth = 200
        let controller = FloatingWindowController(appState: state)
        defer {
            controller.close()
            SettingsStore.shared.navigatorPanelSide = savedSide
            if let savedCursor { CGWarpMouseCursorPosition(savedCursor) }
        }
        let window = try #require(controller.window as? FloatingWindow)
        let screen = try #require(window.screen ?? NSScreen.main).visibleFrame
        window.setFrame(NSRect(x: screen.midX - 150, y: screen.midY - 100, width: 300, height: 200), display: false)
        controller.showWindow(nil)
        controller.restoreAfterApplicationUnhide()
        let startX = window.frame.minX
        let edgeX = screen.maxX - window.frame.width - 10
        let panel = try #require(window.childWindows?.first as? NavigatorPanel)

        func contacts(_ x: CGFloat) -> [ThreeFingerWindowDrag.Contact] {
            (1...3).map { .init(identity: $0, position: NSPoint(x: (x - startX) / 5, y: 0)) }
        }
        window.handleWindowDragContacts(contacts(startX))
        window.handleWindowDragContacts(contacts(edgeX))
        controller.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: window))
        #expect(abs(window.frame.minX - edgeX) < 1)
        #expect(state.navigatorPanelSide == .right)
        #expect(panel.frame.minX >= window.frame.maxX)

        let finalX = releaseAtEdge ? edgeX + 5 : startX
        window.handleWindowDragContacts(contacts(finalX))
        window.handleWindowDragContacts([])
        #expect(abs(window.frame.minX - finalX) < 1)
        #expect(state.navigatorPanelSide == (releaseAtEdge ? .left : .right))
        #expect(releaseAtEdge ? panel.frame.maxX <= window.frame.minX : panel.frame.minX >= window.frame.maxX)
    }

    @Test func commandScrollResizesNavigatorWhenPointerIsOverCompanionPanel() throws {
        let state = AppState()
        state.builtInNavigatorContributions = [
            NavigatorContribution(
                id: "builtin.panel-scroll",
                titleLocalizationKey: "Navigator",
                style: .flat,
                items: [NavigatorItem(id: "one", title: "One")]
            )
        ]
        state.navigatorPanelVisibilityMode = .always
        state.navigatorPanelSide = .left

        let controller = FloatingWindowController(appState: state)
        controller.showWindow(nil)
        controller.restoreAfterApplicationUnhide()
        defer { controller.close() }
        let foilWindow = try #require(controller.window)
        let panel = try #require(foilWindow.childWindows?.first)

        // 指针落在伴随面板上：即便滚轮事件被投递给箔片窗口，也要改导航宽度。
        #expect(controller.shouldCommandScrollResizeNavigator(
            atScreenPoint: NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        ))

        // 指针在箔片上：桌面态不触发导航宽度调整。
        #expect(!controller.shouldCommandScrollResizeNavigator(
            atScreenPoint: NSPoint(x: foilWindow.frame.midX, y: foilWindow.frame.midY)
        ))
    }

    @Test func navigatorMagnificationGestureWidensPanel() throws {
        let state = AppState()
        state.builtInNavigatorContributions = [
            NavigatorContribution(
                id: "builtin.magnify-test",
                titleLocalizationKey: "Navigator",
                style: .flat,
                items: [NavigatorItem(id: "one", title: "One")]
            )
        ]
        state.navigatorPanelVisibilityMode = .always
        state.navigatorPanelWidth = 300

        let controller = FloatingWindowController(appState: state)
        defer { controller.close() }

        // Mac Mouse Fix 把 ⌘+滚轮转成 magnify：捏合放大应加宽面板。
        controller.applyNavigatorWidthMagnification(magnification: 0.2, phase: .began)
        controller.applyNavigatorWidthMagnification(magnification: 0.2, phase: .changed)
        #expect(state.navigatorPanelWidth > 300)

        // 反向捏合收窄。
        let widened = state.navigatorPanelWidth
        controller.applyNavigatorWidthMagnification(magnification: -0.4, phase: .changed)
        #expect(state.navigatorPanelWidth < widened)
    }

    @Test func navigatorPanelKeepsShadowAcrossDesktopVisibilityModes() async throws {
        let contribution = NavigatorContribution(
            id: "builtin.shadow-test",
            titleLocalizationKey: "Navigator",
            style: .flat,
            items: [NavigatorItem(id: "one", title: "One")]
        )

        // 始终显示：伴随面板带系统投影。
        let alwaysState = AppState()
        alwaysState.builtInNavigatorContributions = [contribution]
        alwaysState.navigatorPanelVisibilityMode = .always
        let alwaysController = FloatingWindowController(appState: alwaysState)
        alwaysController.showWindow(nil)
        alwaysController.restoreAfterApplicationUnhide()
        defer { alwaysController.close() }
        let alwaysPanel = try #require(alwaysController.window?.childWindows?.first)
        #expect(alwaysPanel.hasShadow)

        // 悬停唤出同样保留系统投影。
        let hoverState = AppState()
        hoverState.builtInNavigatorContributions = [contribution]
        hoverState.navigatorPanelVisibilityMode = .onHover
        let hoverController = FloatingWindowController(appState: hoverState)
        hoverController.navigatorHoverActiveOverride = { true }
        hoverController.showWindow(nil)
        hoverController.restoreAfterApplicationUnhide()
        defer { hoverController.close() }
        let hoverWindow = try #require(hoverController.window)
        hoverWindow.makeKeyAndOrderFront(nil)
        hoverController.updateNavigatorEdgeHover(
            at: NSPoint(x: hoverWindow.frame.width / 2, y: hoverWindow.frame.height / 2)
        )
        let hoverPanel = try #require(hoverWindow.childWindows?.first)
        #expect(hoverPanel.hasShadow)

        // 运行中切到始终显示：继续保留投影。
        hoverState.navigatorPanelVisibilityMode = .always
        try await Task.sleep(for: .milliseconds(50))
        #expect(hoverPanel.hasShadow)
    }

    @Test func preparingApplicationHideOrdersOutAudioNavigatorCompanion() throws {
        let state = AppState()
        state.originalImageName = "hide-test.mp3"
        state.imageURL = URL(fileURLWithPath: "/tmp/hide-test.mp3")
        state.builtInNavigatorContributions = [
            NavigatorContribution(
                id: "builtin.hide-test",
                titleLocalizationKey: "Navigator",
                style: .flat,
                items: [NavigatorItem(id: "one", title: "One")]
            )
        ]
        state.navigatorPanelVisibilityMode = .always
        let controller = FloatingWindowController(appState: state)
        controller.showWindow(nil)
        controller.restoreAfterApplicationUnhide()
        defer { controller.close() }
        let foilWindow = try #require(controller.window)
        foilWindow.orderFront(nil)
        let panel = try #require(foilWindow.childWindows?.first)
        #expect(panel.isVisible)

        controller.prepareForApplicationHide()
        #expect(!panel.isVisible)
        #expect(panel.parent == nil)
        #expect((foilWindow.childWindows ?? []).isEmpty)
    }

    @Test func navigatorPanelAppearsWhenPointerIsInsideWindowOnHover() throws {
        let state = AppState()
        state.builtInNavigatorContributions = [
            NavigatorContribution(
                id: "builtin.hover-test",
                titleLocalizationKey: "Navigator",
                style: .flat,
                items: [NavigatorItem(id: "one", title: "One")]
            )
        ]
        state.navigatorPanelVisibilityMode = .onHover
        state.navigatorPanelSide = .right

        let controller = FloatingWindowController(appState: state)
        controller.navigatorHoverActiveOverride = { true }
        let foilWindow = try #require(controller.window)
        #expect(controller.isNavigatorPanelVisible == false)

        foilWindow.makeKeyAndOrderFront(nil)

        let interior = NSPoint(x: foilWindow.frame.width / 2, y: foilWindow.frame.height / 2)
        controller.updateNavigatorEdgeHover(at: interior)
        #expect(state.isNavigatorEdgeHovered)
        #expect(controller.isNavigatorPanelVisible)

        let away = NSPoint(x: foilWindow.frame.maxX + 2400, y: foilWindow.frame.minY - 2400)
        controller.refreshNavigatorHoverFromPointer(screenPoint: away)
        #expect(state.isNavigatorEdgeHovered == false)
        #expect(state.isNavigatorPanelHovered == false)

        controller.close()
    }

    @Test func inactiveFoilDoesNotRevealNavigatorOnHover() async throws {
        let state = AppState(isIncognito: true)
        state.builtInNavigatorContributions = [
            NavigatorContribution(
                id: "builtin.inactive-hover-test",
                titleLocalizationKey: "Navigator",
                style: .flat,
                items: [NavigatorItem(id: "one", title: "One")]
            )
        ]
        state.navigatorPanelVisibilityMode = .onHover
        let controller = FloatingWindowController(appState: state)
        var isActive = true
        controller.navigatorHoverActiveOverride = { isActive }
        defer { controller.close() }
        let foilWindow = try #require(controller.window)
        let interior = NSPoint(x: foilWindow.frame.width / 2, y: foilWindow.frame.height / 2)

        foilWindow.makeKeyAndOrderFront(nil)
        controller.updateNavigatorEdgeHover(at: interior)
        #expect(state.isNavigatorEdgeHovered)
        #expect(controller.isNavigatorPanelVisible)

        // 模拟焦点转移，并重新计算悬停状态。
        isActive = false
        controller.updateNavigatorEdgeHover(at: interior)
        #expect(!state.isNavigatorEdgeHovered)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!controller.isNavigatorPanelVisible)

        // 焦点回到箔片或其目录面板时恢复悬停行为。
        isActive = true
        controller.updateNavigatorEdgeHover(at: interior)
        #expect(state.isNavigatorEdgeHovered)
        #expect(controller.isNavigatorPanelVisible)
        #expect(foilWindow.childWindows?.contains { $0 is NavigatorPanel } == true)
    }

    @Test func asynchronouslyArrivingNavigatorRefreshesStationaryPointer() async throws {
        let state = AppState()
        state.navigatorPanelVisibilityMode = .onHover
        let controller = FloatingWindowController(appState: state)
        controller.navigatorHoverActiveOverride = { true }
        defer { controller.close() }
        let window = try #require(controller.window)
        let pointer = NSEvent.mouseLocation
        window.setFrame(NSRect(x: pointer.x - 200, y: pointer.y - 200, width: 400, height: 400), display: false)
        window.makeKeyAndOrderFront(nil)
        state.isNavigatorEdgeHovered = false
        // 模拟专辑异步加载完成，期间指针未产生新的进入窗口事件。
        state.builtInNavigatorContributions = [
            NavigatorContribution(id: "builtin.async-queue", titleLocalizationKey: "Navigator", style: .flat,
                                  items: [NavigatorItem(id: "one", title: "One")])
        ]
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.isNavigatorEdgeHovered)
        #expect(controller.isNavigatorPanelVisible)
    }

    @Test func fullScreenControlsReserveOnlyVisibleNavigatorWidth() {
        let state = AppState()
        state.originalImageName = "inset-test.mp4"
        state.builtInNavigatorContributions = [
            NavigatorContribution(id: "test", titleLocalizationKey: "Navigator", style: .flat,
                                  items: [NavigatorItem(id: "one", title: "One")])
        ]
        state.navigatorPanelVisibilityMode = .onHover
        state.navigatorPanelWidth = 300
        state.isFullScreen = true
        state.isMediaPlaybackControlsVisible = true
        #expect(state.fullScreenNavigatorInset == 0)
        for side in [NavigatorPanelSide.left, .right] {
            state.navigatorPanelSide = side
            state.isNavigatorPanelHovered = true
            #expect(state.fullScreenNavigatorInset == 300)
            state.isMediaPlaybackControlsVisible = false
            #expect(state.fullScreenNavigatorInset == 0)
            state.isMediaPlaybackControlsVisible = true
            state.isFullScreen = false
            #expect(state.fullScreenNavigatorInset == 0)
            state.isFullScreen = true
            state.isNavigatorPanelHovered = false
        }
        state.navigatorPanelVisibilityMode = .always
        #expect(state.fullScreenNavigatorInset == 300)
        state.builtInNavigatorContributions = []
        #expect(state.fullScreenNavigatorInset == 0)
    }

    @Test func fullScreenAlwaysModeSqueezesContentWhileHoverModeOverlays() {
        let state = AppState()
        state.builtInNavigatorContributions = [
            NavigatorContribution(id: "test", titleLocalizationKey: "Navigator", style: .flat,
                                  items: [NavigatorItem(id: "one", title: "One")])
        ]
        state.navigatorPanelWidth = 300
        state.isFullScreen = true

        // 始终显示：面板以分栏形式挤占内容空间，控制条不再重复让位。
        state.navigatorPanelVisibilityMode = .always
        #expect(state.fullScreenNavigatorContentInset == 300)
        #expect(state.fullScreenNavigatorControlBarInset == 0)

        // 悬停显示：面板覆盖在内容上，内容不被挤占，控制条单独让位。
        state.navigatorPanelVisibilityMode = .onHover
        #expect(state.fullScreenNavigatorContentInset == 0)
        state.isNavigatorPanelHovered = true
        #expect(state.fullScreenNavigatorControlBarInset == 300)
        state.isNavigatorPanelHovered = false
        #expect(state.fullScreenNavigatorControlBarInset == 0)

        // 非嵌平态面板是伴随窗口，不挤占内容。
        state.isFullScreen = false
        state.navigatorPanelVisibilityMode = .always
        #expect(state.fullScreenNavigatorContentInset == 0)
    }

    @Test func fullScreenNavigatorHoverStateCoversEdgeStripAndVisiblePanelColumn() {
        // 左挂：左缘触发带唤出；面板可见时整个面板列保持显示，越过列即隐藏。
        #expect(NavigatorPanelMetrics.fullScreenNavigatorHoverState(
            x: 5, windowWidth: 1000, side: .left, panelWidth: 260, isPanelVisible: false
        ) == (true, false))
        #expect(NavigatorPanelMetrics.fullScreenNavigatorHoverState(
            x: NavigatorPanelMetrics.edgeTriggerWidth + 1, windowWidth: 1000,
            side: .left, panelWidth: 260, isPanelVisible: false
        ) == (false, false))
        #expect(NavigatorPanelMetrics.fullScreenNavigatorHoverState(
            x: 200, windowWidth: 1000, side: .left, panelWidth: 260, isPanelVisible: true
        ) == (true, true))
        #expect(NavigatorPanelMetrics.fullScreenNavigatorHoverState(
            x: 261, windowWidth: 1000, side: .left, panelWidth: 260, isPanelVisible: true
        ) == (false, false))

        // 右挂对称：面板列范围是 [windowWidth - panelWidth, windowWidth]。
        #expect(NavigatorPanelMetrics.fullScreenNavigatorHoverState(
            x: 995, windowWidth: 1000, side: .right, panelWidth: 260, isPanelVisible: false
        ) == (true, false))
        #expect(NavigatorPanelMetrics.fullScreenNavigatorHoverState(
            x: 800, windowWidth: 1000, side: .right, panelWidth: 260, isPanelVisible: true
        ) == (true, true))
        #expect(NavigatorPanelMetrics.fullScreenNavigatorHoverState(
            x: 739, windowWidth: 1000, side: .right, panelWidth: 260, isPanelVisible: true
        ) == (false, false))
    }

    @Test func fullScreenNavigatorShowsOnEdgeHoverAndHidesPastPanelColumn() throws {
        let state = AppState()
        state.builtInNavigatorContributions = [
            NavigatorContribution(id: "builtin.edge-test", titleLocalizationKey: "Navigator", style: .flat,
                                  items: [NavigatorItem(id: "one", title: "One")])
        ]
        state.navigatorPanelVisibilityMode = .onHover
        state.navigatorPanelSide = .left
        state.navigatorPanelWidth = 260
        state.isFullScreen = true
        let controller = FloatingWindowController(appState: state)
        controller.navigatorHoverActiveOverride = { true }
        defer { controller.close() }
        let foilWindow = try #require(controller.window)
        foilWindow.makeKeyAndOrderFront(nil)

        // 指针在内容区中部：不出现。
        controller.updateNavigatorEdgeHover(at: NSPoint(x: foilWindow.frame.width / 2, y: 100))
        #expect(!state.isNavigatorEdgeHovered)
        #expect(!controller.isNavigatorPanelVisible)

        // 左缘触发带：出现。
        controller.updateNavigatorEdgeHover(at: NSPoint(x: 5, y: 100))
        #expect(state.isNavigatorEdgeHovered)
        #expect(controller.isNavigatorPanelVisible)

        // 面板列内：保持显示。
        controller.updateNavigatorEdgeHover(at: NSPoint(x: 200, y: 100))
        #expect(state.isNavigatorEdgeHovered)
        #expect(controller.isNavigatorPanelVisible)

        // 越过面板列移入内容区：隐藏。
        controller.updateNavigatorEdgeHover(at: NSPoint(x: 400, y: 100))
        #expect(!state.isNavigatorEdgeHovered)
        #expect(!controller.isNavigatorPanelVisible)

        // 面板挂左时右缘不触发。
        controller.updateNavigatorEdgeHover(at: NSPoint(x: foilWindow.frame.width - 5, y: 100))
        #expect(!state.isNavigatorEdgeHovered)
    }

    @Test func navigatorSlideCanReverseBeforeHideCompletes() async throws {
        let state = AppState()
        let parent = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let controller = NavigatorPanelController(appState: state)
        defer {
            controller.detachAndClose()
            parent.close()
        }
        for side in [NavigatorPanelSide.left, .right] {
            state.navigatorPanelSide = side
            controller.show(attachedTo: parent)
            let panel = try #require(controller.window)
            let frame = panel.frame
            controller.hide(animated: true)
            #expect(!controller.isVisible)
            #expect(panel.isVisible)
            controller.show(attachedTo: parent)
            try await Task.sleep(for: .milliseconds(350))
            #expect(controller.isVisible)
            #expect(panel.frame == frame)
            #expect(panel.contentView?.layer?.transform.m41 == 0)
            controller.hide(animated: true)
            try await Task.sleep(for: .milliseconds(350))
            #expect(!panel.isVisible)
            #expect(panel.frame == frame)
        }
    }

    @Test func windowHoverRemainsAvailableWithoutNavigatorContent() throws {
        let state = AppState()
        let controller = FloatingWindowController(appState: state)
        let foilWindow = try #require(controller.window)

        let interior = NSPoint(x: foilWindow.frame.width / 2, y: foilWindow.frame.height / 2)
        controller.updateNavigatorEdgeHover(at: interior)
        #expect(state.isPointerInsideWindow)

        let away = NSPoint(x: foilWindow.frame.maxX + 2400, y: foilWindow.frame.minY - 2400)
        controller.refreshNavigatorHoverFromPointer(screenPoint: away)
        #expect(state.isPointerInsideWindow == false)

        controller.close()
    }

    @Test func videoControlsAppearOnPointerActivityAndHideAfterInactivity() async throws {
        let state = AppState()
        state.originalImageName = "foofoil-hover-test.mp4"
        state.imageURL = URL(fileURLWithPath: "/tmp/foofoil-hover-test.mp4")
        state.builtInNavigatorContributions = [
            NavigatorContribution(
                id: "builtin.test", titleLocalizationKey: "Navigator", style: .flat,
                items: [NavigatorItem(id: "one", title: "One")]
            )
        ]
        state.navigatorPanelVisibilityMode = .always
        let controller = FloatingWindowController(appState: state)
        state.isFullScreen = true
        let foilWindow = try #require(controller.window)
        // 先让 imageURL 订阅回调跑完初次显隐推导，避免其异步块重排隐藏计时造成竞态。
        try await Task.sleep(for: .milliseconds(50))
        let interior = NSPoint(x: foilWindow.frame.width / 2, y: foilWindow.frame.height / 2)

        controller.updateNavigatorEdgeHover(at: interior)
        controller.handleMediaPointerActivity(at: interior, autoHideInterval: 0.01)
        #expect(state.isMediaPlaybackControlsVisible)
        #expect(controller.isNavigatorPanelVisible)

        try await Task.sleep(for: .milliseconds(50))
        #expect(state.isPointerInsideWindow)
        #expect(state.isMediaPlaybackControlsVisible == false)
        #expect(controller.isNavigatorPanelVisible == false)

        controller.handleMediaPointerActivity(at: interior, autoHideInterval: 1)
        #expect(state.isMediaPlaybackControlsVisible)
        #expect(controller.isNavigatorPanelVisible)

        let away = NSPoint(x: foilWindow.frame.maxX + 2400, y: foilWindow.frame.minY - 2400)
        controller.refreshNavigatorHoverFromPointer(screenPoint: away)
        #expect(state.isPointerInsideWindow == false)
        #expect(state.isMediaPlaybackControlsVisible)
        #expect(controller.isNavigatorPanelVisible)

        controller.handleMediaPointerExit(autoHideInterval: 0.01)
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.isMediaPlaybackControlsVisible == false)
        #expect(controller.isNavigatorPanelVisible == false)
        state.isFullScreen = false
        #expect(state.isNavigatorHiddenForVideoInactivity == false)
        state.isFullScreen = true
        state.originalImageName = "foofoil-hover-test.mp3"
        #expect(state.isNavigatorHiddenForVideoInactivity == false)
        state.isFullScreen = false
        controller.close()
    }

    @Test func audioControlsStayVisibleWhileHoveringWithoutIdleTimeout() async throws {
        let state = AppState()
        state.originalImageName = "foofoil-audio-hover-test.mp3"
        state.imageURL = URL(fileURLWithPath: "/tmp/foofoil-audio-hover-test.mp3")
        let controller = FloatingWindowController(appState: state)
        let foilWindow = try #require(controller.window)
        // 移到远处的屏幕外坐标，保证真实鼠标位置不会落在窗口上，推导结果确定。
        foilWindow.setFrameOrigin(NSPoint(x: 30000, y: 30000))
        try await Task.sleep(for: .milliseconds(50))

        let interior = NSPoint(x: foilWindow.frame.width / 2, y: foilWindow.frame.height / 2)
        controller.updateNavigatorEdgeHover(at: interior)
        controller.handleMediaPointerActivity(at: interior, autoHideInterval: 0.01)
        #expect(state.isMediaPlaybackControlsVisible)

        try await Task.sleep(for: .milliseconds(50))
        // 音频 hover 不做鼠标静止超时隐藏（暂停态同样常显）。
        #expect(state.isMediaPlaybackControlsVisible)

        controller.close()
    }

    @Test func audioControlsStayVisibleWhilePausedRegardlessOfPointer() async throws {
        let state = AppState()
        state.originalImageName = "foofoil-audio-pause-test.mp3"
        state.imageURL = URL(fileURLWithPath: "/tmp/foofoil-audio-pause-test.mp3")
        let controller = FloatingWindowController(appState: state)
        let foilWindow = try #require(controller.window)
        foilWindow.setFrameOrigin(NSPoint(x: 30000, y: 30000))
        try await Task.sleep(for: .milliseconds(50))

        let away = NSPoint(x: 40000, y: 20000)
        controller.refreshNavigatorHoverFromPointer(screenPoint: away)
        #expect(state.isPointerInsideWindow == false)
        // 未播放（暂停态）时常显，与指针位置无关。
        #expect(state.isMediaPlaybackControlsVisible)

        controller.handleMediaPointerExit(autoHideInterval: 0.01)
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.isMediaPlaybackControlsVisible)

        controller.close()
    }

    @Test func audioControlsFollowHoverRegionWhilePlaying() async throws {
        let state = AppState()
        state.originalImageName = "foofoil-audio-play-test.mp3"
        state.imageURL = URL(fileURLWithPath: "/tmp/foofoil-audio-play-test.mp3")
        let controller = FloatingWindowController(appState: state)
        let foilWindow = try #require(controller.window)
        foilWindow.setFrameOrigin(NSPoint(x: 30000, y: 30000))
        try await Task.sleep(for: .milliseconds(50))

        state.isMediaPlaying = true
        try await Task.sleep(for: .milliseconds(50))
        // 播放中且指针不在箔窗/目录上 → 隐藏。
        #expect(state.isMediaPlaybackControlsVisible == false)

        let interior = NSPoint(x: foilWindow.frame.width / 2, y: foilWindow.frame.height / 2)
        controller.updateNavigatorEdgeHover(at: interior)
        controller.handleMediaPointerActivity(at: interior, autoHideInterval: 0.01)
        #expect(state.isMediaPlaybackControlsVisible)

        let away = NSPoint(x: 40000, y: 20000)
        controller.refreshNavigatorHoverFromPointer(screenPoint: away)
        // 播放中指针离开箔窗且未悬停目录 → 隐藏。
        #expect(state.isMediaPlaybackControlsVisible == false)

        state.isMediaPlaying = false
        try await Task.sleep(for: .milliseconds(50))
        // 暂停后无论指针在哪都常显。
        #expect(state.isMediaPlaybackControlsVisible)

        controller.close()
    }

    @Test func audioOutputMenuLeavesHostWindowHideable() async throws {
        struct MenuHost: View {
            var body: some View {
                AppKitPopupMenuButton(
                    title: "Output",
                    symbolName: "hifispeaker.2",
                    items: [
                        .command(id: "system", title: "System Default") {},
                        .command(id: "dac", title: "DAC") {}
                    ]
                )
                .frame(width: 240, height: 160)
            }
        }

        let menuWindow = FloatingWindow(
            contentRect: NSRect(x: 240, y: 240, width: 280, height: 200),
            defer: false
        )
        menuWindow.isReleasedWhenClosed = false
        menuWindow.contentView = NSHostingView(rootView: MenuHost())
        menuWindow.orderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        defer { menuWindow.close() }

        #expect(menuWindow.canHide)
        #expect(menuWindow.level == .normal)
        #expect((menuWindow.childWindows ?? []).isEmpty)
    }

    @Test func reshowingVisibleNavigatorKeepsCompanionHideable() throws {
        let parent = FloatingWindow(
            contentRect: NSRect(x: 120, y: 120, width: 400, height: 300),
            defer: false
        )
        parent.isReleasedWhenClosed = false
        parent.orderFront(nil)
        let controller = NavigatorPanelController(appState: AppState())
        defer {
            controller.detachAndClose()
            parent.close()
        }
        controller.show(attachedTo: parent)
        let panel = try #require(controller.window)
        #expect(panel.canHide)
        #expect(panel.parent === parent)

        controller.show(attachedTo: parent)
        #expect(panel.canHide)
        #expect(panel.parent === parent)
        #expect(parent.canHide)
    }

    @Test func applicationHideDetachesNavigatorSoHostCanHide() throws {
        let parent = FloatingWindow(
            contentRect: NSRect(x: 120, y: 120, width: 400, height: 300),
            defer: false
        )
        parent.isReleasedWhenClosed = false
        parent.orderFront(nil)
        let controller = NavigatorPanelController(appState: AppState())
        defer {
            controller.detachAndClose()
            parent.close()
        }
        controller.show(attachedTo: parent)
        let panel = try #require(controller.window)
        #expect(panel.isVisible)
        #expect(panel.parent === parent)

        controller.detachForApplicationHide()
        #expect(!panel.isVisible)
        #expect(panel.parent == nil)
        #expect(parent.canHide)
    }

    @Test func mediaControlsAutoHideIntervalIsClamped() {
        #expect(MediaPlaybackControlsAutoHide.clampInterval(0) == MediaPlaybackControlsAutoHide.minInterval)
        #expect(MediaPlaybackControlsAutoHide.clampInterval(99) == MediaPlaybackControlsAutoHide.maxInterval)
    }

    @Test func showsMediaBottomProgressBarDefaultsOnAndNotifies() {
        let original = SettingsStore.shared.showsMediaBottomProgressBar
        defer { SettingsStore.shared.showsMediaBottomProgressBar = original }

        // 未写入用户偏好时走注册默认值：开启。
        UserDefaults.standard.removeObject(forKey: "showsMediaBottomProgressBar")
        #expect(SettingsStore.shared.showsMediaBottomProgressBar == true)

        var changeCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .showsMediaBottomProgressBarDidChange, object: nil, queue: .main
        ) { _ in changeCount += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        SettingsStore.shared.showsMediaBottomProgressBar = false
        #expect(SettingsStore.shared.showsMediaBottomProgressBar == false)
        #expect(changeCount == 1)

        // 相同值写入不重复发布通知。
        SettingsStore.shared.showsMediaBottomProgressBar = false
        #expect(changeCount == 1)

        SettingsStore.shared.showsMediaBottomProgressBar = true
        #expect(SettingsStore.shared.showsMediaBottomProgressBar == true)
        #expect(changeCount == 2)
    }

    @Test func playingAudioCloseRemembersOnlyConfirmedChoices() throws {
        let settings = SettingsStore.shared
        let keep = settings.keepAudioPlayingInBackground
        let confirm = settings.confirmClosingPlayingAudio
        defer {
            settings.keepAudioPlayingInBackground = keep
            settings.confirmClosingPlayingAudio = confirm
        }
        let state = AppState(isIncognito: true)
        let controller = FloatingWindowController(appState: state)
        defer { controller.close() }
        let delegate = AppDelegate()
        settings.keepAudioPlayingInBackground = false
        settings.confirmClosingPlayingAudio = true
        #expect(!delegate.applyPlayingAudioCloseResponse(.alertThirdButtonReturn, rememberChoice: true, for: controller))
        #expect(settings.confirmClosingPlayingAudio)
        #expect(!settings.keepAudioPlayingInBackground)
        #expect(!delegate.applyPlayingAudioCloseResponse(.alertFirstButtonReturn, rememberChoice: false, for: controller))
        #expect(settings.confirmClosingPlayingAudio)
        #expect(!settings.keepAudioPlayingInBackground)
        #expect(!delegate.applyPlayingAudioCloseResponse(.alertFirstButtonReturn, rememberChoice: true, for: controller))
        #expect(settings.keepAudioPlayingInBackground)
        #expect(!settings.confirmClosingPlayingAudio)
        #expect(UserDefaults.standard.bool(forKey: "keepAudioPlayingInBackground"))
        #expect(delegate.applyPlayingAudioCloseResponse(.alertSecondButtonReturn, rememberChoice: true, for: controller))
        #expect(!settings.keepAudioPlayingInBackground)
        #expect(!settings.confirmClosingPlayingAudio)
    }

    @Test func backgroundAudioCloseMinimizesCurrentFolderContentAndRestoresOriginalWindow() async throws {
        let settings = SettingsStore.shared
        let keep = settings.keepAudioPlayingInBackground
        let confirm = settings.confirmClosingPlayingAudio
        defer {
            settings.keepAudioPlayingInBackground = keep
            settings.confirmClosingPlayingAudio = confirm
        }
        settings.keepAudioPlayingInBackground = true
        // 后台播放开关优先于询问设置。
        settings.confirmClosingPlayingAudio = true
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = root.appendingPathComponent("track.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: audio, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100))
            let samples = try #require(buffer.floatChannelData?[0])
            samples.update(repeating: 0, count: Int(buffer.frameCapacity))
            buffer.frameLength = buffer.frameCapacity
            for _ in 0..<20 { try file.write(from: buffer) }
        }
        let state = AppState(isIncognito: true)
        state.openFileCollection([audio], roots: [root])
        defer { state.resetContent() }
        let session = try #require(state.archiveSession)
        for _ in 0..<300 where session.busy { try await Task.sleep(for: .milliseconds(10)) }
        let item = try #require(session.contribution.items.first { $0.title == "track.wav" })
        session.select(item.id)
        let preview = try #require(session.preview)
        for _ in 0..<300 where !preview.isAudioDocument || preview.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.readingState === preview)
        #expect(!state.isMediaPlaying)
        try await verifyBackgroundAudioMinimizeAndRestore(state)

        let standalone = AppState(isIncognito: true)
        standalone.imageURL = audio
        standalone.originalImageName = audio.lastPathComponent
        try await verifyBackgroundAudioMinimizeAndRestore(standalone)
    }

    private func verifyBackgroundAudioMinimizeAndRestore(_ state: AppState) async throws {
        let controller = FloatingWindowController(appState: state)
        let other = FloatingWindowController(appState: AppState(isIncognito: true))
        defer { controller.close(); other.close() }
        let delegate = AppDelegate()
        delegate.windowControllers = [controller, other]
        controller.showWindow(nil)
        other.showWindow(nil)
        let window = try #require(controller.window)
        let readingState = state.readingState
        for _ in 0..<100 where readingState.agentMediaController == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let playback = try #require(readingState.agentMediaController)
        playback.play()
        for _ in 0..<100 where !readingState.isMediaPlaying {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(readingState.isMediaPlaying)
        #expect(!delegate.confirmClosingPlayingAudio(for: controller))
        try await expectMiniaturized(true, window: window)
        #expect(readingState.isMediaPlaying)
        controller.showWindow(nil)
        try await expectMiniaturized(false, window: window)
        #expect(controller.window === window)
        #expect(state.readingState === readingState)
        #expect(readingState.agentMediaController === playback)
        #expect(readingState.isMediaPlaying)
        #expect(delegate.windowControllers.count == 2)

        playback.pause()
        readingState.isMediaPlaying = false
        #expect(delegate.confirmClosingPlayingAudio(for: controller))
        readingState.isMediaPlaying = true
        readingState.imageURL = URL(fileURLWithPath: "/tmp/video.mp4")
        readingState.originalImageName = "video.mp4"
        #expect(delegate.confirmClosingPlayingAudio(for: controller))
    }

    @Test func minimizedPinnedFoilKeepsItsSidebarAndRemainsAvailable() async throws {
        let state = AppState(isIncognito: true)
        state.isPinned = true
        state.navigatorPanelVisibilityMode = .always
        state.builtInNavigatorContributions = [
            NavigatorContribution(id: "builtin.minimize-test", titleLocalizationKey: "Navigator",
                                  style: .flat, items: [NavigatorItem(id: "one", title: "One")])
        ]
        let controller = FloatingWindowController(appState: state)
        defer { controller.close() }
        let delegate = AppDelegate()
        delegate.windowControllers = [controller]
        controller.showWindow(nil)
        let window = try #require(controller.window)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        controller.restoreAfterApplicationUnhide()
        let sidebar = try #require(window.childWindows?.first)
        let frame = window.frame
        #expect(window.level == .floating)

        controller.minimizeFoil()
        try await expectMiniaturized(true, window: window)
        #expect(!sidebar.isVisible)
        #expect(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        #expect(delegate.windowControllers.count == 1)

        controller.showWindow(nil)
        try await expectMiniaturized(false, window: window)
        #expect(controller.window === window)
        #expect(window.level == .floating)
        #expect(window.frame == frame)
        #expect(sidebar.parent === window)
        #expect(sidebar.isVisible)
    }

    private func expectMiniaturized(_ expected: Bool, window: NSWindow) async throws {
        // 最小化与还原由 WindowServer 动画异步完成。
        for _ in 0..<100 {
            if window.isMiniaturized == expected, window.isVisible != expected { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(window.isMiniaturized == expected)
        #expect(window.isVisible != expected)
    }

    @Test func confirmClosingPlayingAudioDefaultsOnAndPersists() {
        let original = SettingsStore.shared.confirmClosingPlayingAudio
        defer { SettingsStore.shared.confirmClosingPlayingAudio = original }

        // 未写入用户偏好时走注册默认值：开启。
        UserDefaults.standard.removeObject(forKey: "confirmClosingPlayingAudio")
        #expect(SettingsStore.shared.confirmClosingPlayingAudio == true)

        // ⌘W 提示里的“不再提示”与设置面板共用该键，写入后应立即生效。
        SettingsStore.shared.confirmClosingPlayingAudio = false
        #expect(SettingsStore.shared.confirmClosingPlayingAudio == false)
        #expect(UserDefaults.standard.object(forKey: "confirmClosingPlayingAudio") as? Bool == false)
    }

    @Test func fullScreenLifecycleKeepsWindowedBorderAndFramePreferences() throws {
        let state = AppState()
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("fullscreen.svg")
        try Data("<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'></svg>".utf8).write(to: image)
        state.openImage(url: image)
        state.showBorder = true
        state.isPinned = true
        state.builtInNavigatorContributions = [
            NavigatorContribution(
                id: "builtin.fullscreen-test",
                titleLocalizationKey: "Navigator",
                style: .flat,
                items: [NavigatorItem(id: "one", title: "One")]
            )
        ]
        state.navigatorPanelVisibilityMode = .always

        let controller = FloatingWindowController(appState: state)
        controller.showWindow(nil)
        controller.restoreAfterApplicationUnhide()
        let window = try #require(controller.window)
        let originalFrame = window.frame
        let windowedFrame = window.frameDescriptor
        let companionPanel = try #require(window.childWindows?.first)
        #expect(controller.isNavigatorPanelVisible)
        #expect(state.effectiveShowBorder)

        controller.windowWillEnterFullScreen(
            Notification(name: NSWindow.willEnterFullScreenNotification, object: window)
        )
        #expect(state.isFullScreen)
        #expect(state.isTransitioningFullScreen)
        #expect(state.showBorder)
        #expect(!state.effectiveShowBorder)
        #expect(controller.isNavigatorPanelVisible)
        #expect(!companionPanel.isVisible)
        #expect(!window.hasShadow)

        window.setFrame(NSRect(x: 0, y: 0, width: 1600, height: 900), display: false)
        controller.windowDidEnterFullScreen(
            Notification(name: NSWindow.didEnterFullScreenNotification, object: window)
        )
        #expect(controller.isNavigatorPanelVisible)
        #expect(!state.isTransitioningFullScreen)

        controller.windowWillExitFullScreen(
            Notification(name: NSWindow.willExitFullScreenNotification, object: window)
        )
        controller.windowDidExitFullScreen(
            Notification(name: NSWindow.didExitFullScreenNotification, object: window)
        )
        #expect(!state.isFullScreen)
        #expect(!state.isTransitioningFullScreen)
        #expect(state.showBorder)
        #expect(state.effectiveShowBorder)
        #expect(state.windowFrame == windowedFrame)
        #expect(window.hasShadow)
        #expect(window.level == .floating)
        #expect(window.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(window.collectionBehavior.contains(.fullScreenAuxiliary))

        state.showBorder = false
        state.isFullScreen = true
        #expect(!state.effectiveShowBorder)
        state.isFullScreen = false
        #expect(!state.effectiveShowBorder)

        window.setFrame(originalFrame, display: false)
        controller.close()
    }

    @Test func borderlessFoilSuppressesWindowShadowToAvoidContourHairline() async throws {
        let state = AppState()
        let historyID = state.id
        state.originalImageName = "shadow-test.svg"
        state.imageURL = URL(fileURLWithPath: "/tmp/shadow-test.svg")
        state.showBorder = false

        let controller = FloatingWindowController(appState: state)
        defer {
            controller.close()
            // 边框切换会写共享历史库；与其它用例一样清掉自己写入的条目，避免干扰并行运行的套件。
            HistoryManager.shared.removeFromHistory(state.toConfig())
            if let config = HistoryRepository.shared.config(id: historyID) {
                HistoryManager.shared.removeFromHistory(config)
            }
        }
        let window = try #require(controller.window)

        // 无边框透明内容箔片不画系统窗口阴影（阴影会沿内容轮廓描出细黑线）；等一个主线程回合看稳定态。
        try await Task.sleep(for: .milliseconds(50))
        #expect(!window.hasShadow)

        // 切回有边框立即恢复阴影；全屏期间无阴影，退出后按边框状态恢复。
        state.showBorder = true
        #expect(window.hasShadow)

        controller.windowWillEnterFullScreen(
            Notification(name: NSWindow.willEnterFullScreenNotification, object: window)
        )
        #expect(!window.hasShadow)
        controller.windowDidExitFullScreen(
            Notification(name: NSWindow.didExitFullScreenNotification, object: window)
        )
        #expect(window.hasShadow)

        state.showBorder = false
        #expect(!window.hasShadow)
    }

    @Test func audioOverrideIsSelectedAndFallsBackToBuiltInAfterFailure() async throws {
        let resolver = ProviderResolver()
        resolver.register(BuiltInAudioProvider())
        let enhancer = LocalTestExtension.register(in: resolver)
        let request = ContentRequest.singleFile(.init(url: URL(fileURLWithPath: "/tmp/Test.mp3")))

        let resolution = try resolver.resolve(request, preferredProviderID: "test.audio-enhancer")
        #expect(resolution.selectedProviderID == "test.audio-enhancer")
        #expect(resolution.reason == .userPreference)
        #expect(resolution.fallbackProviderIDs.first == "builtin.audio")

        let enhanced = try await resolver.makeSession(
            for: request,
            preferredProviderID: "test.audio-enhancer"
        )
        #expect(enhanced.session.providerID == "test.audio-enhancer")
        #expect(enhanced.session.commands.map(\.id) == ["test.audio-enhancer.toggle"])

        enhancer.failSessionCreation = true
        let fallback = try await resolver.makeSession(
            for: request,
            preferredProviderID: "test.audio-enhancer"
        )
        #expect(fallback.session.providerID == "builtin.audio")
        #expect(fallback.failures.map(\.providerID) == ["test.audio-enhancer"])
    }

    @Test func stateStoreNamespacesVersionsLimitsAndPreservesCorruptState() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ExtensionStateStore(rootDirectory: directory, payloadLimit: 16)
        let payload = Data("session".utf8)
        let reference = try store.save(
            extensionID: LocalTestExtension.identifier,
            schemaVersion: 2,
            payload: payload
        )
        let loadedEnvelope = try store.load(extensionID: LocalTestExtension.identifier, reference: reference)
        let loaded = try #require(loadedEnvelope)
        #expect(loaded.schemaVersion == 2)
        #expect(loaded.payload == payload)

        #expect(throws: ExtensionStateStoreError.payloadTooLarge(limit: 16)) {
            try store.save(
                extensionID: LocalTestExtension.identifier,
                schemaVersion: 1,
                payload: Data(repeating: 0, count: 17)
            )
        }

        let stateURL = directory
            .appendingPathComponent(LocalTestExtension.identifier)
            .appendingPathComponent(reference)
            .appendingPathExtension("json")
        try Data("corrupt".utf8).write(to: stateURL)
        #expect(try store.load(extensionID: LocalTestExtension.identifier, reference: reference) == nil)
        #expect(FileManager.default.fileExists(atPath: stateURL.path))
    }

    @Test(arguments: ["PCM→PCM", "PCM→DSD", "DSD→PCM", "DSD→DSD"])
    func exclusiveDeviceHandoffWaitsForOldOutput(pair: String) async throws {
        let coordinator = ExclusivePlaybackCoordinator()
        let first = UUID(), second = UUID()
        var events: [String] = []
        try await coordinator.perform(deviceID: "dac", ownerID: first, pause: {
            events.append("pause")
            await Task.yield()
            events.append("released")
        }, start: { events.append(pair) })
        try await coordinator.perform(deviceID: "dac", ownerID: second, pause: {}, start: {
            #expect(events == [pair, "pause", "released"])
            events.append("new playback")
        })
        #expect(events.last == "new playback")
    }

    @Test func exclusiveDeviceHandoffLeavesOtherDACAndReleasedSystemRouteAlone() async throws {
        let coordinator = ExclusivePlaybackCoordinator()
        let first = UUID(), second = UUID(), third = UUID()
        var paused: [String] = []
        try await coordinator.perform(deviceID: "a", ownerID: first, pause: { paused.append("a") }, start: {})
        try await coordinator.perform(deviceID: "b", ownerID: second, pause: { paused.append("b") }, start: {})
        #expect(paused.isEmpty)
        // 切回系统默认后不再登记独占；随后接管该 DAC 不应暂停系统输出。
        coordinator.release(ownerID: first)
        try await coordinator.perform(deviceID: "a", ownerID: third, pause: {}, start: {})
        #expect(paused.isEmpty)
        try await coordinator.perform(deviceID: "b", ownerID: UUID(), pause: {}, start: {})
        #expect(paused == ["b"])
    }

    @Test func exclusiveDeviceHandoffSerializesRapidClaimsAndIgnoresOldRelease() async throws {
        let coordinator = ExclusivePlaybackCoordinator()
        let first = UUID(), second = UUID()
        var events: [String] = []
        let a = Task { @MainActor in
            try await coordinator.perform(deviceID: "dac", ownerID: first,
                pause: { events.append("pause a") }, start: {
                    events.append("start a")
                    await Task.yield()
                    events.append("ready a")
                })
        }
        while events.isEmpty { await Task.yield() }
        let b = Task { @MainActor in
            try await coordinator.perform(deviceID: "dac", ownerID: second,
                pause: { events.append("pause b") }, start: { events.append("start b") })
        }
        try await a.value
        try await b.value
        coordinator.release(ownerID: first)
        try await coordinator.perform(deviceID: "dac", ownerID: UUID(), pause: {}, start: {})
        #expect(events == ["start a", "ready a", "pause a", "start b", "pause b"])
    }

    @Test(arguments: [false, true])
    func historyRebuildsExternalExtensionSessionFromSavedRequest(reusesWindow: Bool) async throws {
        let provider = HistoryRestoreTestProvider()
        ExtensionHost.shared.resolver.register(provider)
        defer { ExtensionHost.shared.resolver.unregister(providerID: provider.descriptor.id) }

        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("album.historydsd")
        try Data("DSD".utf8).write(to: sourceURL)
        try Data("PCM".utf8).write(to: directory.appendingPathComponent("one.mp3"))
        let savedSession = ContentSession(
            extensionID: provider.descriptor.extensionID,
            providerID: provider.descriptor.id,
            request: .singleFile(.init(url: sourceURL, securityScopedBookmark: Data([1, 2, 3]))),
            presentation: .text(titleKey: "Test", body: sourceURL.lastPathComponent)
        )
        let reference = "history-\(UUID().uuidString.lowercased())"
        try ExtensionHost.shared.stateStore.save(
            extensionID: try #require(provider.descriptor.extensionID),
            schemaVersion: 1,
            payload: JSONEncoder().encode(savedSession),
            reference: reference
        )
        let stateFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("foofoil/ExtensionState", isDirectory: true)
            .appendingPathComponent(try #require(provider.descriptor.extensionID), isDirectory: true)
            .appendingPathComponent(reference)
            .appendingPathExtension("json")
        defer { try? FileManager.default.removeItem(at: stateFile) }

        let historyID = UUID()
        let selectedItem = FileListItem(id: "dsd", path: sourceURL.path, displayName: "DSD")
        let list = FileListState(kind: .audio, items: [
            FileListItem(id: "pcm", path: directory.appendingPathComponent("one.mp3").path, displayName: "PCM"),
            selectedItem
        ], currentID: selectedItem.id, title: "Mixed audio")
        let config = WindowConfig(
            id: historyID,
            originalImageName: sourceURL.lastPathComponent,
            contentKind: .extensionContent,
            extensionID: provider.descriptor.extensionID,
            extensionStateReference: reference,
            fileList: list
        )
        let state: AppState
        if reusesWindow {
            state = AppState()
            state.loadConfig(config)
        } else {
            state = AppState(config: config)
        }
        for _ in 0..<100 where state.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }

        let restored = try #require(state.extensionSession)
        #expect(!state.isLoading)
        #expect(!state.resumesMediaPlaybackOnActivation)
        #expect(state.id == historyID)
        #expect(restored.id != savedSession.id)
        #expect(restored.providerID == provider.descriptor.id)
        #expect(restored.request == savedSession.request)
        #expect(state.fileList?.currentID == selectedItem.id)
        #expect(state.fileList?.items.map(\.id) == list.items.map(\.id))
        #expect(state.fileList?.title == list.title)
        state.extensionSession = nil
        HistoryManager.shared.removeFromHistory(state.toConfig())
    }

    @Test func loadingAnotherConfigInvalidatesPendingExtensionRestore() async throws {
        let state = AppState()
        let id = state.id
        let saved = ContentSession(
            extensionID: "app.foofoil.extension.history-restore-test",
            providerID: "test.history-extension-restore",
            request: .singleFile(.init(url: URL(fileURLWithPath: "/tmp/album.historydsd"))),
            presentation: .text(titleKey: "Test", body: "old")
        )
        state.rebuildExternalExtensionSession(from: saved, stateReference: "pending", expectedStateID: id)
        state.loadConfig(WindowConfig(id: id, text: "replacement"))
        // 旧任务结束不能清除后续路由的加载状态，或把新内容换成错误占位。
        state.isLoading = true
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.isLoading)
        #expect(state.extensionSession == nil)
        #expect(state.text == "replacement")
        HistoryManager.shared.removeFromHistory(state.toConfig())
    }

    /// SACD ISO 靠 sniff 读文件头匹配；文件移动后 request.url 是旧路径，
    /// 必须用书签解析后的真实位置做匹配，否则历史恢复直接 noProvider。
    @Test func sniffMatchingUsesBookmarkResolvedURLForMovedFiles() async throws {
        let provider = SniffHistoryTestProvider()
        ExtensionHost.shared.resolver.register(provider)
        defer { ExtensionHost.shared.resolver.unregister(providerID: provider.descriptor.id) }

        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let realURL = directory.appendingPathComponent("disc.isotest")
        try Data("SACDMTOC".utf8).write(to: realURL)
        let bookmark = try realURL.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let staleURL = directory.appendingPathComponent("moved-away.isotest")
        let request = ContentRequest.singleFile(.init(url: staleURL, securityScopedBookmark: bookmark))

        // 历史重建链路：resolve + 建会话在 stale URL 下仍须成功。
        let outcome = try await ExtensionHost.shared.resolver.makeSession(for: request)
        #expect(outcome.session.providerID == provider.descriptor.id)
        #expect(outcome.session.request == request)

        // 无书签时旧路径确实不存在，不应误匹配。
        let staleOnly = ContentRequest.singleFile(.init(url: staleURL))
        #expect(!ExtensionHost.shared.resolver.candidates(for: staleOnly).contains {
            $0.descriptor.id == provider.descriptor.id
        })
    }

    @Test(arguments: [true, false])
    func missingOrReplacedSniffResourceRestoreDegradesToUnavailable(missing: Bool) async throws {
        let provider = SniffHistoryTestProvider()
        ExtensionHost.shared.resolver.register(provider)
        defer { ExtensionHost.shared.resolver.unregister(providerID: provider.descriptor.id) }

        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("disc.isotest")
        try Data("SACDMTOC".utf8).write(to: sourceURL)
        let savedSession = ContentSession(
            extensionID: provider.descriptor.extensionID,
            providerID: provider.descriptor.id,
            request: .singleFile(.init(url: sourceURL)),
            presentation: .text(titleKey: "Test", body: sourceURL.lastPathComponent)
        )
        let reference = "history-\(UUID().uuidString.lowercased())"
        try ExtensionHost.shared.stateStore.save(
            extensionID: try #require(provider.descriptor.extensionID),
            schemaVersion: 1,
            payload: JSONEncoder().encode(savedSession),
            reference: reference
        )
        let stateFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("foofoil/ExtensionState", isDirectory: true)
            .appendingPathComponent(try #require(provider.descriptor.extensionID), isDirectory: true)
            .appendingPathComponent(reference)
            .appendingPathExtension("json")
        defer { try? FileManager.default.removeItem(at: stateFile) }

        if missing {
            try FileManager.default.removeItem(at: sourceURL)
        } else {
            try Data("ISO".utf8).write(to: sourceURL)
        }

        let historyID = UUID()
        let state = AppState(config: WindowConfig(
            id: historyID,
            originalImageName: sourceURL.lastPathComponent,
            contentKind: .extensionContent,
            extensionID: provider.descriptor.extensionID,
            extensionStateReference: reference
        ))
        for _ in 0..<100 where state.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }

        let restored = try #require(state.extensionSession)
        #expect(!state.isLoading)
        #expect(restored.id != savedSession.id)
        #expect(restored.providerID == "unavailable")
        #expect(restored.presentation == .unavailable(
            titleKey: "Extension Session Unavailable",
            messageKey: "Extension Session Restore Failed"
        ))
        #expect(restored.stateReference == reference)
        HistoryManager.shared.removeFromHistory(state.toConfig())
    }

    /// 扩展音频不占用 imageURL，视图读元数据/内嵌封面靠建会话时接管的文件授权；
    /// 重建后必须持有，否则重开历史只有声音没有封面。
    @Test func extensionAudioFileAccessHeldAfterHistoryRebuild() async throws {
        let provider = HistoryRestoreTestProvider()
        ExtensionHost.shared.resolver.register(provider)
        defer { ExtensionHost.shared.resolver.unregister(providerID: provider.descriptor.id) }

        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("track.historydsd")
        try Data("DSD".utf8).write(to: sourceURL)
        let bookmark = try sourceURL.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let savedSession = ContentSession(
            extensionID: provider.descriptor.extensionID,
            providerID: provider.descriptor.id,
            request: .singleFile(.init(url: sourceURL, securityScopedBookmark: bookmark)),
            presentation: .text(titleKey: "Test", body: sourceURL.lastPathComponent)
        )
        let reference = "history-access-\(UUID().uuidString.lowercased())"
        try ExtensionHost.shared.stateStore.save(
            extensionID: try #require(provider.descriptor.extensionID),
            schemaVersion: 1,
            payload: JSONEncoder().encode(savedSession),
            reference: reference
        )
        let stateFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("foofoil/ExtensionState", isDirectory: true)
            .appendingPathComponent(try #require(provider.descriptor.extensionID), isDirectory: true)
            .appendingPathComponent(reference)
            .appendingPathExtension("json")
        defer { try? FileManager.default.removeItem(at: stateFile) }

        let historyID = UUID()
        let state = AppState(config: WindowConfig(
            id: historyID,
            originalImageName: sourceURL.lastPathComponent,
            contentKind: .extensionContent,
            extensionID: provider.descriptor.extensionID,
            extensionStateReference: reference
        ))
        for _ in 0..<100 where state.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(!state.isLoading)
        #expect(state.accessingVideoURL?.resolvingSymlinksInPath() == sourceURL.resolvingSymlinksInPath())
        #expect(FileManager.default.isReadableFile(atPath: sourceURL.path))
        state.stopVideoAccess()
        state.extensionSession = nil
        HistoryManager.shared.removeFromHistory(state.toConfig())
    }

    /// 宿主统一音频列表（含经扩展播放的 DSF/DFF/SACD）按列表类型归类，
    /// 扩展单文件按扩展内容归类，不再误判为笔记。
    @Test func contentKindInferenceCoversExtensionAudio() {
        let items = [
            FileListItem(id: "one", path: "/tmp/one.dsf", displayName: "one.dsf"),
            FileListItem(id: "two", path: "/tmp/two.dsf", displayName: "two.dsf")
        ]
        let list = FileListState(kind: .audio, items: items, currentID: "one", title: "DSF")
        #expect(HistoryContentKind.infer(from: WindowConfig(
            id: UUID(), originalImageName: "one.dsf",
            extensionID: "app.foofoil.extension.hifi", fileList: list
        )) == .audio)
        #expect(HistoryContentKind.infer(from: WindowConfig(
            id: UUID(), originalImageName: "one.dsf",
            extensionID: "app.foofoil.extension.hifi"
        )) == .extensionContent)
        #expect(HistoryContentKind.infer(from: WindowConfig(
            id: UUID(), imagePath: "/tmp/one.flac", originalImageName: "one.flac"
        )) == .audio)
        #expect(HistoryContentKind.infer(from: WindowConfig(id: UUID(), text: "hello")) == .text)
    }

    /// EPUB 历史按电子书归类，标题取原始文件名而不是"无标题笔记"。
    @Test func extensionDocumentHistoryUsesFileName() {
        let config = WindowConfig(
            id: UUID(),
            originalImageName: "Programming Rust.epub",
            extensionID: "app.foofoil.extension.ebook"
        )
        #expect(HistoryContentKind.infer(from: config) == .ebook)
        #expect(HistoryContentKind.ebook.symbolName == "text.book.closed")
        #expect(config.historyMenuDisplayName == "Programming Rust.epub")
    }

    /// kind 改为 .audio 后，剪枝必须认宿主列表项：有存活项保留，全丢才移除。
    @Test func recentKeepsExtensionAudioListWhileAnyItemAlive() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let live = directory.appendingPathComponent("live.dsf")
        try Data("DSD".utf8).write(to: live)
        let repository = HistoryRepository(databaseURL: directory.appendingPathComponent("history.sqlite3"))

        let aliveID = UUID()
        let aliveItems = [
            FileListItem(id: "a1", path: live.path, displayName: "live.dsf"),
            FileListItem(id: "a2", path: directory.appendingPathComponent("gone.dsf").path, displayName: "gone.dsf")
        ]
        repository.upsert(WindowConfig(
            id: aliveID, originalImageName: "live.dsf",
            extensionID: "app.foofoil.extension.hifi",
            extensionStateReference: "ref-alive",
            fileList: FileListState(kind: .audio, items: aliveItems, currentID: "a1")
        ))
        let deadID = UUID()
        let deadItems = [
            FileListItem(id: "d1", path: "/nonexistent/dead1.dsf", displayName: "dead1.dsf"),
            FileListItem(id: "d2", path: "/nonexistent/dead2.dsf", displayName: "dead2.dsf")
        ]
        repository.upsert(WindowConfig(
            id: deadID, originalImageName: "dead1.dsf",
            extensionID: "app.foofoil.extension.hifi",
            extensionStateReference: "ref-dead",
            fileList: FileListState(kind: .audio, items: deadItems, currentID: "d1")
        ))

        let ids = Set(repository.recent(limit: 30).map(\.id))
        #expect(ids.contains(aliveID))
        #expect(ids.contains(deadID))
        #expect(repository.config(id: deadID)?.resolvingFileReferences().missing == true)
    }

    /// 无 imagePath 的扩展音频也进媒体卡：有缩略图显示封面，否则按 kind 显示音视频占位；
    /// 纯文本才走文字卡，避免 DSF 列表显示为空白卡。
    @Test func historyCardShowsMediaWithoutImagePath() {
        let items = [
            FileListItem(id: "one", path: "/tmp/one.dsf", displayName: "one.dsf"),
            FileListItem(id: "two", path: "/tmp/two.dsf", displayName: "two.dsf")
        ]
        let audioList = FileListState(kind: .audio, items: items, currentID: "one", title: "DSF")
        let dsfConfig = WindowConfig(
            id: UUID(), originalImageName: "one.dsf",
            extensionID: "app.foofoil.extension.hifi", fileList: audioList
        )
        #expect(dsfConfig.imagePath == nil)
        // 缩略图已就绪（无论 kind 新旧）都渲染封面。
        #expect(HistoryCardView.shouldShowMediaCard(config: dsfConfig, hasLoadedImage: true))
        #expect(HistoryCardView.shouldShowMediaCard(
            config: WindowConfig(id: dsfConfig.id, originalImageName: "one.dsf"),
            hasLoadedImage: true
        ))
        // 音频列表即使缩略图还没生成，也显示音频占位而不是空白卡。
        #expect(HistoryCardView.shouldShowMediaCard(config: dsfConfig, hasLoadedImage: false))
        // 有 imagePath 的图片不受影响；纯文本仍走文字卡。
        #expect(HistoryCardView.shouldShowMediaCard(
            config: WindowConfig(id: UUID(), imagePath: "/tmp/a.png", originalImageName: "a.png"),
            hasLoadedImage: false
        ))
        #expect(!HistoryCardView.shouldShowMediaCard(
            config: WindowConfig(id: UUID(), text: "hello"),
            hasLoadedImage: false
        ))
    }

    @Test func historyItemHoverKeepsNewerItemWhenExitArrivesLate() {
        let first = UUID()
        let second = UUID()
        let hovered = HistoryItemHover.nextID(current: nil, itemID: first, hovering: true)
        #expect(hovered == first)
        // 先进入第二项，再收到第一项的 exited：不得把第二项清掉。
        let moved = HistoryItemHover.nextID(current: hovered, itemID: second, hovering: true)
        #expect(moved == second)
        #expect(HistoryItemHover.nextID(current: moved, itemID: first, hovering: false) == second)
        #expect(HistoryItemHover.nextID(current: moved, itemID: second, hovering: false) == nil)
    }

    @Test func hoverTrackingNSViewPublishesOnlyStateChangesAndUsesBounds() {
        var published: [Bool] = []
        let view = HoverTrackingNSView(frame: NSRect(x: 0, y: 0, width: 60, height: 75))
        view.onHoverChanged = { published.append($0) }

        view.updateHoverState(isInside: true)
        view.updateHoverState(isInside: true)
        view.updateHoverState(isInside: false)
        view.updateHoverState(isInside: false)
        view.updateHoverState(isInside: true)
        #expect(published == [true, false, true])

        #expect(view.isPointInside(NSPoint(x: 30, y: 30)))
        #expect(view.isPointInside(NSPoint(x: 0, y: 0)))
        #expect(view.isPointInside(NSPoint(x: 59.9, y: 74.9)))
        #expect(!view.isPointInside(NSPoint(x: -0.1, y: 30)))
        #expect(!view.isPointInside(NSPoint(x: 60, y: 30)))
        #expect(!view.isPointInside(NSPoint(x: 30, y: 75)))
    }

    @Test func hoverTrackingIgnoresPointerOnceItLeavesTheWindowFrame() {
        let windowFrame = NSRect(x: 100, y: 80, width: 400, height: 300)
        let viewBounds = NSRect(x: 0, y: 0, width: 60, height: 75)
        #expect(
            HoverTrackingNSView.isPointerInsideItem(
                screenPoint: NSPoint(x: 130, y: 100),
                windowFrame: windowFrame,
                pointInView: NSPoint(x: 20, y: 20),
                viewBounds: viewBounds
            )
        )
        // 鼠标已离开箔边，即使换算后的视图坐标仍落在卡片上，也不再算悬停。
        #expect(
            !HoverTrackingNSView.isPointerInsideItem(
                screenPoint: NSPoint(x: 90, y: 100),
                windowFrame: windowFrame,
                pointInView: NSPoint(x: 20, y: 20),
                viewBounds: viewBounds
            )
        )
        #expect(
            !HoverTrackingNSView.isPointerInsideItem(
                screenPoint: NSPoint(x: 130, y: 100),
                windowFrame: windowFrame,
                pointInView: NSPoint(x: -1, y: 20),
                viewBounds: viewBounds
            )
        )
    }

    /// 无 imagePath 的扩展音频走不到后台索引，展示中的封面是唯一的缩略图来源。
    @Test @MainActor func displayedArtworkPersistsAsHistoryThumbnail() throws {
        let state = AppState()
        let image = NSImage(size: NSSize(width: 8, height: 8))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.unlockFocus()

        state.persistDisplayedArtworkForHistory(image)
        let thumbnail = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("foofoil", isDirectory: true)
            .appendingPathComponent("Thumbnails", isDirectory: true)
            .appendingPathComponent("\(state.id.uuidString).heic")
        #expect(FileManager.default.fileExists(atPath: thumbnail.path))
        // 已有缩略图时不再重复写入。
        state.persistDisplayedArtworkForHistory(image)
        #expect(FileManager.default.fileExists(atPath: thumbnail.path))
        state.stopVideoAccess()
        state.extensionSession = nil
        HistoryManager.shared.removeFromHistory(state.toConfig())
        #expect(!FileManager.default.fileExists(atPath: thumbnail.path))
    }

    @Test func windowConfigDecodingKeepsBackwardCompatibility() throws {
        let legacy = WindowConfig(id: UUID(), text: "legacy")
        let encoded = try JSONEncoder().encode(legacy)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "navigatorPanelSide")
        object.removeValue(forKey: "navigatorPanelVisibilityMode")
        object.removeValue(forKey: "navigatorPanelWidth")
        object.removeValue(forKey: "fileList")
        object.removeValue(forKey: "mediaPlaybackMode")
        object.removeValue(forKey: "isVideoLooping")
        let decoded = try JSONDecoder().decode(
            WindowConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )

        #expect(decoded.extensionID == nil)
        #expect(decoded.extensionStateReference == nil)
        #expect(decoded.navigatorPanelSide == .right)
        #expect(decoded.navigatorPanelVisibilityMode == .onHover)
        #expect(decoded.navigatorPanelWidth == NavigatorPanelMetrics.defaultWidth)
        #expect(decoded.fileList == nil)
        #expect(decoded.mediaPlaybackMode == .singleLoop)
        #expect(decoded.text == "legacy")
    }

    @Test func historyDatabaseRoundTripsExtensionStateReference() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try HistoryDatabase(databaseURL: directory.appendingPathComponent("history.sqlite3"))
        let config = WindowConfig(
            id: UUID(),
            originalImageName: "Test.foo",
            extensionID: LocalTestExtension.identifier,
            extensionStateReference: "session-state",
            navigatorPanelSide: .left,
            navigatorPanelVisibilityMode: .always,
            navigatorPanelWidth: 312
        )

        try database.upsert(config)
        let storedConfig = try database.config(id: config.id)
        let restored = try #require(storedConfig)

        #expect(restored.contentKind == .extensionContent)
        #expect(restored.extensionID == LocalTestExtension.identifier)
        #expect(restored.extensionStateReference == "session-state")
        #expect(restored.navigatorPanelSide == .left)
        #expect(restored.navigatorPanelVisibilityMode == .always)
        #expect(restored.navigatorPanelWidth == 312)
    }

    @Test func sandboxedXPCServiceNegotiatesAPIAndTransfersBookmarkMessage() async throws {
        let connection = ExtensionProcessConnection(
            serviceName: "com.markonce.foofoil.TestExtensionService"
        )
        let handshake = try await connection.handshake()
        #expect(handshake.extensionID == LocalTestExtension.identifier)
        #expect(handshake.negotiatedAPI == ExtensionAPI.v1)

        let request = ContentRequest.fileCollection([
            ExtensionResource(
                url: URL(fileURLWithPath: "/tmp/one.foo"),
                securityScopedBookmark: Data([0xF0, 0x0F])
            ),
            ExtensionResource(url: URL(fileURLWithPath: "/tmp/two.foo"))
        ])
        #expect(try await connection.createSession(for: request) == request)
    }
}

private final class ExtensionAudioListTestProvider: ContentProvider {
    let descriptor = ProviderDescriptor(
        id: "test.extension-audio-list",
        extensionID: "app.foofoil.extension.audio-list-test",
        role: .primary,
        fallbackProviderID: nil,
        enhancementDomain: "audio",
        contentFamily: .audio,
        filenameExtensions: ["dsf", "dff"],
        isEnabled: true,
        isRuntimeAvailable: true
    )

    func match(_ request: ContentRequest) -> ProviderMatch? {
        let ext = request.primaryFileURL?.pathExtension.lowercased()
        guard ext == "dsf" || ext == "dff" else { return nil }
        return ProviderMatch(strength: .fileExtension, explanation: "filename-extension:\(ext ?? "")")
    }

    func makeSession(for request: ContentRequest, negotiatedAPI: UInt32) async throws -> ContentSession {
        ContentSession(
            extensionID: descriptor.extensionID,
            providerID: descriptor.id,
            request: request,
            presentation: .text(titleKey: "Test", body: "DSD")
        )
    }
}

private final class HistoryRestoreTestProvider: ContentProvider {
    let descriptor = ProviderDescriptor(
        id: "test.history-extension-restore",
        extensionID: "app.foofoil.extension.history-restore-test",
        role: .primary,
        fallbackProviderID: nil,
        enhancementDomain: "history-test-audio",
        contentFamily: .audio,
        filenameExtensions: ["historydsd"],
        isEnabled: true,
        isRuntimeAvailable: true
    )

    func match(_ request: ContentRequest) -> ProviderMatch? {
        guard request.primaryFileURL?.pathExtension == "historydsd" else { return nil }
        return ProviderMatch(strength: .fileExtension, explanation: "history-extension-restore")
    }

    func makeSession(for request: ContentRequest, negotiatedAPI: UInt32) async throws -> ContentSession {
        ContentSession(
            extensionID: descriptor.extensionID,
            providerID: descriptor.id,
            request: request,
            presentation: .text(titleKey: "Test", body: "restored")
        )
    }
}

/// sniff 匹配的历史恢复回归测试 Provider：与真实 ISO 一样必须读文件头，
/// 刻意走 ProviderContentMatcher 以覆盖书签解析后的匹配路径。
private final class SniffHistoryTestProvider: ContentProvider {
    let descriptor = ProviderDescriptor(
        id: "test.sniff-history-restore",
        extensionID: "app.foofoil.extension.sniff-history-restore-test",
        role: .primary,
        fallbackProviderID: nil,
        enhancementDomain: "history-test-sniff",
        contentFamily: .audio,
        filenameExtensions: ["isotest"],
        isEnabled: true,
        isRuntimeAvailable: true
    )

    func match(_ request: ContentRequest) -> ProviderMatch? {
        ProviderContentMatcher.match(
            request,
            declarations: [ContentTypeDeclaration(extensions: ["isotest"], strategy: .sniff)]
        ) { url in
            guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 8), data.count == 8 else { return false }
            return data == Data("SACDMTOC".utf8)
        }
    }

    func makeSession(for request: ContentRequest, negotiatedAPI: UInt32) async throws -> ContentSession {
        ContentSession(
            extensionID: descriptor.extensionID,
            providerID: descriptor.id,
            request: request,
            presentation: .text(titleKey: "Test", body: "sniff-restored")
        )
    }
}

private final class DelayedCloseTestProvider: ContentProvider {
    let descriptor = ProviderDescriptor(
        id: "test.delayed-close",
        extensionID: "app.foofoil.extension.delayed-close-test",
        role: .primary,
        fallbackProviderID: nil,
        enhancementDomain: "audio",
        contentFamily: .audio,
        filenameExtensions: ["dsf"],
        isEnabled: true,
        isRuntimeAvailable: true
    )
    var didClose = false

    func match(_ request: ContentRequest) -> ProviderMatch? { nil }

    func makeSession(for request: ContentRequest, negotiatedAPI: UInt32) async throws -> ContentSession {
        ContentSession(
            extensionID: descriptor.extensionID,
            providerID: descriptor.id,
            request: request,
            presentation: .text(titleKey: "Test", body: "DSD")
        )
    }

    func closeSession(_ session: ContentSession) async throws {
        try await Task.sleep(for: .milliseconds(20))
        didClose = true
    }
}

import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import ServerDashMobile

/// Constrained hosting surfaces, not a claim about a physical device or
/// iPad multitasking. Both screens use the production views and runtime.
@MainActor
final class MobileMonitoringLayoutTests: XCTestCase {
    func testNarrowPhoneMonitoringLayout() async throws {
        try await checkLayouts(size: CGSize(width: 320, height: 568))
    }

    func testSplitWidthPadMonitoringLayout() async throws {
        try await checkLayouts(size: CGSize(width: 507, height: 768))
    }

    private func checkLayouts(size: CGSize) async throws {
        let container = try PersistenceController.makeInMemoryContainer()
        let identity = IdentityRecord(name: "离线验收", username: "tester", authentication: .password)
        let server = ServerRecord(
            name: "生产环境 · 应用服务器", host: "layout.example.test", username: "tester",
            authentication: .password, identityID: identity.id
        )
        container.mainContext.insert(identity)
        container.mainContext.insert(server)
        try container.mainContext.save()
        let knownHosts = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: knownHosts) }
        let engine = LayoutEngine()
        let sampledAt = Date(timeIntervalSince1970: 1_700_000_000)
        let runtime = MobileRuntime(
            engine: engine, trustBroker: MobileHostTrustBroker(store: TrustedHostFileStore(knownHostsURL: knownHosts)),
            now: { sampledAt }
        )
        await runtime.refreshAll(servers: [server], identities: [identity], keys: [], routes: [])
        XCTAssertEqual(runtime.snapshots[server.id]?.capturedAt, sampledAt)
        await runtime.refreshAll(servers: [server], identities: [identity], keys: [], routes: [])
        XCTAssertEqual(runtime.manualFailures[server.id], .authentication)
        XCTAssertEqual(server.lastSuccessfulMonitorAt, sampledAt)

        for type in [DynamicTypeSize.large, .accessibility3] {
            for detail in [false, true] {
                try await checkSurface(
                    size: size, type: type, detail: detail, server: server,
                    runtime: runtime, container: container, sampledAt: sampledAt
                )
            }
        }
        let attempts = await engine.attempts
        XCTAssertEqual(attempts, 2, "Viewing the card and details must not start another check.")
        XCTAssertNil(runtime.trustBroker.pending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: knownHosts.path))
    }

    @ViewBuilder
    private func surface(detail: Bool, server: ServerRecord, runtime: MobileRuntime) -> some View {
        if detail {
            MobileServerDetailView(server: server)
        } else {
            ScrollView {
                NavigationLink { MobileServerDetailView(server: server) } label: {
                    MobileServerStatusCard(
                        server: server, snapshot: runtime.snapshots[server.id],
                        status: runtime.statuses[server.id] ?? .unknown, error: runtime.errors[server.id],
                        isRefreshing: runtime.refreshingServerIDs.contains(server.id),
                        manualFailure: runtime.manualFailures[server.id], foregroundedAt: runtime.foregroundedAt
                    )
                }
                .buttonStyle(.plain)
                .padding(16)
            }
        }
    }

    private func checkSurface(
        size: CGSize, type: DynamicTypeSize, detail: Bool, server: ServerRecord,
        runtime: MobileRuntime, container: ModelContainer, sampledAt: Date
    ) async throws {
        let measurements = LayoutMeasurements()
        let action: MobileMonitoringLayoutPart = detail ? .refresh : .openDetail
        let parts: [MobileMonitoringLayoutPart] = [.reason, .lastSuccess, action]
        let root = NavigationStack {
            surface(detail: detail, server: server, runtime: runtime)
                .onGeometryChange(for: CGRect.self) { geometry in
                    geometry.frame(in: .named(MobileMonitoringLayoutKey.coordinateSpace))
                } action: { measurements.surface = $0 }
                .frame(width: size.width)
                .onPreferenceChange(MobileMonitoringLayoutKey.self) { values in
                    // A queued write from an earlier sizing pass must not
                    // overwrite the frame currently displayed by UIKit.
                    measurements.values = values
                }
        }
        .environmentObject(runtime)
        .modelContainer(container)
        .environment(\.horizontalSizeClass, .compact)
        .environment(\.dynamicTypeSize, type)
        .environment(\.measureMobileMonitoringLayout, true)
        .frame(width: size.width, height: size.height)
        .coordinateSpace(name: MobileMonitoringLayoutKey.coordinateSpace)

        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive })
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        // Install the real navigation hierarchy only after the panel has
        // its final size and traits. The window itself can be screen-sized.
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.safeAreaRegions = []
        host.traitOverrides.horizontalSizeClass = .compact
        host.traitOverrides.preferredContentSizeCategory = type.isAccessibilitySize ? .accessibilityExtraLarge : .large
        parent.addChild(host)
        let view = try XCTUnwrap(host.view)
        view.frame = CGRect(origin: .zero, size: size)
        view.translatesAutoresizingMaskIntoConstraints = false
        parent.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: parent.view.leadingAnchor),
            view.topAnchor.constraint(equalTo: parent.view.topAnchor),
            view.widthAnchor.constraint(equalToConstant: size.width),
            view.heightAnchor.constraint(equalToConstant: size.height)
        ])
        host.didMove(toParent: parent)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKey()
            host.rootView = AnyView(EmptyView())
            host.willMove(toParent: nil)
            view.removeFromSuperview()
            host.removeFromParent()
            window.rootViewController = nil
        }
        func layout() {
            window.layoutIfNeeded()
            parent.view.layoutIfNeeded()
            view.layoutIfNeeded()
        }
        layout()
        XCTAssertTrue(window.windowScene === scene)
        XCTAssertTrue(view.window === window)
        XCTAssertEqual(view.bounds.width, size.width, accuracy: 1)
        XCTAssertEqual(view.bounds.height, size.height, accuracy: 1)
        host.rootView = AnyView(root)
        view.setNeedsLayout()
        // The navigation stack and the probes can finish layout in different
        // passes. Require the same viewport, content and text frames together.
        var previous: LayoutFrame?
        var stable = false
        for _ in 0..<100 {
            layout()
            if let scroll = contentScrollView(in: view) {
                let current = LayoutFrame(
                    scroll: ObjectIdentifier(scroll), bounds: scroll.bounds, content: scroll.contentSize,
                    surface: measurements.surface, values: measurements.values
                )
                if window.isKeyWindow, current == previous, !current.surface.isEmpty,
                   parts.allSatisfy({ current.values[$0]?.frame.isEmpty == false }) {
                    stable = true
                    break
                }
                previous = current
            } else {
                previous = nil
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        layout()
        let values = measurements.values
        let reason = try XCTUnwrap(values[.reason])
        let timestamp = try XCTUnwrap(values[.lastSuccess])
        let control = try XCTUnwrap(values[action])
        XCTAssertEqual(reason.text, "凭据未通过认证 · 已暂停自动重试")
        XCTAssertEqual(timestamp.text, "上次成功 \(sampledAt.formatted(date: .numeric, time: .standard))")
        XCTAssertEqual(control.text, detail ? "刷新这台服务器" : "前往详情，刷新这台服务器")
        XCTAssertTrue(control.isEnabled)
        XCTAssertLessThanOrEqual(reason.frame.maxY, timestamp.frame.minY)
        XCTAssertLessThanOrEqual(timestamp.frame.maxY, control.frame.minY)
        XCTAssertEqual(view.bounds.width, size.width, accuracy: 1)
        XCTAssertEqual(view.bounds.height, size.height, accuracy: 1)

        let scroll = try XCTUnwrap(contentScrollView(in: view))
        let prefix = "monitor-\(Int(size.width))-\(type.isAccessibilitySize ? "large" : "default")-\(detail ? "detail" : "card")"
        let insets = scroll.adjustedContentInset
        // Convert every initial frame before scrolling changes the coordinate transform.
        var initialContentFrames: [MobileMonitoringLayoutPart: CGRect] = [:]
        let fields = parts.map { part -> String in
            guard let value = values[part] else { return "\(part)=missing" }
            let inContent = scroll.convert(value.frame, from: view)
            initialContentFrames[part] = inContent
            return "\(part)=\(value.localSize.width),\(value.frame.minX),\(value.frame.width),\(value.frame.height) "
                + "\(part)_y=\(inContent.minY),\(inContent.maxY)"
        }.joined(separator: " ")
        print("SD110_MOBILE_VIEWPORT case=\(prefix) window_w=\(window.bounds.width) parent_w=\(parent.view.bounds.width) "
              + "scene=\(window.windowScene === scene ? 1 : 0) key=\(window.isKeyWindow ? 1 : 0) stable=\(stable ? 1 : 0) "
              + "host_w=\(view.bounds.width) page_w=\(measurements.surface.width) scroll_w=\(scroll.bounds.width) "
              + "content_w=\(scroll.contentSize.width) left=\(insets.left) right=\(insets.right) "
              + "page_h=\(measurements.surface.height) scroll_h=\(scroll.bounds.height) "
              + "content_h=\(scroll.contentSize.height) top=\(insets.top) bottom=\(insets.bottom) \(fields)")
        XCTAssertTrue(window.isKeyWindow)
        XCTAssertTrue(stable)
        XCTAssertEqual(previous, LayoutFrame(
            scroll: ObjectIdentifier(scroll), bounds: scroll.bounds, content: scroll.contentSize,
            surface: measurements.surface, values: values
        ))
        XCTAssertEqual(measurements.surface.width, size.width, accuracy: 1)
        XCTAssertGreaterThan(measurements.surface.height, 0)
        XCTAssertEqual(scroll.bounds.width, size.width, accuracy: 1)
        XCTAssertGreaterThan(scroll.bounds.height, 0)
        XCTAssertGreaterThan(viewport(scroll, in: view).width, 0)
        attach(view, name: "\(prefix)-initial")
        var scrolled = false
        for part in parts {
            let value = try XCTUnwrap(values[part])
            let inContent = try XCTUnwrap(initialContentFrames[part])
            XCTAssertGreaterThanOrEqual(inContent.minY, -1)
            XCTAssertLessThanOrEqual(inContent.maxY, scroll.contentSize.height + 1)
            assertFullText(value, part: part, type: type, width: size.width)
            let frame = try XCTUnwrap(measurements.values[part]?.frame)
            if !viewport(scroll, in: view).contains(frame) {
                scroll.scrollRectToVisible(scroll.convert(frame, from: view), animated: false)
                for _ in 0..<100 {
                    view.layoutIfNeeded()
                    if let current = measurements.values[part]?.frame, viewport(scroll, in: view).contains(current) { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                scrolled = true
                attach(view, name: "\(prefix)-\(part)")
            }
            let visible = try XCTUnwrap(measurements.values[part]?.frame)
            XCTAssertEqual(scroll.convert(visible, from: view).midY, inContent.midY, accuracy: 1)
            XCTAssertTrue(viewport(scroll, in: view).contains(visible), "\(part) cannot scroll fully into view.")
            XCTAssertNotNil(view.hitTest(CGPoint(x: visible.midX, y: visible.midY), with: nil))
        }
        print("SD110_MOBILE_LAYOUT width=\(Int(size.width)) height=\(Int(size.height)) "
              + "accessibility=\(type.isAccessibilitySize ? 1 : 0) detail=\(detail ? 1 : 0) "
              + "reason_h=\(Int(ceil(reason.frame.height))) time_h=\(Int(ceil(timestamp.frame.height))) "
              + "action_h=\(Int(ceil(control.frame.height))) scroll=\(scrolled ? 1 : 0)")
    }

    private func assertFullText(
        _ value: MobileMonitoringLayoutValue, part: MobileMonitoringLayoutPart,
        type: DynamicTypeSize, width: CGFloat
    ) {
        XCTAssertGreaterThan(value.localSize.width, 0)
        XCTAssertEqual(value.localSize.width, value.frame.width, accuracy: 1)
        XCTAssertGreaterThan(value.frame.width, 0)
        XCTAssertGreaterThanOrEqual(value.frame.minX, 0)
        XCTAssertLessThanOrEqual(value.frame.maxX, width)
        // Measure an untruncated copy at the actual text width. Merely
        // reading the text supplied to the view cannot detect clipping.
        let font: Font = switch part {
        case .reason: .subheadline.weight(.medium)
        case .lastSuccess: .caption
        case .openDetail: .subheadline.weight(.semibold)
        case .refresh: .body
        }
        let reference = UIHostingController(rootView:
            Text(value.text).font(font).fixedSize(horizontal: false, vertical: true)
                .environment(\.dynamicTypeSize, type)
        )
        reference.safeAreaRegions = []
        let ideal = reference.sizeThatFits(in: CGSize(width: value.frame.width + 1, height: 10_000))
        XCTAssertGreaterThan(ideal.height, 0)
        XCTAssertGreaterThanOrEqual(value.frame.height + 1, ideal.height, "\(part) is truncated.")
    }

    private func viewport(_ scroll: UIScrollView, in view: UIView) -> CGRect {
        scroll.convert(scroll.bounds.inset(by: scroll.adjustedContentInset), to: view)
            .intersection(view.bounds).insetBy(dx: -1, dy: -1)
    }

    private func contentScrollView(in view: UIView) -> UIScrollView? {
        var pending = [view]
        var scrolls: [UIScrollView] = []
        while let candidate = pending.popLast() {
            guard !candidate.isHidden, candidate.alpha > 0, candidate.window === view.window else { continue }
            if let scroll = candidate as? UIScrollView, !scroll.bounds.isEmpty,
               !viewport(scroll, in: view).isEmpty {
                scrolls.append(scroll)
            }
            pending.append(contentsOf: candidate.subviews)
        }
        func visibleArea(_ scroll: UIScrollView) -> CGFloat {
            let frame = viewport(scroll, in: view)
            return frame.width * frame.height
        }
        return scrolls.max { visibleArea($0) < visibleArea($1) }
    }

    private func attach(_ view: UIView, name: String) {
        let image = UIGraphicsImageRenderer(size: view.bounds.size).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private struct LayoutFrame: Equatable {
    let scroll: ObjectIdentifier
    let bounds: CGRect
    let content: CGSize
    let surface: CGRect
    let values: [MobileMonitoringLayoutPart: MobileMonitoringLayoutValue]
}

@MainActor
private final class LayoutMeasurements {
    var surface = CGRect.zero
    var values: [MobileMonitoringLayoutPart: MobileMonitoringLayoutValue] = [:]
}

private actor LayoutEngine: RemoteConnectionEngine {
    nonisolated let capabilities = PlatformCapabilities.mobile
    private(set) var attempts = 0

    func connect(_ config: ServerConnectionConfig, trustHandler: @escaping RemoteHostTrustHandler) async throws -> any RemoteSession {
        attempts += 1
        guard attempts == 1 else { throw RemoteConnectionFailure.authenticationFailed }
        return LayoutSampleSession()
    }
}

private struct LayoutSampleSession: RemoteSession {
    func execute(_ command: String, timeout: TimeInterval, maxOutputBytes: Int) async throws -> RemoteCommandResult {
        RemoteCommandResult(stdout: Data("cpu=12\nmem_total_kb=1024\n".utf8), stderr: Data(), exitCode: 0)
    }

    func openShell(dimensions: RemoteShellDimensions) async throws -> any RemoteShellSession {
        throw RemoteConnectionFailure.unsupported("Layout fixture")
    }

    func openSFTP() async throws -> any RemoteFileClient {
        throw RemoteConnectionFailure.unsupported("Layout fixture")
    }

    func close() async {}
}

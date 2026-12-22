//
//  AssertionOwner.swift
//  Dream Of Spring
//
import Foundation

nonisolated struct AssertionOwner: Equatable, Sendable {
    let bundleID: String
    let displayName: String
    var alternateBundleIDs: [String] = []
    /// A daemon or agent, which also can have a bundle ID, rather than an app.
    var isBackgroundProgram = false
}

nonisolated enum AssertionOwnerResolver {
    /// The apps that come with macOS are in `/System/Applications` instead,
    /// except for a few that have a Dock icon, such as Finder.
    static func isPartOfMacOS(_ executableURL: URL) -> Bool {
        var path = executableURL.path
        for prefix in ["/System/Volumes/Preboot/Cryptexes/", "/System/Cryptexes/"] where path.hasPrefix(prefix) {
            // Followed by the volume's name and an ordinary path.
            path = String(path.dropFirst(prefix.count).drop { $0 != "/" })
        }
        return ["/System/Library/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/"].contains { path.hasPrefix($0) }
    }

    /// - Parameters:
    ///   - hasDockIcon: whether the process itself is an ordinary app.
    ///   - host: the app that a service outside any app bundle works for.
    static func resolve(
        runningApp: AssertionOwner?,
        executableURL: URL?,
        hasDockIcon: Bool = false,
        host: () -> AssertionOwner? = { nil },
        bundleAt: (URL) -> AssertionOwner?
    ) -> AssertionOwner? {
        guard let executableURL else { return runningApp }
        var url = executableURL.deletingLastPathComponent()
        var owner = runningApp
        var identifiers = runningApp.map { [$0.bundleID] } ?? []
        var isInsideApp = false
        var isService = false
        while url.path != "/" {
            // Only an actual application bundle establishes ownership. XPC
            // services and command-line tools inherit their containing app.
            if url.pathExtension.lowercased() == "app", let app = bundleAt(url) {
                owner = app
                identifiers.append(app.bundleID)
                isInsideApp = true
            }
            if ["xpc", "appex"].contains(url.pathExtension.lowercased()) { isService = true }
            let parent = url.deletingLastPathComponent()
            guard parent != url else { break }
            url = parent
        }
        // WebKit plays every app's audio in a service inside the system
        // framework. Under the service's own ID, the app's policy wouldn't
        // apply, and a policy for the service would cover all WebKit apps.
        let host = isService && !isInsideApp ? host() : nil
        if let host {
            owner = host
            identifiers += [host.bundleID] + host.alternateBundleIDs
        }
        guard var owner else { return nil }
        // Daemons can have a bundle ID without being in an app, and macOS
        // keeps many of its own agents in app bundles.
        if host == nil, !hasDockIcon {
            owner.isBackgroundProgram = !isInsideApp || isPartOfMacOS(executableURL)
        }
        owner.alternateBundleIDs = Array(Set(identifiers).subtracting([owner.bundleID])).sorted()
        return owner
    }
}

import Foundation
import XVolumeCore

/// How the FSKit volume answers reads and what kernel caching it grants for
/// `lun0.img`, chosen per mount from the mount URL's query.
///
/// The default is the behaviour every release shipped: blocking replies, and
/// kernel caching left to FSKit. That is what `hdiutil`'s attach engine needs,
/// and `hdiutil` is the default engine.
///
/// When the app attaches with DiskImages2 it adds `engine=diskimages2`
/// (`ImageAttachEngine.mountQuery`), and on macOS 27 the volume then serves that
/// engine the way it needs (docs/open-questions.md items 16-17): it answers
/// reads from a concurrent queue, so FSKit hands them over concurrently, and it
/// grants the kernel write-through caching for `lun0.img`, which is what keeps
/// DiskImages2's page cache from holding writes the target has not
/// acknowledged. FSKit 26 has no `FSVolume.DataCacheHandler`, so there the
/// profile is ignored; the app never uses DiskImages2 on 26 anyway.
///
/// Overrides for measurement, on a hand-made mount URL:
/// `reads=async|blocking`, `cache=writethrough|readcache|nocache|fskit`.
public struct VolumeIOOptions: Equatable, Sendable {

    /// What the volume grants the kernel for `lun0.img`, in the terms of
    /// FSKit's `FSVolume.KernelCacheCoherencyType`.
    public enum CacheGrant: String, Sendable {
        /// Reads cached; every write reaches the volume before it returns.
        case writeThrough = "writethrough"
        /// Reads cached; writes bypass the cache.
        case readCache = "readcache"
        /// Nothing cached.
        case noCache = "nocache"
    }

    /// Answer reads from a concurrent queue instead of FSKit's thread.
    public var asyncReads: Bool
    /// nil: leave kernel caching to FSKit (do not adopt the cache handler).
    public var cacheGrant: CacheGrant?
    /// Answer writes asynchronously upon target/daemon completion instead of
    /// blocking FSKit's calling thread (`writes=async|blocking` or
    /// `XVOLUME_FSKIT_ASYNC_WRITES=1`). Defaults to `false` so `standard + hdiutil`
    /// remains the conservative default unless explicitly requested.
    public var asyncWrites: Bool

    public static let asyncWritesPreferenceKey = "XVolumeFSKitAsyncWrites"
    public static let asyncWritesEnvKey = "XVOLUME_FSKIT_ASYNC_WRITES"

    public init(asyncReads: Bool, cacheGrant: CacheGrant?, asyncWrites: Bool = false) {
        self.asyncReads = asyncReads
        self.cacheGrant = cacheGrant
        self.asyncWrites = asyncWrites
    }

    /// Resolves whether async writes are enabled via environment or UserDefaults.
    public static func defaultAsyncWrites(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> Bool {
        if let raw = environment[asyncWritesEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch raw {
            case "1", "true", "yes", "async", "on": return true
            case "0", "false", "no", "blocking", "off": return false
            default: break
            }
        }
        return defaults.bool(forKey: asyncWritesPreferenceKey)
    }

    /// What every release shipped, and what `hdiutil` needs.
    public static let shipping = VolumeIOOptions(asyncReads: false, cacheGrant: nil, asyncWrites: false)

    /// What DiskImages2 needs, where FSKit can provide it.
    public static func diskImages2Profile(osMajor: Int) -> VolumeIOOptions {
        osMajor >= ImageAttachEngine.firstWriteThroughMajor
            ? VolumeIOOptions(asyncReads: true, cacheGrant: .writeThrough, asyncWrites: false)
            : shipping
    }

    /// The options for a mount: the shipping behaviour, or the DiskImages2
    /// profile when the query carries `engine=diskimages2`, then any
    /// recognised override. Unrecognised values are ignored, so a typo falls
    /// back to the profile rather than to something unmeasured.
    public static func resolve(
        query: [URLQueryItem],
        osMajor: Int,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> VolumeIOOptions {
        let wantsDiskImages2 = query.contains {
            $0.name == ImageAttachEngine.mountQuery.name && $0.value == ImageAttachEngine.mountQuery.value
        }
        var options = wantsDiskImages2 ? diskImages2Profile(osMajor: osMajor) : shipping
        if defaultAsyncWrites(environment: environment, defaults: defaults) {
            options.asyncWrites = true
        }
        for item in query {
            switch (item.name, item.value) {
            case ("reads", "async"): options.asyncReads = true
            case ("reads", "blocking"): options.asyncReads = false
            case ("writes", "async"): options.asyncWrites = true
            case ("writes", "blocking"): options.asyncWrites = false
            case ("cache", "fskit"): options.cacheGrant = nil
            case ("cache", let value?):
                if let grant = CacheGrant(rawValue: value) { options.cacheGrant = grant }
            default: break
            }
        }
        return options
    }
}

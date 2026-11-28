import Foundation

/// What the app asks the decoder helper over XPC. Every reply carries either a result or a
/// readable error message, never both.
@objc public protocol DecoderXPC {
    /// Replies with the smaller PNG, or with no data and no error when it would not get smaller.
    func optimizePNG(_ png: Data, level: UInt8, reply: @escaping @Sendable (Data?, String?) -> Void)
    /// Replies with RGBA8 pixels and the image width and height.
    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void)
    #if DEBUG
    // Test hooks, never compiled into release builds.
    /// Makes the helper crash, to test that the app recovers.
    func crashForTesting(reply: @escaping @Sendable () -> Void)
    /// Blocks for `seconds` before replying, like a request that runs too long.
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void)
    /// Replies with the helper's process ID.
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void)
    #endif
}

public enum DecoderHelper {
    /// The bundle ID of the XPC service embedded in Scrunch.app.
    public static let serviceName = "me.pedrosousa.scrunch.decoder"
    /// How long the app waits for a reply before it fails the request.
    public static let requestTimeout: Duration = .seconds(5)
    /// How long a request may run in the helper before the helper exits, so stuck work never
    /// outlives it. Longer than `requestTimeout`, so the app reports the timeout first.
    public static let watchdogTimeout: Duration = requestTimeout + .seconds(1)
    /// Past this, oxipng tries no further optimizations and returns its best result so far.
    public static let optimizerBudget: Duration = .seconds(3)
}

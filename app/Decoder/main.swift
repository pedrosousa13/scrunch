import Foundation
import ScrunchDecoderService

// The decoder helper: an XPC service embedded in Scrunch.app, with its own App Sandbox and no
// file or network entitlements. It is the only process that parses untrusted image bytes.
let delegate = DecoderListenerDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()

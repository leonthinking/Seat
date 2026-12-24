import AppKit
import Darwin

// Some macOS builds of libmpv load Touch Bar symbols during initialization,
// even with null audio and video output. Provide a native host with no window.
_ = NSApplication.shared

func fail(_ message: String) -> Never {
    fputs("libmpv verification: \(message)\n", stderr)
    exit(1)
}

guard CommandLine.arguments.count == 2,
      let library = dlopen(CommandLine.arguments[1], RTLD_NOW | RTLD_LOCAL)
else { fail("unable to load the specified library") }

func function<T>(_ name: String, as type: T.Type) -> T {
    guard let address = dlsym(library, name) else { fail("missing \(name)") }
    return unsafeBitCast(address, to: type)
}

let create = function("mpv_create", as: (@convention(c) () -> OpaquePointer?).self)
let set = function("mpv_set_option_string", as: (@convention(c)
    (OpaquePointer, UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32).self)
let initialize = function("mpv_initialize", as: (@convention(c) (OpaquePointer) -> Int32).self)
let destroy = function("mpv_terminate_destroy", as: (@convention(c) (OpaquePointer) -> Void).self)
let version = function("mpv_client_api_version", as: (@convention(c) () -> UInt).self)
guard let player = create() else { fail("mpv_create returned null") }
for (key, value) in [("config", "no"), ("load-scripts", "no"), ("vo", "null"),
                     ("ao", "null"), ("terminal", "no"), ("ytdl", "no")] {
    guard set(player, key, value) >= 0 else { destroy(player); fail("rejected \(key)") }
}
let result = initialize(player)
destroy(player)
guard result >= 0 else { fail("mpv_initialize returned \(result)") }
print(#"{"passed":true,"clientAPIVersion":\#(version()),"videoOutput":"null","audioOutput":"null"}"#)

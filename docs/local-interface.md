# Shrink files from another app

Another app or tool on the Mac can send files to the running Scrunch to shrink, through the same
XPC interface that the `scrunch` command uses: the local interface. This page tells how to call it.
For a script, the `scrunch` command is easier: run `scrunch --help`.

`scrunch://` URLs cannot shrink a file. They carry no file path, because the sandboxed app cannot
open a path that a URL names. See "URL actions" in the [README](../README.md#url-actions).

## Before you start

- Scrunch must be running.
- The user must turn on "Allow the scrunch command" in Scrunch's Settings > Advanced. It is off by
  default. While it is off, no process can connect.
- Any process of the same user can call the interface. Scrunch does not check who the caller is.
- Your process must be able to look up a global Mach service. An app in the App Sandbox cannot,
  unless it has the entitlement `com.apple.security.temporary-exception.mach-lookup.global-name`
  with the service name below.

## How to connect

Connecting takes two steps: first the broker, then the app.

1. Connect to the broker, a launch agent in Scrunch's bundle, at the Mach service
   `89925R72N3.me.pedrosousa.scrunch.shrink`. Ask it for the app's endpoint with
   `endpoint(reply:)` (Objective-C: `endpointWithReply:`).
2. If the endpoint is nil, Scrunch is not running. Otherwise, connect to the endpoint and send
   `shrink(_:handles:reply:)` (Objective-C: `shrink:handles:reply:`).

If the broker connection fails, "Allow the scrunch command" is off, or the user turned Scrunch off
in System Settings > General > Login Items.
A connection to the app also fails once "Allow the scrunch command" is turned off, and so does one
made from an endpoint the caller already has.

The Swift protocols are in `app/Sources/ScrunchServiceProtocol/LocalInterface.swift`
(`ServiceBrokerXPC` and `ShrinkServiceXPC`). The Swift package in `app/` has them in its product
`ScrunchServiceProtocol`, with the request and response types. From another language, declare
the same selectors:

```objc
@protocol ServiceBrokerXPC
- (void)endpointWithReply:(void (^)(NSXPCListenerEndpoint *))reply;
@end

@protocol ShrinkServiceXPC
- (void)shrink:(NSData *)request handles:(NSArray<NSFileHandle *> *)handles
         reply:(void (^)(NSData *))reply;
- (void)settingsWithReply:(void (^)(NSData *))reply;
- (void)backupsInUseWithReply:(void (^)(NSData *))reply;
@end
```

`settings(reply:)` (Objective-C: `settingsWithReply:`) is for the MCP server, and is a safe first
call. Scrunch answers it with the settings only while "Allow AI agents (MCP)" is on; otherwise the
reply has only `error`.

`backupsInUse(reply:)` (Objective-C: `backupsInUseWithReply:`) is for the `scrunch` command: the
reply is a JSON array of the backup ids, as UUID strings, that Scrunch's History still uses
(#256). The command deletes its other backups.

The `handles` argument holds `NSFileHandle` objects: allow that class on the interface, as
`LocalInterface.shrinkServiceInterface()` does.

### Check the code signatures

Another process of the user's can answer on the broker's Mach service name. Before you resume each
connection, set a code signing requirement on it with `setCodeSigningRequirement(_:)`, as the
`scrunch` command does. The broker's requirement:

```text
identifier "me.pedrosousa.scrunch.broker" and anchor apple generic and certificate leaf[subject.OU] = "89925R72N3"
```

The app's requirement:

```text
identifier "me.pedrosousa.scrunch" and anchor apple generic and certificate leaf[subject.OU] = "89925R72N3"
```

XPC checks the requirement on the replies, not on the messages you send. A message can reach a
process that does not meet it. So send no file handle to the app until it has answered once on the
same connection: the `scrunch` command asks for `settings(reply:)` first. If a peer does not meet
the requirement, the connection fails with `NSXPCConnectionCodeSigningRequirementFailure`. Treat
that as "Scrunch cannot be reached".

## Files are handles, not paths

Scrunch never opens a path that a caller sends. For each file, your process opens two files and
sends their handles:

- **input:** the file to shrink, open for reading.
- **output:** a new, empty file for the result, open for writing. It must not be the input file.
  If a file's `output` index is the same as its `input` index, only that file fails (status
  `failed`, reason "the output is the input…"); the other files of the request run. Scrunch
  compares the indexes, not the files: two handles to the same file are not caught, so do not
  send them.

Scrunch writes the output only when the file shrinks. Then you decide what to do with it. To
shrink in place, as the `scrunch` command does, make the output a hidden file beside the original.
When Scrunch answers `shrunk`, rename the output over the original with `rename(2)`. Otherwise,
delete the output. If a run fails partway, the original stays as it was.

Each file keeps its format, unless the request sets `acceptsFormatChange` (see "The request").
Scrunch uses the settings the user chose: the **Metadata policy**, Maximum size and "Shrink HDR
images". Settings' output folder does not apply. Scrunch makes no **Backup** of the file: the
`scrunch` command keeps its own (#256). An MP4 or MOV sent as a handle is skipped as an
unsupported format: Scrunch shrinks a video only through its file's URL.

Scrunch cannot read or write extended attributes or file dates through a handle. If you want the
**Shrunk mark**, the extended attribute `me.pedrosousa.scrunch.shrunk`, read and write it yourself
(see `ShrunkMark` in `ScrunchServiceProtocol`), after you set the file's dates: the mark records
the modification date. Scrunch shrinks every file it gets, even one with the mark. The response
says whether "Keep file dates and tags" is on, if you want to copy the dates yourself.

## The request

The `request` argument is a `ShrinkRequest` encoded as JSON (UTF-8). `files` gives, for each file,
the index of its input handle and its output handle in `handles`:

```json
{
  "preset": "balanced",
  "files": [
    { "input": 0, "output": 1 },
    { "input": 2, "output": 3 }
  ]
}
```

- `preset`: `lossless`, `balanced` or `smallest`. Leave it out to use the preset in Settings.
- `acceptsFormatChange`: `true` when you name each new file from its result's format, as the
  `scrunch` command does (#256). The preset's output format in Settings then applies, as for a
  drop, and a result in another format says so in `format`; give it that extension. Leave it out
  and each file keeps its format.
- `backup` and `path`, in a file: the `scrunch` command's backup of the original, in its own
  folder, and the file's path (#256). Scrunch records them in History, whose Restore then shows
  `scrunch restore '<path>'`. The path gives Scrunch no access to the file. Leave them out.
- `client`, `format` and `resize` are only for the MCP server (`scrunch mcp`). Scrunch refuses a
  request with `format` or `resize` unless it says `"client": "agent"`. The caller sets `client`, so
  "Allow AI agents (MCP)" keeps `scrunch mcp` out, not code that runs as the user (ADR-0001,
  "Allow AI agents (#146)").

## The response

The reply is a `ShrinkResponse` encoded as JSON, sent once every file is done. `files` has one
result for each file, in request order:

```json
{
  "files": [
    { "status": "shrunk", "inputSize": 482113, "outputSize": 201554 },
    { "status": "unchanged", "inputSize": 12045, "reason": "already optimal" }
  ]
}
```

- `status`: `shrunk` (the output holds a smaller file), `unchanged` (nothing smaller was found, or
  Scrunch keeps this image as it is), `skipped` (Scrunch does not shrink this file) or `failed`.
  A request from the MCP server can also get `converted` or `resized` (the output holds the
  converted or resized file). Treat a status you do not know as `failed`: do not use the output.
- `reason`: why a file was not shrunk.
- `inputSize`, `outputSize`: in bytes.
- `format`: the extension of the result's format, such as `webp`, when it is not the original's;
  only with `acceptsFormatChange` (#256).
- `keepsFileDatesAndTags`: whether "Keep file dates and tags" is on in Settings (#256).
- `error`: present when Scrunch did nothing with the request, with the reason.

`input` and `output` are not set: the `scrunch` command fills them in with the paths it knows. The
command prints `format` as it gets it, with `output` the new file under that extension; it accepts
only the extension of a format Scrunch writes, and fails a file with any other. A caller should
ignore keys it does not know: later versions of Scrunch can add keys.

## The Debug build

A Debug build of Scrunch uses its own names, so it never reaches the installed app: the broker's
Mach service is `89925R72N3.me.pedrosousa.scrunch.debug.shrink`. The Debug broker and app are
signed ad hoc, so their requirements check only the identifier. The broker's:

```text
identifier "me.pedrosousa.scrunch.debug.broker"
```

The app's:

```text
identifier "me.pedrosousa.scrunch.debug"
```

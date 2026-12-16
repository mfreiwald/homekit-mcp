# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed
- `rename_accessory` also renames the service, whose name the Home app and Siri use. `list_accessories`
  returns it as `visible_name`.
- Bundle IDs `dev.freiwald.homekit-mcp`, `.statusbar` and `.tests`, because App IDs are unique across all Apple teams.
- Runs as a menu-bar app: no Dock icon (`LSUIElement`), a menu-bar item (SF Symbol `homekit`)
  with live status, "Show Status Window", "Open Log" and "Restart Server". No window at launch;
  closing the status window no longer quits the app.

- `manage_homekit_rooms.py` rewritten: plans missing rooms and zones, maps HA floors to zones, writes a
  snapshot before the first change, restores by UUID, and only applies a plan file. It reads a Home
  Assistant JSON export instead of calling `hass-cli`; direct `--apply` is gone.

### Added
- `deploy/install.sh` can sign with a named provisioning profile (`HOMEKIT_MCP_PROFILE`) and finds the
  Xcode chosen by `xcode-select` when there is no `/Applications/Xcode.app`.
- Zone tools: `list_zones`, `add_zone`, `rename_zone`, `add_room_to_zone`, `remove_room_from_zone`,
  also in `homekitctl.py`. `list_accessories` returns `room_uuid`.
- `HomeKitMCPCore` is linked into the app and now holds matching, validation, tool catalog and the HTTP guard.
- `StatusBarPlugin` target: an AppKit bundle embedded in `Contents/PlugIns` that provides the
  menu-bar item, since Mac Catalyst cannot use `NSStatusItem`. Interface in `Shared/StatusBarBridge.swift`.

## [2.0.0-fork] - 2026-10-05 (machadolucas fork)

### Changed
- Listener binds 127.0.0.1:3040 (configurable via `HOMEKIT_MCP_PORT`); `Origin`/`Host` checks; no CORS.
- Tool set reduced to organisation tools: `list_homes`, `list_rooms`, `list_accessories`,
  `set_accessory_room`, `rename_accessory`, `rename_room`, `add_room`.
- Write tools resolve by exact UUID / serial number / full name; ambiguous matches are refused.
- MCP Streamable HTTP compliance: protocol negotiation, 202 for notifications, `ping`,
  `isError` results, `structuredContent`; legacy `/mcp/tools/*` and `/events` routes removed.
- HomeKit writes complete asynchronously with a 10 s timeout instead of blocking the main queue.
- Bundle ID `com.machadolucas.homekit-mcp`; team ID supplied at build time.

### Removed
- `accessory_on`, `accessory_off`, `accessory_toggle` (device control is out of scope).

### Added
- `deploy/install.sh` and a LaunchAgent template; `/health` endpoint; docs under `docs/`.

## [Upstream Unreleased]

### Added
- Initial HomeKit MCP Server implementation
- HTTP-based MCP protocol support with Server-Sent Events
- Three core tools: `get_all_accessories`, `get_all_rooms`, `set_accessory_room`
- Mac Catalyst app for HomeKit framework access on macOS
- Comprehensive test suite with CI-friendly Swift Package Manager tests
- SwiftLint integration for code quality
- GitHub Actions CI/CD pipeline
- Full documentation and API reference

### Features
- 🏠 Direct HomeKit integration for accessories and rooms
- 🔧 Move accessories between rooms with UUID-based targeting
- 🌐 RESTful HTTP API with JSON-RPC 2.0 protocol
- 🤖 Claude Code compatible MCP transport
- 🔒 Local-only operation for privacy and security
- 📱 Native macOS app with iOS HomeKit framework

### Technical
- Swift 5.9+ with Mac Catalyst target
- Network framework for HTTP server implementation
- SwiftUI for minimal native interface
- XCTest-based testing with cross-platform support
- SwiftLint for code style enforcement
- Makefile-based build automation

## [1.0.0] - TBD

Initial release targeting full HomeKit MCP functionality.
# Contributing

Start with the [README](README.md) for build prerequisites and commands, and
read [AGENTS.md](AGENTS.md) for repository rules, tasks, and PR requirements.
Track work in an issue and keep each PR scoped to that issue. Include the exact
checks and results in the [PR template](.github/pull_request_template.md).
See [architecture](docs/architecture.md) and its ADRs before changing module
boundaries.

## Checks and formatting

Use Swift Testing for unit tests (`import Testing`, `@Test`, `#expect`); UI
tests use XCTest. Run the relevant targeted tests and, before pushing:

```sh
mise run format         # swift format, when formatting is needed
mise run lint
mise run xcproj:check
mise run test
```

See [AGENTS.md](AGENTS.md#toolchain) for other tasks and the
[UI test guide](docs/testing/ui-tests.md) for the CI label gate.

## Localization

Upstream translations are edited in Weblate and arrive here through
[upstream sync](docs/upstream-sync.md), not direct Weblate commits. After syncing
`strings/`, run `mise run strings` and `mise run strings:check`. Native-only
keys go in `Localization/native/` (intent keys in `Localization/intents/`);
do not edit generated catalogs by hand. See the
[localization guide](docs/localization.md).

## Xcode project

The project is JSON (`project.xcproj`), not `project.pbxproj`. Never create
both formats or use `agvtool`; edit version settings in the JSON project or use
the documented release task. Run `mise run xcproj:check` after project changes
and `mise run xcproj:format` if needed. Synchronized source folders generally
need no project edit. See [project rules](AGENTS.md#xcode-project-rules).

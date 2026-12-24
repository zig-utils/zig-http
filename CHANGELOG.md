# Changelog

## v0.1.2 (2026-12-23)

[Compare changes](https://github.com/zig-utils/zig-http/compare/v0.1.1...v0.1.2)

### Features

- the handler says which origins may read an answer ([`3b34274`](https://github.com/zig-utils/zig-http/commit/3b342741dd598dcaea59f513e3faa7c0997be878))

## ✨ Features

- answers given later, by another thread ([97c4b29](https://github.com/zig-utils/zig-http/commit/97c4b29)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- HTTP/1.1 server with one event loop per worker thread ([d5d8f1c](https://github.com/zig-utils/zig-http/commit/d5d8f1c)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_

## 🐛 Bug Fixes

- one thread accepts and deals connections to the workers on macOS ([2dcc590](https://github.com/zig-utils/zig-http/commit/2dcc590)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- take one connection at a time from a listener the workers share ([6740283](https://github.com/zig-utils/zig-http/commit/6740283)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_
- spread connections over the workers on macOS ([00a4d01](https://github.com/zig-utils/zig-http/commit/00a4d01)) _(by [Chris Breuer](https://github.com/chrisbbreuer))_

## Contributors

- [Chris Breuer](https://github.com/chrisbbreuer) (@chrisbbreuer)

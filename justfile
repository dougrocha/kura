env := env("KURA_ENV", "dev")
bind := env("KURA_BIND", "127.0.0.1:7878")
dev_library := justfile_directory() / ".kura-dev"
library_path := if env == "dev" { dev_library } else { "" }
export KURA_CONFIG := if env == "dev" { dev_library / "config.toml" } else { env("KURA_CONFIG", "") }

library_flag := if env == "dev" { "--library '" + dev_library + "'" } else if env == "prod" { "" } else { error("KURA_ENV must be dev or prod, not '" + env + "'") }
profile_flag := if env == "prod" { "--release" } else { "" }
target_dir := if env == "prod" { "release" } else { "debug" }

[private]
default:
    @just --list --unsorted
    @echo "\nenvironment: {{env}}  (KURA_ENV=dev|prod)"

# Run any kura command, e.g. `just run add meme.png -t funny`
run *args:
    cargo run {{profile_flag}} -q --bin kura -- {{library_flag}} {{args}}

# Serve the HTTP API
serve:
    @just env={{env}} run serve --bind {{bind}}

# Serve, restarting on every code change (dev)
watch:
    cargo watch -q -c -w src -w crates -x 'run -q --bin kura -- {{library_flag}} serve --bind {{bind}}'

# Browse the library in the terminal
tui:
    @just env={{env}} run tui

# Check the library against its files; `just doctor --fix` cleans up
doctor *args:
    @just env={{env}} run doctor {{args}}

# Follow the live change feed of a running server
events:
    curl -sN http://{{bind}}/events

# The Mac app from source (`swift run`); it starts its own server for this environment
mac:
    cargo build {{profile_flag}} -q -p kura --bin kura
    cd macos && KURA_BIN="{{justfile_directory()}}/target/{{target_dir}}/kura" KURA_LIBRARY="{{library_path}}" swift run

# Build macos/build/Kura.app (release, server inside)
bundle:
    macos/bundle.sh

# Build macos/build/kura-macos-arm64.dmg, the disk image people download
dmg build="":
    macos/dmg.sh {{build}}

# Build the iPhone app and run it in the simulator (on a phone: ios/README.md)
ios:
    ios/build.sh --run

# Build, sign and install the iPhone app on the plugged-in phone; renews the 7-day free install
ios-phone:
    ios/build.sh --phone

# Build the iPhone app for the plugged-in phone without installing it
ios-phone-build:
    ios/build.sh --phone-build

# Install and open the last `just ios-phone-build` on the plugged-in phone
ios-phone-install:
    ios/build.sh --phone-install

# Make a local signing certificate once, so macOS keeps Kura's firewall and Local Network permissions across builds
signing-identity:
    macos/signing-identity.sh

# Build and open Kura.app on this environment's library
app: bundle
    open -n {{ if env == "dev" { "--env KURA_LIBRARY='" + dev_library + "' --env KURA_CONFIG='" + dev_library / "config.toml" + "' " } else { "" } }}macos/build/Kura.app

# Install Kura.app into /Applications (your real library, like any app)
[macos]
install: bundle
    rm -rf /Applications/.Kura.app.new
    cp -R macos/build/Kura.app /Applications/.Kura.app.new
    rm -rf /Applications/Kura.app
    mv /Applications/.Kura.app.new /Applications/Kura.app
    @echo "Installed /Applications/Kura.app"

# Install the Windows app for your account, with a Start menu entry (your real library, like any app)
[windows]
install:
    cd windows && odin run build.odin -file -- install

# Remove the installed Windows app; your images and settings stay
[windows]
uninstall:
    cd windows && odin run build.odin -file -- uninstall

# Build windows/build/release: the Windows app, its server and its uninstaller
[windows]
release:
    cd windows && odin run build.odin -file -- release

# Build windows/build/kura-windows-x86_64.exe, which installs that release on any PC
[windows]
package:
    cd windows && odin run build.odin -file -- package

# Open the Mac app in Xcode (set KURA_BIN in the scheme's environment, or run `just bundle`)
xcode:
    open macos/Package.swift

# Run a kura command under lldb, e.g. `just debug list`
debug *args:
    cargo build {{profile_flag}} --bin kura
    rust-lldb -- target/{{target_dir}}/kura {{library_flag}} {{args}}

# Serve with backtraces and full error detail
debug-serve:
    RUST_BACKTRACE=1 just env={{env}} serve

# Every test in the workspace
test *args:
    cargo nextest run --workspace {{args}}

# The Mac app's tests (captions, URLs, decoding the server's JSON)
mac-test:
    swift test --package-path macos

# The iPhone app's checks in the simulator; name some to run only those, e.g. `just ios-test testKeyboardAndRotation`
ios-test *tests:
    scripts/ios-test.sh {{tests}}

# Pictures of the real Mac and iPhone apps on sample data, light and dark, for a pull request that needs a before and after, e.g. `just screens /tmp/shots mac`
screens out only="all" *tests:
    scripts/screens.sh '{{out}}' {{only}} {{tests}}

# Model-check the sync re-send rule (TLA+): the current rule holds and the old ones still break
spec:
    crates/kura-core/spec/check.sh

# Formatting and clippy
lint:
    cargo fmt --all --check >/dev/null || echo "fmt: some files are unformatted; run: just fmt"
    cargo clippy --workspace --all-targets

# Every check this computer can run. It must say "ready" before a change is called ready
check *args:
    ./check.sh {{args}}

# Add the Mac app to this commit's GitHub release. Without the build number it only says what it would do
[macos]
publish-preview build="":
    macos/publish-preview.sh {{build}}

# Put a new version of the Windows app on GitHub. Without the build number it only says what it would do
[windows]
publish-preview build="":
    windows/publish-preview.sh {{build}}

fmt:
    cargo fmt --all

export DATABASE_URL := "sqlite://dev.db"

# Create dev.db if missing and apply migrations: the database sqlx checks queries against
migrate:
    cargo sqlx database create
    cargo sqlx migrate run --source crates/kura-core/migrations

# Refresh .sqlx/ after changing a query (commit the result)
sqlx-prepare: migrate
    cargo sqlx prepare --workspace

# Delete the dev library (never your real one)
reset-dev:
    cargo run -q --bin kura -- --library '{{dev_library}}' nuke

mod cli;
mod image_protocol_cache;
mod live_sync;
mod tui;

use std::path::{Path, PathBuf};

use kura_server::{
    SYNC_PORT,
    control::{Row, TailscaleState, ThisDevice},
    device::{Device, Fingerprint},
    discover::{Nearby, nearby_devices},
    tailnet::Link,
};

use clap::{CommandFactory, Parser};
use kura_core::{
    Added, CaptionEdit, CaptionSource, CaptionText, ConfigFile, FetchPolicy, HttpUrl, ImageFilter, ImageHash, ImageRef,
    InvalidInput, Library, LibraryPaths, Outcome, Source,
};
use miette::{IntoDiagnostic, Result, miette};

use crate::{
    cli::{Cli, Commands, ConfigAction, SyncAction},
    tui::{KuraApp, Mode},
};

#[tokio::main]
async fn main() -> Result<()> {
    let cli = Cli::parse();

    let Some(command) = cli.command else {
        Cli::command().print_help().into_diagnostic()?;
        println!();
        return Ok(());
    };

    let config_file = ConfigFile::locate().into_diagnostic()?;
    if let Commands::Config { action } = command {
        return config(&config_file, action);
    }
    let config = config_file.load().into_diagnostic()?;
    let paths = LibraryPaths::resolve(cli.library.as_deref(), cli.state.as_deref(), &config).into_diagnostic()?;

    match command {
        Commands::Nuke => paths.destroy().await.into_diagnostic()?,
        Commands::Serve(args) => kura_server::run(paths, args).await.map_err(|e| miette!("{e}"))?,
        command => {
            let device = paths.device.clone();
            let lib = Library::open(paths).await.into_diagnostic()?;
            if cli.clear_cache {
                lib.clear_thumbnails().await.into_diagnostic()?;
            }
            match command {
                Commands::Tui { .. } | Commands::Pick => {
                    let (mode, bind) = match command {
                        Commands::Tui { sync_bind } => (Mode::Browse, sync_bind),
                        _ => (Mode::Pick, kura_server::sync::DEFAULT_BIND),
                    };
                    let app = KuraApp::new(lib.clone(), mode, config.close_after_copy).await.into_diagnostic()?;
                    let link = Link::real(config_file);
                    let (live, notes) = sync_for(mode, lib, device, bind, link).unzip();
                    let ran = hako::run(app.with_sync(notes)).await;
                    if let Some(live) = live {
                        live.stop().await;
                    }
                    ran.into_diagnostic()?;
                }
                command => run(&lib, &device, &config_file, command).await.into_diagnostic()?,
            }
        }
    }

    Ok(())
}

/// Sync for as long as the TUI is open. `kura pick` is a quick lookup that
/// exits, so only browsing starts it.
fn sync_for(
    mode: Mode,
    lib: Library,
    device: PathBuf,
    bind: std::net::SocketAddr,
    link: Link,
) -> Option<(live_sync::Live, tokio::sync::mpsc::UnboundedReceiver<live_sync::SyncNote>)> {
    (mode == Mode::Browse).then(|| live_sync::open(lib, device, bind, link))
}

async fn run(lib: &Library, device: &Path, config_file: &ConfigFile, command: Commands) -> kura_core::Result<()> {
    match command {
        Commands::Add { source, name, tags, created_at } => {
            let source = match HttpUrl::parse(&source) {
                Ok(url) => Source::fetch(&url, &FetchPolicy::trusted_local_user()).await?,
                Err(_) => Source::path(&source).await?,
            };
            match lib.add(source, name, &tags, created_at).await? {
                Added::Created(image) => println!("Added: {} ({})", image.name(), image.hash()),
                Added::Existing(image) => {
                    println!("Already stored as '{}' ({})", image.name(), image.hash());
                }
            }
        }
        Commands::Remove { image, file } => {
            let target = match (image, file) {
                (Some(image), _) => image,
                (None, Some(path)) => ImageRef::Hash(ImageHash::of_file(&path).await?),
                (None, None) => unreachable!("clap requires one of them"),
            };
            let removed = lib.delete(target).await?;
            println!("Removed: {} ({})", removed.name(), removed.hash());
        }
        Commands::List { tag } => {
            let filter = tag.map_or_else(ImageFilter::all, |t| ImageFilter::all().tag(t));
            let images = lib.list(&filter).await?;
            if images.is_empty() {
                println!("No images found.");
            }
            for image in images {
                if image.tags().is_empty() {
                    println!("{}", image.name());
                } else {
                    let tags: Vec<&str> = image.tags().iter().map(|t| t.as_str()).collect();
                    println!("{}  [{}]", image.name(), tags.join(", "));
                }
            }
        }
        Commands::Tags => {
            for tag in lib.tags().await? {
                println!("{} ({})", tag.tag, tag.count);
            }
        }
        Commands::Tag { image, tag } => {
            let edited = lib.tag(image, std::slice::from_ref(&tag)).await?;
            if edited.changed {
                println!("Tagged {} with {tag}", edited.image.name());
            } else {
                println!("{} is already tagged {tag}", edited.image.name());
            }
        }
        Commands::Untag { image, tag } => {
            let edited = lib.untag(image, &tag).await?;
            if edited.changed {
                println!("Removed tag '{tag}' from {}", edited.image.name());
            } else {
                println!("{} isn't tagged '{tag}'", edited.image.name());
            }
        }
        Commands::Rename { image, new_name } => {
            let edited = lib.rename(image, new_name).await?;
            println!("Renamed to {}", edited.image.name());
        }
        Commands::Caption { image, text, none, clear, reread } => {
            let edit = match (text, none, clear, reread) {
                (Some(text), ..) => match CaptionText::normalize(&text) {
                    Outcome::Blank => {
                        let reason = "can't be empty (use --none to say there is no text)".to_owned();
                        return Err(InvalidInput { field: "caption", reason }.into());
                    }
                    outcome => CaptionEdit::Manual(outcome),
                },
                (None, true, ..) => CaptionEdit::Manual(Outcome::Blank),
                (None, _, true, _) => CaptionEdit::Clear(CaptionSource::Manual),
                (None, _, _, true) => CaptionEdit::Clear(CaptionSource::Ocr),
                (None, false, false, false) => {
                    let image = lib.image(image).await?;
                    match image.caption().map(kura_core::Reading::outcome) {
                        None => println!("(not read yet)"),
                        Some(Outcome::Blank) => println!("(no text)"),
                        Some(Outcome::Text(text)) => println!("{text}"),
                    }
                    return Ok(());
                }
            };
            let edited = lib.set_caption(image, edit).await?;
            let name = edited.image.name();
            println!(
                "{}",
                if edited.changed {
                    format!("Updated the caption of {name}")
                } else {
                    format!("{name} already has that caption")
                }
            );
        }
        Commands::Doctor { fix } => doctor(lib, fix).await?,
        Commands::Sync { action } => sync(lib, device, config_file, action).await?,
        Commands::Tui { .. } | Commands::Pick | Commands::Nuke | Commands::Serve(_) | Commands::Config { .. } => {
            unreachable!("handled in main")
        }
    }
    Ok(())
}

async fn sync(lib: &Library, dir: &Path, config_file: &ConfigFile, action: SyncAction) -> kura_core::Result<()> {
    match action {
        SyncAction::Status => {
            let status = lib.sync_status().await?;
            println!("This library syncs as {}", status.replica);
            println!("It holds edits from:");
            for (origin, head) in status.vector.iter() {
                let me = if origin == status.replica { "  (this library)" } else { "" };
                println!("  {origin}  up to #{}{me}", head.seq);
            }
            println!("{} edit(s) kept to pass on, {} device(s) known", status.ops_held, status.peers);
        }
        SyncAction::Pair { address: None, .. } => {
            let window = kura_server::pair::open_window(dir).await?;
            println!("Type this code on the other device: {}", window.code);
            println!("It works once, for {} minutes.", window.seconds / 60);
        }
        SyncAction::Pair { address: Some(address), code, .. } => {
            let device = Device::open(dir)?;
            // A device of yours on Tailscale needs no code. It is dialed on the port this
            // device's own server listens on, which a running server can say.
            if code.is_none() {
                let port = running_port(dir).await;
                let link = Link::real(config_file.clone());
                if let Some(found) = kura_server::pair::pair_over_tailnet(&address, &device, &link, port).await? {
                    println!(
                        "Syncing with {} ({}) over Tailscale, no code needed.",
                        found.name,
                        found.fingerprint.short()
                    );
                    return Ok(());
                }
            }
            let (name, address) = match address_of(&device, &address).await? {
                Some(nearby) => {
                    println!("Found {} at {}.", nearby.name, nearby.address);
                    (nearby.name, nearby.address)
                }
                None => (address.clone(), address),
            };
            let code = match code {
                Some(code) => code,
                None => ask(&format!("Code shown on {name}: "))?,
            };
            let them = kura_server::pair::pair_with(&address, &device, code.parse()?, Some(running_port(dir).await)).await?;
            println!("Paired with {} ({}).", them.name, them.fingerprint.short());
        }
        SyncAction::Devices => {
            let device = Device::open(dir)?;
            println!("This device: {} ({})", device.key.name(), device.key.fingerprint().short());
            // A running server alone knows which devices Tailscale showed it.
            let running = kura_server::control::running_device(dir).await?;
            let rows = match &running {
                Some(_) => kura_server::control::running_devices(dir).await?.map(|rows| rows.paired),
                None => None,
            };
            print_tailscale(running.as_ref(), config_file).await;
            let rows = match rows {
                Some(rows) => rows,
                None => {
                    println!(
                        "Sync isn't running here (`kura tui` or `kura serve --sync` runs it), so these are only the devices paired with a code."
                    );
                    stopped_rows(&device)?
                }
            };
            if rows.is_empty() {
                println!("No paired devices. Pair one with `kura sync pair`.");
            }
            for row in &rows {
                println!("  {}  ({})  {}", row.who.name, row.who.short, describe(row));
            }
            println!("Nearby:");
            match nearby_devices(None, &device).await {
                Ok(nearby) if nearby.is_empty() => println!("  None found nearby."),
                Ok(nearby) => {
                    for them in nearby {
                        let paired = if device.paired.trusts(them.fingerprint)? { "  (paired)" } else { "" };
                        println!("  {}  ({})  {}{paired}", them.name, them.fingerprint.short(), them.address);
                    }
                }
                Err(e) => println!("  Couldn't look for nearby devices: {e}"),
            }
        }
        SyncAction::Unpair { device: which } => {
            // A running server also knows the devices only Tailscale vouches for.
            if let Some(rows) = kura_server::control::running_devices(dir).await? {
                let (name, fingerprint) = pick(&rows.paired, &which)?;
                kura_server::control::running_remove(dir, fingerprint).await?;
                println!("Removed {name} ({}). It stays out until you pair it again.", fingerprint.short());
                return Ok(());
            }
            let device = Device::open(dir)?;
            let Some(one) = device.paired.find(&which)? else {
                return Err(kura_core::Error::Sync(format!("no paired device is called '{which}'")));
            };
            device.remove(one.fingerprint, None, &one.name)?;
            println!("Removed {} ({}). It stays out until you pair it again.", one.name, one.fingerprint.short());
        }
        SyncAction::Pull { device } => pull(lib, dir, &device, false).await?,
        SyncAction::Repair { device } => pull(lib, dir, &device, true).await?,
    }
    Ok(())
}

/// The sync port a running server on this device listens on, or the usual one.
async fn running_port(dir: &Path) -> u16 {
    let running = kura_server::control::running_device(dir).await.ok().flatten();
    running.map_or(SYNC_PORT, |r| r.port)
}

/// Says how this device stands with Tailscale: from the running server if there
/// is one, else from Tailscale directly.
async fn print_tailscale(running: Option<&ThisDevice>, config_file: &ConfigFile) {
    let (enabled, state) = match running {
        Some(running) => (running.tailscale.enabled, None),
        None => {
            let link = Link::real(config_file.clone());
            (link.enabled(), Some(link.status().await))
        }
    };
    let signed_in = match (running.map(|r| &r.tailscale.state), &state) {
        (Some(TailscaleState::SignedIn { login, .. }), _) => Ok(login.clone()),
        (Some(TailscaleState::Off { off }), _) => Err(off.clone()),
        (None, Some(kura_server::tailnet::Tailnet::Running { login, .. })) => Ok(login.clone()),
        (None, Some(kura_server::tailnet::Tailnet::Off { why, .. })) => Err(why.clone()),
        (None, None) => unreachable!("without a running server, Tailscale was asked"),
    };
    match (signed_in, enabled) {
        (Ok(login), true) => println!("Tailscale: signed in as {login}"),
        (Ok(login), false) => {
            println!(
                "Tailscale: signed in as {login}, but syncing over it is off (`kura config set sync.tailscale true`)"
            );
        }
        (Err(why), _) => println!("Tailscale: {why}"),
    }
}

/// The devices paired with a code, and the removed ones, for when no server runs.
fn stopped_rows(device: &Device) -> kura_core::Result<Vec<Row>> {
    let paired = device.paired.list()?.into_iter().map(|d| Row {
        who: kura_server::control::Identity::new(&d.name, d.fingerprint),
        paired_at: Some(d.paired_at),
        address: d.address,
        last_synced: None,
        last_error: None,
        trust: vec!["code".to_owned()],
        blocked: false,
    });
    let blocked = device.blocked.list()?.into_iter().map(|b| Row {
        who: kura_server::control::Identity::new(&b.name, b.fingerprint),
        paired_at: None,
        address: None,
        last_synced: None,
        last_error: None,
        trust: Vec::new(),
        blocked: true,
    });
    Ok(paired.chain(blocked).collect())
}

/// How a device is trusted and how it is going, in a few words.
fn describe(row: &Row) -> String {
    if row.blocked {
        return format!("removed, not syncing (`kura sync pair {}` brings it back)", row.who.name);
    }
    let trust = match (row.trust.iter().any(|t| t == "tailnet"), row.trust.iter().any(|t| t == "code")) {
        (true, true) => "Tailscale, code",
        (true, false) => "Tailscale",
        (false, true) => "code",
        (false, false) => "not trusted",
    };
    let state = match (&row.last_error, &row.last_synced) {
        (Some(why), _) => format!("can't sync: {why}"),
        (None, Some(at)) => format!("synced {}", ago(at)),
        (None, None) => "not synced yet".to_owned(),
    };
    format!("{trust}  {state}")
}

fn ago(at: &jiff::Timestamp) -> String {
    let seconds = jiff::Timestamp::now().as_second() - at.as_second();
    match seconds {
        ..60 => "just now".to_owned(),
        60..3600 => format!("{} min ago", seconds / 60),
        3600..86400 => format!("{} h ago", seconds / 3600),
        _ => format!("{} d ago", seconds / 86400),
    }
}

/// The one device in `rows` that `which` names: its exact name, or at least 4 hex
/// digits of its fingerprint. Removed devices aren't picked: they are already out.
fn pick(rows: &[Row], which: &str) -> kura_core::Result<(String, Fingerprint)> {
    let digits: String = which.chars().filter(|c| !c.is_whitespace()).collect::<String>().to_lowercase();
    let mut found: Vec<&Row> = rows
        .iter()
        .filter(|r| !r.blocked)
        .filter(|r| r.who.name == which || digits.len() >= 4 && r.who.fingerprint.to_string().starts_with(&digits))
        .collect();
    match found.len() {
        0 => Err(kura_core::Error::Sync(format!("no device is called '{which}'"))),
        1 => Ok((found[0].who.name.clone(), found[0].who.fingerprint)),
        n => {
            found.sort_by_key(|r| r.who.fingerprint);
            Err(kura_core::Error::Sync(format!(
                "'{which}' matches {n} devices; use more of the fingerprint from `kura sync devices`"
            )))
        }
    }
}

fn ask(prompt: &str) -> kura_core::Result<String> {
    use std::io::Write;
    print!("{prompt}");
    let _ = std::io::stdout().flush();
    let mut line = String::new();
    std::io::stdin()
        .read_line(&mut line)
        .map_err(|e| kura_core::Error::Sync(format!("couldn't read the code: {e}")))?;
    Ok(line.trim().to_owned())
}

/// The device nearby that `which` names, when it isn't an IP address and a device
/// there has exactly that name. `None` means `which` is the address to use as given.
async fn address_of(device: &Device, which: &str) -> kura_core::Result<Option<Nearby>> {
    let is_ip = which.parse::<std::net::IpAddr>().is_ok() || which.parse::<std::net::SocketAddr>().is_ok();
    if is_ip {
        return Ok(None);
    }
    // Discovery is a convenience: when it fails, `which` is still tried as a host name.
    let mut named: Vec<Nearby> = nearby_devices(None, device).await.unwrap_or_default();
    named.retain(|n| n.name == which);
    match named.len() {
        0 => Ok(None),
        1 => Ok(named.pop()),
        n => {
            let shorts: Vec<_> = named.iter().map(|n| n.fingerprint.short()).collect();
            Err(kura_core::Error::Sync(format!(
                "{n} devices nearby are called '{which}' ({}): pass the address of the one to pair with",
                shorts.join(", ")
            )))
        }
    }
}

/// Pulls from `which`: a paired device, reached at the address kept for it or
/// else found on this network, or else an address, which any paired device may answer.
async fn pull(lib: &Library, dir: &Path, which: &str, repair: bool) -> kura_core::Result<()> {
    let device = Device::open(dir)?;
    let report = match device.paired.find(which)? {
        Some(found) => {
            let (report, address) = kura_server::sync::pull_device(lib, &device, None, &found, repair).await?;
            if found.address.as_ref() != Some(&address) {
                println!("Found {} at {address}.", found.name);
            }
            report
        }
        None => {
            let peer = kura_server::HttpPeer::connect(which, &device)?;
            let report = kura_server::sync::pull_peer(lib, &peer, repair).await?;
            if let Some(fingerprint) = peer.fingerprint() {
                device.paired.set_address(fingerprint, which)?;
            }
            report
        }
    };
    if report.reborn {
        println!("This library was restored from a backup or copied. It now syncs as a new device.");
    }
    for origin in &report.repaired {
        println!("Took {which}'s history of device {origin} in place of this library's.");
    }
    if repair && report.repaired.is_empty() && !report.reborn {
        println!("Nothing to repair: this library and {which} agree on every device's history.");
    }
    if report.reasserted > 0 {
        println!("Kept {} change(s) only this library's copy had, and sent them on.", report.reasserted);
    }
    let how = if report.snapshot { " (the whole library, its log didn't reach back far enough)" } else { "" };
    println!("Pulled from {which}{how}: {} edit(s) applied, {} file(s) fetched", report.applied, report.files);
    if report.skipped > 0 {
        println!(
            "{} edit(s) couldn't be applied: they're from a newer Kura (update this one) or invalid. \
             They're kept and passed on.",
            report.skipped
        );
    }
    Ok(())
}

fn config(file: &ConfigFile, action: Option<ConfigAction>) -> Result<()> {
    match action {
        None => {
            println!("{}\n", file.path().display());
            for key in kura_core::KEYS {
                let value = file.get(key.name).into_diagnostic()?;
                let shown = value.unwrap_or_else(|| "(default)".to_owned());
                println!("{:<26} {:<12} {}", key.name, shown, key.about);
            }
            file.load().into_diagnostic()?;
        }
        Some(ConfigAction::Get { key }) => match file.get(&key).into_diagnostic()? {
            Some(value) => println!("{value}"),
            None => println!("(default)"),
        },
        Some(ConfigAction::Set { key, value }) => file.set(&key, &value).into_diagnostic()?,
        Some(ConfigAction::Unset { key }) => file.unset(&key).into_diagnostic()?,
        Some(ConfigAction::Path) => println!("{}", file.path().display()),
        Some(ConfigAction::Edit) => {
            file.create_template().into_diagnostic()?;
            let path = file.path();
            let editor = std::env::var("VISUAL")
                .or_else(|_| std::env::var("EDITOR"))
                .ok()
                .filter(|e| !e.trim().is_empty())
                .unwrap_or_else(|| "vi".to_owned());
            // Through the shell, so EDITOR="code --wait" works.
            let status = std::process::Command::new("sh")
                .arg("-c")
                .arg(format!("{editor} \"$0\""))
                .arg(path)
                .status()
                .into_diagnostic()?;
            if !status.success() {
                return Err(miette!("{editor} exited with {status}"));
            }
            file.load().into_diagnostic()?;
        }
    }
    Ok(())
}

async fn doctor(lib: &Library, fix: bool) -> kura_core::Result<()> {
    let health = if fix { lib.sweep().await? } else { lib.check().await? };
    let action = if fix { "removed" } else { "found" };
    let report = |label: &str, paths: Vec<String>| {
        if !paths.is_empty() {
            println!("{label} ({}):", paths.len());
            for path in paths {
                println!("  {path}");
            }
        }
    };
    let show = |paths: &[std::path::PathBuf]| paths.iter().map(|p| p.display().to_string()).collect();

    let missing = health.missing_files.iter().map(ToString::to_string).collect();
    report("Images whose file is missing (restore it, or `kura remove <hash>`)", missing);
    report(&format!("Orphan image files, {action}"), show(&health.orphan_files));
    report(&format!("Unfinished uploads, {action}"), show(&health.stale_staging));
    report(&format!("Stale thumbnails, {action}"), show(&health.orphan_thumbnails));
    report("Files kura didn't create (left alone)", show(&health.foreign_files));
    if health.old_changes > 0 {
        println!("Old change-log entries, {action}: {}", health.old_changes);
    }

    let sweepable = !health.orphan_files.is_empty()
        || !health.stale_staging.is_empty()
        || !health.orphan_thumbnails.is_empty()
        || health.old_changes > 0;
    if health.is_clean() {
        println!("Library is healthy.");
    } else if !fix && sweepable {
        println!("Run `kura doctor --fix` to clean up.");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kura_tui_listens_for_sync_where_it_is_told_and_on_the_usual_port_otherwise() {
        use clap::Parser;
        let bind = |args: &[&str]| match cli::Cli::try_parse_from(args).unwrap().command {
            Some(Commands::Tui { sync_bind }) => sync_bind,
            other => panic!("{other:?}"),
        };
        assert_eq!(bind(&["kura", "tui"]), kura_server::sync::DEFAULT_BIND);
        assert_eq!(bind(&["kura", "tui", "--sync-bind", "127.0.0.1:0"]), "127.0.0.1:0".parse().unwrap());
    }

    #[tokio::test]
    async fn kura_pick_never_starts_sync() {
        let tmp = tempfile::tempdir().unwrap();
        let paths = kura_core::LibraryPaths::under(tmp.path());
        let socket = kura_server::device::socket_path(&paths.device);
        let lib = Library::open(paths.clone()).await.unwrap();

        let link = Link::real(ConfigFile::at(tmp.path().join("config.toml")));
        assert!(sync_for(Mode::Pick, lib, paths.device, kura_server::sync::DEFAULT_BIND, link).is_none());
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        assert!(!socket.exists(), "pick started sync");
    }
}

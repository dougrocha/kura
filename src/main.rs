mod cli;
mod image_protocol_cache;
mod tui;

use std::{path::Path, time::Duration};

use kura_server::{
    device::{Device, PairedDevice},
    discover::{self, Nearby},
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
        Commands::Nuke => paths.destroy().into_diagnostic()?,
        Commands::Serve(args) => kura_server::run(paths, args).await.map_err(|e| miette!("{e}"))?,
        command => {
            let device = paths.device.clone();
            let lib = Library::open(paths).await.into_diagnostic()?;
            if cli.clear_cache {
                lib.clear_thumbnails().await.into_diagnostic()?;
            }
            match command {
                Commands::Tui | Commands::Pick => {
                    let mode = if let Commands::Pick = command { Mode::Pick } else { Mode::Browse };
                    let app = KuraApp::new(lib, mode, config.close_after_copy).await.into_diagnostic()?;
                    hako::run(app).await.into_diagnostic()?;
                }
                command => run(&lib, &device, command).await.into_diagnostic()?,
            }
        }
    }

    Ok(())
}

async fn run(lib: &Library, device: &Path, command: Commands) -> kura_core::Result<()> {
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
        Commands::Sync { action } => sync(lib, device, action).await?,
        Commands::Tui | Commands::Pick | Commands::Nuke | Commands::Serve(_) | Commands::Config { .. } => {
            unreachable!("handled in main")
        }
    }
    Ok(())
}

async fn sync(lib: &Library, dir: &Path, action: SyncAction) -> kura_core::Result<()> {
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
            let them = kura_server::pair::pair_with(&address, &device, code.parse()?).await?;
            println!("Paired with {} ({}).", them.name, them.fingerprint.short());
        }
        SyncAction::Devices => {
            let device = Device::open(dir)?;
            println!("This device: {} ({})", device.key.name(), device.key.fingerprint().short());
            let paired = device.paired.list()?;
            if paired.is_empty() {
                println!("No paired devices. Pair one with `kura sync pair`.");
            }
            for them in paired {
                println!(
                    "  {}  ({}), paired {}",
                    them.name,
                    them.fingerprint.short(),
                    them.paired_at.strftime("%Y-%m-%d")
                );
            }
            println!("Nearby:");
            match nearby_devices(&device).await {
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
            let paired = Device::open(dir)?.paired;
            let Some(one) = paired.find(&which)? else {
                return Err(kura_core::Error::Sync(format!("no paired device is called '{which}'")));
            };
            paired.remove(one.fingerprint)?;
            println!("Unpaired {} ({}).", one.name, one.fingerprint.short());
        }
        SyncAction::Pull { device } => pull(lib, dir, &device, false).await?,
        SyncAction::Repair { device } => pull(lib, dir, &device, true).await?,
    }
    Ok(())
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

/// How long a `kura sync devices` or `kura sync pair <name>` listens for devices nearby.
const LOOK: Duration = Duration::from_millis(1500);
/// How long a pull waits to find a paired device whose kept address no longer answers.
const FIND: Duration = Duration::from_secs(3);

/// The devices announcing sync on this network, other than this one.
async fn nearby_devices(device: &Device) -> kura_core::Result<Vec<Nearby>> {
    let mut nearby = discover::nearby(LOOK).await?;
    nearby.retain(|n| n.fingerprint != device.key.fingerprint());
    Ok(nearby)
}

/// The device nearby that `which` names, when it isn't an IP address and a device
/// there has exactly that name. `None` means `which` is the address to use as given.
async fn address_of(device: &Device, which: &str) -> kura_core::Result<Option<Nearby>> {
    let is_ip = which.parse::<std::net::IpAddr>().is_ok() || which.parse::<std::net::SocketAddr>().is_ok();
    if is_ip {
        return Ok(None);
    }
    // Discovery is a convenience: when it fails, `which` is still tried as a host name.
    let mut named: Vec<Nearby> = nearby_devices(device).await.unwrap_or_default();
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

/// A connection to `found`, pinned to its fingerprint: at the address kept for it
/// when that answers, else at wherever it's found on this network.
async fn reach(device: &Device, found: &PairedDevice) -> kura_core::Result<(kura_server::HttpPeer, String)> {
    use kura_core::Peer;
    let kept = match &found.address {
        Some(address) => {
            let peer = kura_server::HttpPeer::connect_pinned(address, device, found.fingerprint)?;
            peer.hello().await.map(|_| (peer, address.clone()))
        }
        None => Err(kura_core::Error::Sync(format!(
            "{} has no address kept and wasn't found nearby: pass its address",
            found.name
        ))),
    };
    let Err(kept_error) = kept else { return kept };
    // mDNS can be lied to, but the connection is pinned to the fingerprint, so a liar only fails it.
    match discover::find(found.fingerprint, FIND).await {
        Ok(Some(nearby)) if Some(&nearby.address) != found.address.as_ref() => {
            println!("Found {} at {}.", found.name, nearby.address);
            let peer = kura_server::HttpPeer::connect_pinned(&nearby.address, device, found.fingerprint)?;
            Ok((peer, nearby.address))
        }
        _ => Err(kept_error),
    }
}

/// Pulls from `which`: a paired device, reached at the address kept for it or
/// else found on this network, or else an address, which any paired device may answer.
async fn pull(lib: &Library, dir: &Path, which: &str, repair: bool) -> kura_core::Result<()> {
    let device = Device::open(dir)?;
    let (peer, address) = match device.paired.find(which)? {
        Some(found) => reach(&device, &found).await?,
        None => (kura_server::HttpPeer::connect(which, &device)?, which.to_owned()),
    };
    let report = if repair { lib.repair_from(&peer).await? } else { lib.pull_from(&peer).await? };
    if let Some(fingerprint) = peer.fingerprint() {
        device.paired.set_address(fingerprint, &address)?;
    }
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
